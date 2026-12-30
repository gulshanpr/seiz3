// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 28 under random orderings: HyperCore closes parts of the short, the account's margin goes up and
///         down, orders are filled, half filled or rejected, and in between the vault buys stock and sells it, to the pool
///         and to the hook's buyers.
/// @dev The test is its own handler. Each action checks what the vault did with it; the invariants read the verdicts. The
///      price stands still: it plays no part in which sales the hedge allows.
contract BareStockSaleInvariantsTest is RemoteBase {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant MAX_SEIZE = 10_000; // units per liquidation; also the vault's cap

    address internal whale = makeAddr("whale"); // a position large enough to stay liquidatable for a whole run
    address internal buyer = makeAddr("buyer");
    uint64 internal soldAt; // the snapshot the hook last sold on
    uint256 internal poolPx; // over the hook's ask and within the vault's band

    // what no action may ever do
    bool internal refusedForAMissingShort;
    bool internal pushedTheShortPastTheLimit;
    bool internal boughtBackTheWrongAmount;
    bool internal soldTwiceOnASnapshot;

    function setUp() public override {
        super.setUp();
        _openBorrower(whale, usdc.balanceOf(address(morpho)) * 1e18 / START_PX, 7600); // most of what is left to borrow
        usdc.mint(buyer, type(uint128).max);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        _takeAndHedge();
        RiskParams.Params memory p = risk.get();
        p.maxLiquidation = Units.value(MAX_SEIZE * UNIT, CRASH_PX);
        _setRisk(p);

        (, uint256 ask,,) = hook.quote();
        poolPx = ask + 1e4;
        _alignPool(poolPx);
        _addLiquidity(_poolDepth(), 1000, "crash");

        bytes4[] memory actions = new bytes4[](8);
        actions[0] = this.doLiquidate.selector;
        actions[1] = this.doRelay.selector;
        actions[2] = this.doSync.selector;
        actions[3] = this.doCoreCloses.selector;
        actions[4] = this.doMargin.selector;
        actions[5] = this.doUnpause.selector;
        actions[6] = this.doUnwind.selector;
        actions[7] = this.doBuy.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── actions ──────────────────────────────────────────────────────────

    function doLiquidate(uint256 units) external {
        vm.prank(keeper);
        try vault.liquidate(market, whale, bound(units, _minUnits(CRASH_PX), MAX_SEIZE) * UNIT) {} catch {}
    }

    /// @dev Place and acknowledge every waiting order; `outcomes` picks what HyperCore does with each.
    function doRelay(uint256 outcomes) external {
        uint64 n = gateway.actionCount();
        for (uint64 i = gateway.executedNonce() + 1; i <= n; ++i) {
            core.setFillBps(uint16(outcomes % 3 * 5000)); // rejected, half filled or filled
            outcomes /= 3;
            _place(i);
            core.processBlock();
        }
        _nextBlock(risk.get().orderDelaySec);
        _post(n);
    }

    function doSync() external {
        try vault.syncHedge() {} catch {}
    }

    /// @dev The account has just been read, so the vault's next sync or sale sees exactly this.
    function doCoreCloses(uint256 units) external {
        uint64 short = _abs(core.szi(hedge));
        _hold(short - uint64(bound(units, 0, short)), core.accountValue(hedge));
    }

    /// @dev From nothing to twice what the stock needs.
    function doMargin(uint256 value) external {
        _hold(_abs(core.szi(hedge)), bound(value, 0, Units.value(vault.inventory(), CRASH_PX)));
    }

    function doUnpause() external {
        vm.prank(owner);
        vault.unpause();
    }

    function doUnwind() external {
        _wait(risk.cooldown());
        _resetPool();
        int64 before = _overShort();
        uint256 stock = vault.inventory();
        try vault.unwindStep() {
            _checkSale(stock);
        } catch (bytes memory err) {
            if (bytes4(err) == ISeiz3Vault.HedgeDrift.selector && before <= _limit()) refusedForAMissingShort = true;
        }
    }

    function doBuy(uint256 units, bool newSnapshot) external {
        if (newSnapshot) _post(gateway.executedNonce());
        _resetPool();
        (uint256 capacity,,,) = hook.quote();
        if (capacity == 0) return; // the curve would fill it, not the vault
        uint64 snapshot = gateway.lastSnapshot().observedAt;
        if (snapshot == soldAt) soldTwiceOnASnapshot = true;
        soldAt = snapshot;

        uint256 stock = vault.inventory();
        bool zeroForOne = !nvdax0;
        vm.prank(buyer);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: int256(bound(units, _smallestFill(CRASH_PX) / UNIT, capacity / UNIT) * UNIT),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        _checkSale(stock);
    }

    // ─── what always holds ────────────────────────────────────────────────

    /// @dev The reported finding: only a short that is too big may stop a sale.
    function invariant_aMissingShortNeverStopsASale() public view {
        assertFalse(refusedForAMissingShort);
    }

    function invariant_noSaleLeavesTheShortPastTheLimit() public view {
        assertFalse(pushedTheShortPastTheLimit);
    }

    /// @dev What the short is over the stock, and nothing while it isn't.
    function invariant_everySaleBuysBackWhatIsOver() public view {
        assertFalse(boughtBackTheWrongAmount);
    }

    function invariant_theHookSellsOncePerSnapshot() public view {
        assertFalse(soldTwiceOnASnapshot);
    }

    /// @dev However a run ends: HyperCore closes the short, takes all of the margin and no more orders. The stock can
    ///      still be sold, and the vault then opens again without the owner.
    function afterInvariant() public {
        core.setFillBps(0);
        _hold(0, 0);
        _relay();
        _sync();
        uint64 orders = gateway.actionCount();
        for (uint256 steps = 1 + vault.inventory() / _chunk(); vault.inventory() != 0; --steps) {
            assertGt(steps, 0, "every step sells a full chunk");
            _wait(risk.cooldown());
            _resetPool();
            vault.unwindStep();
        }
        assertEq(gateway.actionCount(), orders, "without HyperCore");
        _sync();
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Right after a sale, with `stock` before it.
    function _checkSale(uint256 stock) internal {
        int64 over = _overShort();
        (int64 delta,) = _pending();
        if (vault.inventory() < stock && over > _limit()) pushedTheShortPastTheLimit = true;
        if (delta != (over > 0 ? over : int64(0))) boughtBackTheWrongAmount = true;
    }

    /// @dev Back to where the hook and `unwindStep` both sell. This swap isn't a buyer: the hook sells it nothing.
    function _resetPool() internal {
        Seiz3HookRemote.Settings memory s = hook.settings();
        s.fillsEnabled = false;
        vm.prank(owner);
        hook.setSettings(s);
        _alignPool(poolPx);
        s.fillsEnabled = true;
        vm.prank(owner);
        hook.setSettings(s);
    }

    /// @dev The account is short `units`, opened at the current price, and worth `value`.
    function _hold(uint64 units, uint256 value) internal {
        core.forcePosition(hedge, -int64(units), units * core.markPx());
        core.forceDexBalance(hedge, uint64(value));
        _post(gateway.executedNonce());
    }

    /// @dev How far HyperCore's short is over the vault's stock, in Core size units.
    function _overShort() internal view returns (int64) {
        return -core.szi(hedge) - _coreUnits(vault.inventory());
    }

    function _limit() internal view returns (int64) {
        return int64(risk.get().maxUnhedged);
    }

    function _chunk() internal view returns (uint256) {
        return Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
    }
}
