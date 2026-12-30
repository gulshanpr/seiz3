// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 23 (.solidity-auditor/runs/20261223-030250/full-report.md): every exit prices the LP's shares, and
///         that read the gateway even when the vault had nothing on HyperCore that could change. So once the relayer had
///         been silent for `maxStateAge`, no LP could leave, whatever USDC the vault held, until it spoke again.
///         Now a vault with nothing open pays as always, however long the silence. With stock or a short open nobody can
///         tell what the shares are worth: the exits close, `maxWithdraw` and `maxRedeem` say so, and after `GONE_AFTER`
///         the queue pays again, at a price that leaves the stock out and without waiting for a snapshot (finding 26).
/// @dev Two LPs, half of the vault each. `lp2` asked for all of it while a part was stock, so it waits in the queue; `lp`
///      deposited after that, so there is USDC for both of them. Amounts and prices come from the setup and the contracts.
contract StaleGatewayExitsTest is RemoteBase {
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx

    address internal lp2 = makeAddr("lp2");
    uint256 internal asked; // what `lp2`'s shares were worth when it joined the queue: it gets no more for them

    // ─── nothing open: the age doesn't matter ─────────────────────────────

    /// Up to ten years of silence, with or without a rest of stock too small for an order: both LPs leave with what a
    /// fresh snapshot would have paid them, one of them through the queue. That is all of it, but for the rest itself and
    /// what the vault holds back while it has one.
    function testFuzz_emptyVault_paysEveryLpHoweverLongTheSilence(uint256 silence, uint256 dust) public {
        dust = bound(dust, 0, UNIT - 1);
        _start(SEIZE + dust);
        _sellOut();
        _wait(vault.GAIN_VESTING());
        uint256 worth = _worth(lp);
        uint256 worth2 = Math.min(vault.convertToAssets(vault.queued(lp2)), asked);
        uint256 most = vault.maxWithdraw(lp);
        uint256 rest = vault.inventory(); // the last sale may have taken it along
        uint256 held = rest == 0 ? 0 : risk.get().withdrawReserve + Units.value(rest, CRASH_PX);
        assertApproxEqAbs(most, worth - held, 2, "setup: USDC for both");

        _silence(silence, _maxAge(), 3650 days);
        assertEq(_worth(lp), worth, "the same price as before");
        assertEq(vault.maxWithdraw(lp), most, "and as much of it");
        assertEq(_redeemMax(lp), most);
        assertApproxEqAbs(_claim(lp2), worth2, 2);
    }

    /// The price an LP leaves at is the one the next snapshot confirms, wherever HyperCore's price went meanwhile. What it
    /// is made of can be read all the while, too.
    function testFuzz_emptyVault_theOldPriceIsStillRight(uint256 silence, uint256 livePx) public {
        _start(SEIZE);
        _sellOut();
        (uint256 account, uint256 gain) = (vault.coreUsdc(), vault.hedgeGain());
        _silence(silence, _maxAge(), 3650 days);
        uint256 assets = vault.totalAssets();
        assertEq(vault.coreUsdc(), account);
        assertEq(vault.hedgeGain(), gain);

        core.setPx(_raw(bound(livePx, CRASH_PX / 10, 10 * CRASH_PX)));
        _relayNow();
        assertEq(vault.totalAssets(), assets);
    }

    /// The vault leaves a last short open that is too small for HyperCore to take an order for. It doesn't lock the LPs in
    /// either, and the line is where the vault draws it (`MIN_LIQUIDATION`).
    function testFuzz_lastShort_locksNobodyInWhileItCountsAsClosed(uint256 units, uint256 silence) public {
        _start(SEIZE);
        _sellOut();
        uint256 enough = _minUnits(CRASH_PX);
        units = bound(units, 1, 2 * enough);
        core.forcePosition(hedge, -int64(uint64(units)), uint64(units) * core.markPx());
        _post(gateway.executedNonce());

        _silence(silence, _maxAge(), gateway.GONE_AFTER());
        if (units < enough) assertGt(vault.maxRedeem(lp), 0);
        else _assertClosed();
    }

    // ─── something open: closed, but not for ever ─────────────────────────

    /// No price, so no exit: up to a day, in every way out, and `max…` says so instead of reverting (ERC-4626).
    function testFuzz_stock_closesTheExitsUntilTheRelayerCountsAsGone(uint256 silence) public {
        _start(SEIZE);
        uint256 worth = _worth(lp);

        _silence(silence, _maxAge(), gateway.GONE_AFTER());
        _assertClosed();

        _relayNow();
        assertGe(_worth(lp), worth, "one snapshot and they pay again, at the full price");
        assertGt(_claim(lp2), 0);
        assertGt(_exit(lp, vault.balanceOf(lp)), 0);
    }

    function test_stock_opensTheExitsTheSecondTheRelayerCountsAsGone() public {
        _start(SEIZE);
        _nextBlock(gateway.GONE_AFTER());
        _assertClosed();
        _nextBlock(1);
        assertGt(_leave(lp, vault.balanceOf(lp)), 0);
    }

    /// The last sale's buy-back never reached HyperCore, as far as the vault knows: no stock, but a short is open.
    function testFuzz_orderInFlight_closesThemToo(uint256 silence) public {
        _start(SEIZE);
        _sellTheLastWithoutTheBuyBack();
        _silence(silence, _maxAge(), gateway.GONE_AFTER());
        _assertClosed();
        _silence(silence, gateway.GONE_AFTER(), 3650 days);
        assertGt(_leave(lp, vault.balanceOf(lp)), 0);
    }

    // ─── the relayer is gone: out at the floor ────────────────────────────

    /// The queue pays without a snapshot, however an LP splits its exit: its part of the USDC here and of what the hedge
    /// had earned or lost, nothing for the stock. That is all it leaves behind: at the last price known, its part of the
    /// stock.
    function testFuzz_gone_paysEverythingButTheStock(uint256 silence, uint256 lastPx) public {
        _start(SEIZE);
        _setPrice(bound(lastPx, CRASH_PX / 2, 2 * CRASH_PX)); // the hedge has a result, one way or the other
        _wait(vault.GAIN_VESTING());
        uint256 stock = Units.value(vault.inventory(), uint256(core.oraclePx()) * 10 ** SZ_DEC);
        uint256 whole = vault.totalAssets();

        _silence(silence, gateway.GONE_AFTER(), 3650 days);
        assertApproxEqAbs(vault.totalAssets(), whole - stock, 1);

        uint256 price = _worth(lp);
        uint256 quarter = vault.balanceOf(lp) / 4;
        assertEq(vault.maxRedeem(lp), 0, "through the queue only");
        assertApproxEqAbs(_leave(lp, quarter), price / 4, 2);
        assertApproxEqAbs(_leave(lp, 2 * quarter), price / 2, 3, "the same price again");
        assertGt(_claim(lp2), 0, "and the queue is paid too");
        assertApproxEqAbs(_worth(lp), price / 4, 5, "it is the same for whoever leaves last");
    }

    /// Two futures from the same moment: `lp` leaves at the floor, or nobody does. Then the relayer is back. Whatever the
    /// stock's price has done by then, `lp2`, who stayed, is no worse off for it. That holds when HyperCore liquidated the
    /// short on the way up, too, unless the price then doubled first and halved after.
    function testFuzz_gone_whoLeavesNeverCostsWhoStays(uint256 part, uint256 livePx, bool liquidated, uint256 at)
        public
    {
        _start(SEIZE);
        _silence(0, gateway.GONE_AFTER(), 3650 days);
        at = bound(at, CRASH_PX, 2 * CRASH_PX);
        if (liquidated) {
            core.setPx(_raw(at));
            core.forceDexBalance(hedge, uint64(core.accountValue(hedge)));
            core.forcePosition(hedge, 0, 0);
        }
        core.setPx(_raw(bound(livePx, liquidated ? at / 2 : CRASH_PX / 10, 10 * CRASH_PX)));

        uint256 before = vm.snapshotState();
        _relayNow();
        uint256 stayed = vault.convertToAssets(vault.queued(lp2));
        vm.revertToState(before);

        assertGt(_leave(lp, bound(part, vault.previewWithdraw(1), vault.balanceOf(lp))), 0);
        _relayNow();
        assertGe(vault.convertToAssets(vault.queued(lp2)) + 1, stayed);
    }

    /// The one thing a floor price can miss: a sale's buy-back that never filled leaves a short without stock behind it.
    /// It is one chunk at most (`maxUnhedged`), so that is all that can move against the others.
    function testFuzz_gone_aShortWithoutStockCostsAtMostItsOwnMove(uint256 livePx) public {
        _start(SEIZE);
        _sellTheLastWithoutTheBuyBack();
        uint256 chunk = Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
        uint256 live = bound(livePx, CRASH_PX / 10, 10 * CRASH_PX);
        _silence(0, gateway.GONE_AFTER(), 3650 days);
        core.setPx(_raw(live));

        uint256 before = vm.snapshotState();
        _relayNow();
        uint256 stayed = vault.convertToAssets(vault.queued(lp2));
        vm.revertToState(before);

        assertGt(_leave(lp, vault.balanceOf(lp)), 0);
        _relayNow();
        uint256 most = live > CRASH_PX ? Units.value(chunk, live - CRASH_PX) : 0;
        assertGe(vault.convertToAssets(vault.queued(lp2)) + most + 1, stayed);
    }

    // ─── what an old snapshot still doesn't do ────────────────────────────

    /// Only LPs who leave can use one: nobody buys shares, and the vault doesn't trade.
    function testFuzz_silence_opensNothingButTheExits(uint256 silence, bool stock) public {
        _start(SEIZE);
        if (!stock) _sellOut();
        _silence(silence, _maxAge(), 3650 days);

        assertEq(vault.maxDeposit(lp), 0);
        assertEq(vault.maxMint(lp), 0);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxDeposit.selector, lp, 1, 0));
        vault.deposit(1, lp);
        bytes memory stale = _stale();
        vm.expectRevert(stale);
        vault.liquidate(market, borrower, SEIZE);
        vm.expectRevert(stale);
        vault.syncHedge();
        vm.expectRevert(stale);
        hook.quote();
        if (!stock) return;
        vm.expectRevert(stale);
        vault.unwindStep();
    }

    /// The operator's margin is booked from what the gateway shows, so that must be recent, also with nothing open.
    function testFuzz_silence_booksNoMargin(uint256 silence) public {
        _silence(silence, _maxAge(), 3650 days);
        bytes memory stale = _stale();
        vm.prank(owner);
        vm.expectRevert(stale);
        vault.startMarginMove(CORE_MARGIN, true);

        _relayNow();
        vm.prank(owner);
        vault.startMarginMove(CORE_MARGIN, true);
        _silence(silence, _maxAge(), 3650 days);
        stale = _stale();
        vm.prank(owner);
        vm.expectRevert(stale);
        vault.unpause();

        gateway = new HyperCoreGateway(owner, creForwarder, relayer, PERP_INDEX, DEX);
        vault = _newVault();
        vm.prank(owner);
        gateway.setAccount(address(vault));
        _post(0);
        _silence(silence, _maxAge(), 3650 days);
        stale = _stale();
        vm.prank(owner);
        vm.expectRevert(stale);
        vault.activateCore(CORE_MARGIN);
    }

    /// The relayer dies while the operator moves margin, with some of it, all of it or nothing in the last snapshot. The
    /// LPs leave all the same, and neither they nor those who stay get or pay any of it: the price is the one without the
    /// move. Once the relayer is back, the move ends as announced.
    function testFuzz_marginMove_staysOutOfTheOldPriceToo(uint256 silence, uint64 to, uint64 shown, bool stock) public {
        _start(SEIZE);
        if (!stock) _sellOut();
        _wait(vault.GAIN_VESTING());
        uint256 left = stock ? Units.value(vault.inventory(), uint256(core.oraclePx()) * 10 ** SZ_DEC) : 0;
        uint256 price = vault.totalAssets() - left;
        uint256 margin = vault.coreMargin();
        uint64 was = core.dexBalance(hedge, DEX);

        to = uint64(bound(to, was / 2, 10 * uint256(was)));
        _announceMove(to);
        core.forceDexBalance(hedge, uint64(bound(shown, Math.min(was, to), Math.max(was, to))));
        _relayNow();
        _silence(silence, stock ? gateway.GONE_AFTER() : _maxAge(), 3650 days);
        assertApproxEqAbs(vault.totalAssets(), price, 1);
        assertGt(_leave(lp, vault.balanceOf(lp)), 0);

        price = vault.convertToAssets(1e18);
        core.forceDexBalance(hedge, to);
        _relayNow();
        vm.prank(owner);
        vault.unpause();
        assertEq(vault.coreMargin() + was, margin + to);
        if (!stock) assertEq(vault.convertToAssets(1e18), price);
        else assertGt(vault.convertToAssets(1e18), price, "the stock counts again");
    }

    /// Before activation there is nothing to ask the gateway: LPs come and go though it has never had a snapshot.
    function test_beforeActivation_exitsNeedNoSnapshot() public {
        gateway = new HyperCoreGateway(owner, creForwarder, relayer, PERP_INDEX, DEX);
        vault = _newVault();
        _deposit(lp, LP_DEPOSIT);
        assertEq(vault.maxWithdraw(lp), LP_DEPOSIT);
        assertEq(_redeemMax(lp), LP_DEPOSIT);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The vault Idle with `seized` of stock hedged one to one, `lp2` in the queue and USDC for everybody.
    function _start(uint256 seized) internal {
        _setPrice(CRASH_PX);
        _liquidate(seized);
        _relay();
        _sync();
        _alignPool(CRASH_PX);
        _addLiquidity(_poolDepth(), 1000, "crash"); // the crash can end below the range the pool was seeded with

        uint256 all = vault.balanceOf(lp);
        vm.prank(lp);
        vault.transfer(lp2, all);
        asked = vault.previewRedeem(all);
        vm.prank(lp2);
        vault.requestWithdraw(all);
        assertEq(vault.queued(lp2), all, "setup: more than the vault can pay");
        _deposit(lp, LP_DEPOSIT);
        assertGt(usdc.balanceOf(address(vault)), risk.get().withdrawReserve + asked, "setup: USDC to spare");
    }

    /// @dev Unwind until less than one Core size unit of stock and no short are left.
    function _sellOut() internal {
        while (vault.inventory() >= UNIT) {
            _unwind();
            _relay();
            _sync();
        }
        assertEq(core.szi(hedge), 0, "setup: closed");
    }

    /// @dev The relayer goes silent after the last sale, before it places the buy-back.
    function _sellTheLastWithoutTheBuyBack() internal {
        _unwind();
        while (vault.inventory() != 0) {
            _relay();
            _sync();
            _unwind();
        }
        assertLt(core.szi(hedge), 0, "setup: a short is open");
    }

    function _unwind() internal {
        _wait(risk.cooldown());
        vault.unwindStep();
    }

    /// @dev No snapshot for longer than `over` seconds since the last one, and for `to` at most.
    function _silence(uint256 seed, uint256 over, uint256 to) internal {
        vm.roll(block.number + 1);
        vm.warp(uint256(gateway.lastSnapshot().observedAt) + bound(seed, over + 1, to));
    }

    /// @dev A snapshot this very second, so that nothing vests between two looks at the share price.
    function _relayNow() internal {
        HyperCoreGateway.Snapshot memory s = _snapshot(gateway.executedNonce());
        vm.prank(relayer);
        gateway.relay(s);
    }

    function _assertClosed() internal {
        assertEq(vault.maxRedeem(lp), 0);
        assertEq(vault.maxWithdraw(lp), 0);

        bytes memory stale = _stale();
        uint256 shares = vault.balanceOf(lp);
        vm.startPrank(lp);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxRedeem.selector, lp, shares, 0));
        vault.redeem(shares, lp, lp);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxWithdraw.selector, lp, 1, 0));
        vault.withdraw(1, lp, lp);
        vm.expectRevert(stale);
        vault.requestWithdraw(shares);
        vm.stopPrank();
        vm.prank(lp2);
        vm.expectRevert(stale);
        vault.claimQueued();
        vm.expectRevert(stale);
        vault.totalAssets();
    }

    function _stale() internal view returns (bytes memory) {
        return abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, gateway.lastSnapshot().observedAt);
    }

    function _maxAge() internal view returns (uint256) {
        return gateway.maxStateAge();
    }

    /// @dev Out in one block, with no snapshot in between: at once, or through the queue where that is the only way.
    function _leave(address who, uint256 shares) internal returns (uint256) {
        uint256 before = usdc.balanceOf(who);
        vm.startPrank(who);
        vault.requestWithdraw(shares);
        if (vault.queued(who) != 0) vault.claimQueued();
        vm.stopPrank();
        return usdc.balanceOf(who) - before;
    }

    function _redeemMax(address who) internal returns (uint256) {
        uint256 shares = vault.maxRedeem(who);
        vm.prank(who);
        return vault.redeem(shares, who, who);
    }

    function _claim(address who) internal returns (uint256) {
        uint256 before = usdc.balanceOf(who);
        vm.prank(who);
        vault.claimQueued();
        return usdc.balanceOf(who) - before;
    }
}
