// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {UnwindLib} from "../../src/libs/UnwindLib.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit leads on the mark price: HyperCore values the vault's short and fills its orders near the mark, while the
///         vault and its hook go by the oracle alone. On a thin book the two part: on 2027-01-02 testnet's xyz:NVDA had
///         its oracle at 212.87 and its mark at 251.79.
///         Now the share price counts the short at the oracle price, like the stock. With the mark further off than the
///         vault's orders may fill (`maxMarkGapBps`) it counts the lower of the two and deposits are closed, while exits and
///         margin moves go on. The hook sells no stock whose short it couldn't buy back, and the vault buys none it
///         couldn't short.
contract MarkPriceGapTest is RemoteBase {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant TESTNET_MARK_BPS = 251.79e6 * BPS / 212.87e6; // of the oracle

    address internal eve = makeAddr("eve");

    // ─── one test per lead: each fails before the fix ─────────────────────

    /// @dev Lead "the share price moves with the mark/oracle gap": a gap that opens and closes changes nothing about what
    ///      the vault owns, so nobody may leave with more because of it, and the LP who stayed may not have less.
    function test_lead_aGapThatOpensAndClosesCostsTheLpsNothing() public {
        _takeAndHedge();
        uint256[4] memory marks = [BPS + _cap(), BPS - _cap(), TESTNET_MARK_BPS, 2 * BPS - TESTNET_MARK_BPS];
        for (uint256 i; i < marks.length; ++i) {
            uint256 id = vm.snapshotState();
            _enterAndLeaveAround(marks[i]);
            vm.revertToState(id);
        }
    }

    /// @dev Lead "the hook ask ignores the mark price": stock goes out at the ask, and the buy-back HyperCore fills near
    ///      the mark never comes. Whatever a buyer does, stock and short must still match once the relayer is through.
    function test_lead_theHookSellsNothingItCannotBuyTheShortBackFor() public {
        _takeAndHedge();
        _mark(TESTNET_MARK_BPS);

        _buy(eve, 1e18);
        _relay();
        assertEq(core.szi(hedge), -_coreUnits(vault.inventory()), "short without stock");
    }

    /// @dev Lead "a liquidation does not check the mark price": with the mark under the short's limit price the vault pays
    ///      for stock that gets no short. It may refuse, but not end up with bare stock.
    function test_lead_aLiquidationWithTheMarkUnderTheLimitLeavesNoBareStock() public {
        _setPrice(CRASH_PX);
        _mark(BPS - 2 * _cap());

        vm.prank(keeper);
        try vault.liquidate(market, borrower, SEIZE) {} catch {}
        for (uint256 i; i < risk.get().maxTries; ++i) {
            _relay();
            _sync();
        }
        assertEq(core.szi(hedge), -_coreUnits(vault.inventory()), "stock without a short");
    }

    // ─── the share price ──────────────────────────────────────────────────

    /// @dev Within the limit the mark doesn't show in the share price at all, and everybody may come.
    function testFuzz_withinTheLimit_theMarkDoesntCount(uint256 units, uint64 mark) public {
        _hold(units);
        uint256 assets = _assets();
        _markAt(_markWithin(mark));

        assertEq(_assets(), assets);
        assertEq(vault.maxDeposit(eve), type(uint256).max);
        _deposit(eve, LP_DEPOSIT);
    }

    /// @dev Past it the short counts at the mark if that is worse, and no better than at the oracle price if it isn't.
    function testFuzz_pastTheLimit_theLowerCountsAndNobodyComes(uint256 units, uint64 mark) public {
        _hold(units);
        uint256 assets = _assets();
        mark = _markPast(mark);
        _markAt(mark);

        uint64 px = core.oraclePx();
        uint256 lost = mark > px ? uint256(_abs(core.szi(hedge))) * (mark - px) : 0; // size × raw price is USD 6 dec
        assertEq(_assets(), assets - lost);
        assertEq(vault.maxDeposit(eve), 0);
        assertEq(vault.maxMint(eve), 0);
    }

    /// @dev Whatever the gap, and whoever comes or leaves around it with however much: the LP who stayed has no less.
    function testFuzz_aGapThatOpensAndCloses_paysNobody(uint256 units, uint64 mark, uint256 stake) public {
        _hold(units);
        stake = bound(stake, 1e6, 10 * LP_DEPOSIT);
        uint256 before = _worth(lp);
        mark = _anyMark(mark);
        uint256 id = vm.snapshotState();

        _markAt(mark);
        if (vault.maxDeposit(eve) != 0) {
            uint256 late = _deposit(eve, stake);
            _mark(BPS);
            assertLe(_exit(eve, late), stake);
        }
        _mark(BPS);
        assertGe(_worth(lp) + 2, before, "came during the gap, left after it");

        vm.revertToState(id);
        uint256 early = _deposit(eve, stake);
        _markAt(mark);
        assertLe(_exit(eve, early), stake);
        _mark(BPS);
        assertGe(_worth(lp) + 2, before, "came before the gap, left during it");
    }

    // ─── what goes on during a gap ────────────────────────────────────────

    /// @dev Past the limit an LP can leave all the same. With the mark over the oracle it pays its part of the gap, so that
    ///      one which stays costs the others nothing. Deposits open again with the gap closed, at the old share price.
    function testFuzz_duringAGap_anLpCanLeaveAndDepositsReopenAfterIt(uint256 units, uint64 mark, uint256 stake)
        public
    {
        _hold(units);
        stake = bound(stake, 1e6, 10 * LP_DEPOSIT);
        uint256 shares = _deposit(eve, stake);
        uint256 worth = _worth(lp);
        mark = _markPast(mark);
        _markAt(mark);

        uint256 during = _worth(lp);
        uint256 left = _exit(eve, shares);
        assertEq(vault.queued(eve), 0, "all of it is paid");
        assertApproxEqAbs(left, stake * during / worth, stake / worth + 2, "at the price of that moment");
        assertGe(_worth(lp) + 2, during, "the gap may stay: the others pay no more than their part");
        assertEq(vault.maxDeposit(eve), 0, "still closed");

        _mark(BPS);
        assertEq(vault.maxDeposit(eve), type(uint256).max, "open again");
        assertGe(_worth(lp) + 2, worth);
        uint256 again = _deposit(eve, stake);
        assertApproxEqAbs(vault.previewRedeem(again), stake, 2);
    }

    /// @dev The operator can add or take out margin during a gap, which is when the short may need it. The transfer stays out
    ///      of the share price and is booked as the operator's. What has vested since is the LPs' as always.
    function testFuzz_duringAGap_marginCanBeMoved(uint256 units, uint64 mark, uint64 moved, bool toCore) public {
        _hold(units);
        uint256 assets = _assets();
        mark = _markPast(mark);
        _markAt(mark);
        uint256 during = _assets();
        // what is left still has to carry the short at any of these marks
        moved = uint64(bound(moved, 1, toCore ? 10 * CORE_MARGIN : CORE_MARGIN / 10));

        vm.startPrank(owner);
        vault.startMarginMove(moved, toCore);
        vm.expectRevert(ISeiz3Vault.LowMargin.selector);
        vault.unpause(); // it hasn't arrived yet
        vm.stopPrank();
        uint64 balance = core.dexBalance(hedge, DEX);
        core.forceDexBalance(hedge, toCore ? balance + moved : balance - moved);
        _post(gateway.executedNonce());
        assertEq(_assets(), during, "it shows, and doesn't count");

        vm.prank(owner);
        vault.unpause();
        assertEq(vault.pauseFlags(), 0);
        assertEq(vault.coreMargin(), toCore ? CORE_MARGIN + moved : CORE_MARGIN - moved);
        assertEq(_assets(), during, "booked as the operator's");
        assertEq(vault.maxDeposit(eve), 0, "the gap is still there");

        _mark(BPS);
        assertEq(_assets(), assets);
        assertEq(vault.maxDeposit(eve), type(uint256).max);
    }

    /// @dev The same while gains vest: the share price rises by just what has vested since, and by nothing else.
    function test_duringAGap_aTopUpLeavesOnlyVestedGainsInTheSharePrice() public {
        _takeAndHedge();
        _mark(TESTNET_MARK_BPS);
        uint256 assets = vault.totalAssets();
        uint256 locked = vault.lockedGain();
        assertGt(locked, 0, "setup: gains are vesting");

        _moveMargin(core.dexBalance(hedge, DEX) + CORE_MARGIN);
        uint256 vested = locked - vault.lockedGain();
        assertGt(vested, 0);
        assertEq(vault.totalAssets(), assets + vested);
        assertEq(vault.coreMargin(), 2 * CORE_MARGIN);
    }

    /// @dev A hedge that matches the stock stays as it is, also in a sync.
    function testFuzz_duringAGap_aSyncStillWorks(uint256 units, uint64 mark) public {
        _hold(units);
        _markAt(_anyMark(mark));
        uint64 orders = gateway.actionCount();
        _sync();
        assertEq(vault.pauseFlags(), 0);
        assertEq(gateway.actionCount(), orders);
    }

    /// @dev If the relayer goes away during a gap, LPs can leave after a day as at any other time.
    function test_duringAGap_theFloorStillApplies() public {
        _takeAndHedge();
        _mark(TESTNET_MARK_BPS);
        uint256 shares = vault.balanceOf(lp) / 2;
        vm.prank(lp);
        vault.requestWithdraw(shares);
        skip(gateway.GONE_AFTER() + 1);

        (HyperCoreGateway.Basis basis,,,) = gateway.valuation(uint64(_coreUnits(vault.inventory())));
        assertEq(uint8(basis), uint8(HyperCoreGateway.Basis.Floor));
        vm.prank(lp);
        vault.claimQueued();
        assertEq(vault.queued(lp), 0);
        assertGt(usdc.balanceOf(lp), 0);
    }

    /// @dev Without a short the gap costs nobody anything, and with one too small to close next to nothing. Otherwise a gap
    ///      that stays would keep a vault with nothing open shut.
    function testFuzz_withNothingOpen_aGapClosesNothing(uint64 left, uint64 mark) public {
        _setPrice(CRASH_PX);
        left = uint64(bound(left, 0, _minUnits(CRASH_PX) - 1));
        core.forcePosition(hedge, -int64(left), left * core.markPx());
        _markAt(_anyMark(mark));
        assertEq(vault.maxDeposit(eve), type(uint256).max);
        _deposit(eve, LP_DEPOSIT);
        assertApproxEqAbs(_exit(eve, vault.balanceOf(eve)), LP_DEPOSIT, 1);
    }

    // ─── the limit ────────────────────────────────────────────────────────

    /// @dev Only the owner sets it, and it applies at once: the same gap is within one limit and past the next lower one.
    function testFuzz_setMaxMarkGap_movesTheLimit(uint64 mark) public {
        _takeAndHedge();
        mark = _anyMark(mark);
        uint16 gap = uint16(_gapBps(mark));
        vm.assume(gap != 0);
        _markAt(mark);

        vm.expectEmit(address(gateway));
        emit HyperCoreGateway.MaxMarkGapSet(gap);
        vm.prank(owner);
        gateway.setMaxMarkGap(gap);
        assertEq(gateway.maxMarkGapBps(), gap);
        assertEq(vault.maxDeposit(eve), type(uint256).max, "at the limit");

        vm.prank(owner);
        gateway.setMaxMarkGap(gap - 1);
        assertEq(vault.maxDeposit(eve), 0, "past it");
    }

    function testFuzz_setMaxMarkGap_onlyTheOwner(address caller, uint16 bps) public {
        vm.assume(caller != owner);
        uint16 before = gateway.maxMarkGapBps();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller));
        vm.prank(caller);
        gateway.setMaxMarkGap(bps);
        assertEq(gateway.maxMarkGapBps(), before);
    }

    /// @dev Within the limit the gap can cost no more than the vault's orders may anyway.
    function test_maxMarkGap_startsAtHowFarTheVaultsOrdersMayFill() public view {
        assertEq(gateway.maxMarkGapBps(), DeployHelpers.defaultRisk().hedgeCapBps);
    }

    // ─── the hook ─────────────────────────────────────────────────────────

    /// @dev At any mark and for any purchase: HyperCore fills the buy-back of all that the hook sells.
    function testFuzz_whatTheHookSells_isBoughtBack(uint64 mark, uint256 amount) public {
        _takeAndHedge();
        _markAt(_anyMark(mark));
        uint256 stock = vault.inventory();
        uint256 limit = _shortBuyLimit();
        (uint256 capacity, uint256 ask,,) = hook.quote();
        assertEq(capacity != 0, core.markPx() <= limit, "it sells up to the limit, and not past it");
        if (capacity != 0) assertGe(ask, uint256(core.markPx()) * 10 ** SZ_DEC, "never under the mark");

        _buy(eve, bound(amount, _smallestFill(CRASH_PX), 2 * _maxChunk()));
        if (capacity != 0) assertLt(vault.inventory(), stock);
        else assertEq(vault.inventory(), stock);
        _relay();
        assertEq(core.szi(hedge), -_coreUnits(vault.inventory()));
    }

    /// @dev Stock that has lost its short needs no buy-back, so a gap is no reason to keep it: the hook sells just that part.
    function testFuzz_duringAGap_theHookSellsStockThatHasNoShort(uint64 mark, uint64 missing) public {
        _takeAndHedge();
        uint64 stock = uint64(_coreUnits(vault.inventory()));
        uint64 least = uint64(_minUnits(CRASH_PX));
        missing = uint64(bound(missing, least, stock - least));
        core.forcePosition(hedge, -int64(stock - missing), (stock - missing) * core.oraclePx());
        mark = uint64(bound(mark, _shortBuyLimit() + 1, 2 * uint256(core.oraclePx())));
        _markAt(mark);

        uint256 bare = uint256(missing) * 10 ** (18 - SZ_DEC);
        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, bare < _maxChunk() ? bare : _maxChunk());
        uint64 orders = gateway.actionCount();
        _buy(eve, capacity);
        assertEq(uint64(_coreUnits(vault.inventory())), stock - uint64(_coreUnits(capacity)));
        assertEq(gateway.actionCount(), orders, "nothing to buy back");
    }

    // ─── liquidations ─────────────────────────────────────────────────────

    /// @dev At any mark and for any size: the stock gets its whole short, or the vault doesn't buy it and says why.
    function testFuzz_aLiquidation_getsItsShortOrDoesntHappen(uint256 units, uint64 mark) public {
        _setPrice(CRASH_PX);
        _markAt(_anyMark(mark));
        uint256 cash = usdc.balanceOf(address(vault));
        uint256 seized = bound(units, _minUnits(CRASH_PX), uint64(_coreUnits(SEIZE))) * 10 ** (18 - SZ_DEC);
        uint64 px = core.oraclePx();
        bool fills = core.markPx() >= uint256(px) * (BPS - _cap()) / BPS;

        if (!fills) {
            vm.expectRevert(abi.encodeWithSelector(ISeiz3Vault.MarkUnderLimit.selector, core.markPx(), px));
        }
        _liquidate(seized);
        if (!fills) {
            assertEq(usdc.balanceOf(address(vault)), cash);
            return;
        }
        _relay();
        _sync();
        assertEq(core.szi(hedge), -_coreUnits(seized));
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev The last mark at which HyperCore fills the short is the last one the vault buys at.
    function test_aLiquidation_atTheLimitAndOneTickUnderIt() public {
        _setPrice(CRASH_PX);
        uint64 px = core.oraclePx();
        uint64 limit = uint64(uint256(px) * (BPS - _cap()) / BPS);
        _markAt(limit - 1);
        vm.expectRevert(abi.encodeWithSelector(ISeiz3Vault.MarkUnderLimit.selector, limit - 1, px));
        _liquidate(SEIZE);

        _markAt(limit);
        _liquidate(SEIZE);
        _relay();
        _sync();
        assertEq(core.szi(hedge), -_coreUnits(SEIZE));
    }

    // ─── the gateway's two new reads ──────────────────────────────────────

    /// @dev Like the other reads: nothing from a stale snapshot, and no price is not a price of 0. Neither is no mark.
    function test_pxToShort_failsClosed() public {
        uint16 cap = uint16(_cap());
        assertEq(gateway.pxToShort(cap), core.oraclePx());

        HyperCoreGateway.Snapshot memory s = _snapshot(0);
        s.markPx = 0;
        _postThis(s);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.MarkUnderLimit.selector, 0, s.oraclePx));
        gateway.pxToShort(cap);

        s.oraclePx = 0;
        _postThis(s);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.UnknownAsset.selector, PERP_INDEX));
        gateway.pxToShort(cap);

        uint64 at = gateway.lastSnapshot().observedAt;
        skip(uint256(gateway.maxStateAge()) + 1);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, at));
        gateway.pxToShort(cap);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, at));
        gateway.marginUsdc();
    }

    /// @dev The account value HyperCore goes by, at the mark, which the margin checks need; not the share price's.
    function testFuzz_marginUsdc_isTheAccountValue(int64 value, uint64 mark) public {
        HyperCoreGateway.Snapshot memory s = _snapshot(0);
        s.accountValue = value;
        s.markPx = mark;
        _postThis(s);
        assertEq(gateway.marginUsdc(), value > 0 ? uint64(value) : 0);
        assertEq(gateway.accountMarginSummary(DEX, address(vault)).accountValue, value);
    }

    /// @dev Long or short, a position counts at the oracle price: what HyperCore's account value says, moved from the mark.
    function testFuzz_usdcHeld_countsAPositionAtTheOraclePrice(int64 szi, uint64 mark) public {
        _setPrice(CRASH_PX);
        szi = int64(bound(szi, -_coreUnits(SEIZE), _coreUnits(SEIZE)));
        core.forcePosition(hedge, szi, _abs(szi) * core.markPx());
        (uint256 total,) = gateway.usdcHeld();
        _markAt(_markWithin(mark));
        (uint256 withGap, uint256 cash) = gateway.usdcHeld();
        assertEq(withGap, total);
        assertEq(cash, CORE_MARGIN);
    }

    /// @dev With no oracle price to count it at, a position is worth what HyperCore says.
    function testFuzz_usdcHeld_withoutAnOraclePriceIsTheAccountValue(uint256 units, uint64 mark) public {
        _hold(units);
        core.setMarkPx(_anyMark(mark));
        HyperCoreGateway.Snapshot memory s = _snapshot(gateway.executedNonce());
        s.oraclePx = 0;
        _postThis(s);
        (uint256 total,) = gateway.usdcHeld();
        assertEq(total, core.accountValue(hedge));
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The vault Idle with `units` of stock and its short, and every gain vested.
    function _hold(uint256 units) internal {
        _setPrice(CRASH_PX);
        _liquidate(bound(units, _minUnits(CRASH_PX), uint64(_coreUnits(SEIZE))) * 10 ** (18 - SZ_DEC));
        _relay();
        _sync();
        _wait(vault.GAIN_VESTING());
    }

    /// @dev What the vault has for its LPs, vested or not: time passing doesn't change it.
    function _assets() internal view returns (uint256) {
        return vault.totalAssets() + vault.lockedGain();
    }

    /// @dev From half to twice the oracle price, in HyperCore's raw units.
    function _anyMark(uint64 mark) internal view returns (uint64) {
        return uint64(bound(mark, core.oraclePx() / 2, 2 * uint256(core.oraclePx())));
    }

    function _markWithin(uint64 mark) internal view returns (uint64) {
        uint256 px = core.oraclePx();
        uint256 most = px * gateway.maxMarkGapBps() / BPS;
        return uint64(bound(mark, px - most, px + most));
    }

    /// @dev On either side, from the first raw unit that is a whole bp past the limit.
    function _markPast(uint64 mark) internal view returns (uint64) {
        uint256 px = core.oraclePx();
        uint256 least = (px * (gateway.maxMarkGapBps() + 1) + BPS - 1) / BPS;
        return uint64(mark % 2 == 0 ? bound(mark, px + least, 2 * px) : bound(mark, px / 2, px - least));
    }

    function _gapBps(uint64 mark) internal view returns (uint256) {
        uint64 px = core.oraclePx();
        return uint256(mark > px ? mark - px : px - mark) * BPS / px;
    }

    function _markAt(uint64 mark) internal {
        core.setMarkPx(mark);
        _post(gateway.executedNonce());
    }

    /// @dev The highest mark at which HyperCore fills a buy-back: the limit of an order the vault would send now.
    function _shortBuyLimit() internal view returns (uint256) {
        return Units.offsetPx(core.oraclePx(), uint16(_cap()), true, SZ_DEC);
    }

    /// @dev The most NVDAx one sale may take.
    function _maxChunk() internal view returns (uint256) {
        return Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
    }

    function _postThis(HyperCoreGateway.Snapshot memory s) internal {
        _nextBlock(1);
        s.observedAt = uint64(block.timestamp);
        vm.prank(relayer);
        gateway.relay(s);
    }

    /// @dev How far off the oracle the vault's orders may fill.
    function _cap() internal view returns (uint256) {
        return risk.get().hedgeCapBps;
    }

    /// @dev The mark at `bps` of the oracle, and a snapshot that shows it.
    function _mark(uint256 bps) internal {
        core.setMarkPx(uint64(uint256(core.oraclePx()) * bps / BPS));
        _post(gateway.executedNonce());
    }

    /// @dev Eve comes before or during the gap and leaves during or after it, if the vault lets her.
    function _enterAndLeaveAround(uint256 markBps) internal {
        uint256 id = vm.snapshotState();
        uint256 before = _worth(lp);
        _mark(markBps);
        if (vault.maxDeposit(eve) != 0) {
            uint256 late = _deposit(eve, LP_DEPOSIT / 2);
            _mark(BPS);
            _exit(eve, late);
        }
        _mark(BPS);
        assertGe(_worth(lp) + 1, before, "came during the gap, left after it");

        vm.revertToState(id);
        uint256 early = _deposit(eve, LP_DEPOSIT / 2);
        _mark(markBps);
        _exit(eve, early);
        _mark(BPS);
        assertGe(_worth(lp) + 1, before, "came before the gap, left during it");
    }

    /// @dev `who` buys `amount` NVDAx in the vault's pool: from the hook if it sells, from the curve otherwise.
    function _buy(address who, uint256 amount) internal {
        usdc.mint(who, 1_000_000e6);
        vm.startPrank(who);
        usdc.approve(address(swapRouter), type(uint256).max);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: !nvdax0, amountSpecified: int256(amount), sqrtPriceLimitX96: UnwindLib.noLimit(!nvdax0)
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
    }
}
