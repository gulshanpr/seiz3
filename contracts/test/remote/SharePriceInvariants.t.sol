// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 3 as a rule instead of a list of attacks: in whatever order they come, no public call raises the
///         share price, and none lowers it while a gain is still locked. So there is no moment to deposit or redeem
///         around, with a flash loan or without one. Only time (gains vest) and the relayer's snapshots move it.
/// @dev The test is its own handler: the fuzzer calls the `do…` functions. Each one gets the vault ready for its call and
///      compares the share price right before and right after it.
contract SharePriceInvariantsTest is RemoteBase {
    uint256 internal constant UNIT = 1e15; // one Core size unit, 0.001 NVDA
    uint256 internal constant ROUNDING = 2; // in millionths of a USDC, on the LP's 100,000

    address internal risky = makeAddr("risky"); // a position large enough to stay liquidatable for a whole run
    address internal whale = makeAddr("whale"); // an LP who comes and goes
    address internal buyer = makeAddr("buyer");

    uint256 internal px = CRASH_PX;
    bytes4 internal raisedBy; // the last call that raised the share price
    bytes4 internal loweredBy; // and the last one that lowered it with a gain still locked

    function setUp() public virtual override {
        super.setUp();
        _addLiquidity(_poolDepth(), 3000, "wide"); // the pool can trade at every price these runs reach
        _deposit(whale, LP_DEPOSIT);
        core.forceDexBalance(hedge, 20 * CORE_MARGIN); // enough for any short, and shares worth more than the idle USDC
        _openBorrower(risky, 3000e18, 7600);
        usdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        vm.prank(whale);
        usdc.approve(address(vault), type(uint256).max);
        _takeAndHedge();

        bytes4[] memory actions = new bytes4[](12);
        actions[0] = this.doDeposit.selector;
        actions[1] = this.doRedeem.selector;
        actions[2] = this.doRequestWithdraw.selector;
        actions[3] = this.doClaim.selector;
        actions[4] = this.doLiquidate.selector;
        actions[5] = this.doBuy.selector;
        actions[6] = this.doUnwind.selector;
        actions[7] = this.doSync.selector;
        actions[8] = this.doRelay.selector;
        actions[9] = this.doMovePrice.selector;
        actions[10] = this.doRingTheBell.selector;
        actions[11] = this.doWait.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── what anyone can call ─────────────────────────────────────────────

    function doDeposit(uint256 assets) external {
        assets = bound(assets, 1, LP_DEPOSIT);
        usdc.mint(whale, assets);
        uint256 before = _worth(lp);
        vm.prank(whale);
        vault.deposit(assets, whale);
        _compare(before);
    }

    function doRedeem(uint256 shares) external {
        shares = bound(shares, 0, vault.maxRedeem(whale));
        uint256 before = _worth(lp);
        vm.prank(whale);
        vault.redeem(shares, whale, whale);
        _compare(before);
    }

    /// @dev Pays at once if idle USDC covers it, and queues the shares if not.
    function doRequestWithdraw(uint256 shares) external {
        uint256 held = vault.balanceOf(whale);
        if (held == 0) return;
        shares = bound(shares, 1, held);
        uint256 before = _worth(lp);
        vm.prank(whale);
        vault.requestWithdraw(shares);
        _compare(before);
    }

    function doClaim() external {
        if (vault.queued(whale) == 0) return;
        uint256 before = _worth(lp);
        vm.prank(whale);
        vault.claimQueued();
        _compare(before);
    }

    /// @dev Also with an order in flight, whether or not the vault takes it then.
    function doLiquidate(uint256 units, bool settled) external {
        if (settled) _settle();
        units = bound(units, 1, 10_000);
        uint256 before = _worth(lp);
        vm.prank(keeper);
        vault.liquidate(market, risky, units * UNIT);
        _compare(before);
    }

    /// @dev Up to twice what the hook sells in one go; the curve fills the rest.
    function doBuy(uint256 units) external {
        _settle();
        (, uint256 ask,,) = hook.quote();
        _movePoolTo(ask * 10_005 / 10_000);
        (uint256 capacity,,,) = hook.quote();
        if (capacity == 0) return; // no stock
        units = bound(units, 1, 2 * capacity / UNIT);
        bool zeroForOne = !nvdax0;
        uint256 before = _worth(lp);
        vm.prank(buyer);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: int256(units * UNIT),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        _compare(before);
    }

    /// @dev With the pool anywhere `unwindStep` accepts it, over the oracle or under it.
    function doUnwind(uint256 poolBps) external {
        if (vault.inventory() == 0) return;
        _settle();
        _wait(risk.cooldown());
        _movePoolTo(px * bound(poolBps, 9940, 10_149) / 10_000);
        uint256 before = _worth(lp);
        vault.unwindStep();
        _compare(before);
    }

    function doSync() external {
        uint256 before = _worth(lp);
        vault.syncHedge();
        _compare(before);
    }

    // ─── what moves the share price, or the terms of a sale ───────────────

    /// @dev The relayer places what is queued while the book trades up to 0.5% off the oracle, then reports.
    function doRelay(uint256 bookBps) external {
        core.setMarkPx(uint64(uint256(_raw(px)) * bound(bookBps, 9950, 10_050) / 10_000));
        _relay();
        core.setMarkPx(_raw(px));
        _post(gateway.executedNonce());
    }

    function doMovePrice(uint256 to) external {
        px = bound(to, 180e3, 213e3) * 1e3; // on HyperCore's price grid; `risky` stays liquidatable
        _setPrice(px);
    }

    function doRingTheBell(bool open) external {
        vm.prank(owner);
        risk.setMarketOpen(open);
    }

    function doWait(uint256 secs) external {
        _wait(bound(secs, 1, 6 hours));
    }

    // ─── what always holds ────────────────────────────────────────────────

    function invariant_noCallRaisesTheSharePrice() public view {
        assertEq(raisedBy, bytes4(0));
    }

    function invariant_noCallLowersItWhileAGainIsLocked() public view {
        assertEq(loweredBy, bytes4(0));
    }

    /// @dev However a run ends, nothing stays locked: a day later all of it is in the share price.
    function afterInvariant() public virtual {
        _wait(vault.GAIN_VESTING());
        assertEq(vault.lockedGain(), 0);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev `msg.sig` is the handler the fuzzer called.
    function _compare(uint256 before) internal {
        uint256 price = _worth(lp);
        if (price > before + ROUNDING) raisedBy = msg.sig;
        if (price + ROUNDING < before && vault.lockedGain() != 0) loweredBy = msg.sig;
    }

    /// @dev Sales wait for the order in flight. One priced before the stock moved needs a second try.
    function _settle() internal {
        for (uint256 i; i < 2; ++i) {
            (int64 pending,) = _pending();
            if (pending == 0) return;
            _relay();
            _sync();
        }
    }

    /// @dev Arbitrage, with the hook's fills off so that this doesn't buy from the vault itself.
    function _movePoolTo(uint256 usd6) internal {
        _setFills(false);
        _alignPool(usd6);
        _setFills(true);
    }

    function _setFills(bool enabled) internal {
        Seiz3HookRemote.Settings memory h = hook.settings();
        h.fillsEnabled = enabled;
        vm.prank(owner);
        hook.setSettings(h);
    }
}
