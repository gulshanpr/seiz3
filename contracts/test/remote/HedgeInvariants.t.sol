// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The hedge under random orderings of everything that sends an order (liquidations, hook purchases, unwinds and
///         syncs), with a relayer that can be late and a HyperCore that fills, half-fills or rejects each order.
/// @dev The test is its own handler: the fuzzer calls `doLiquidate`, `doBuy`, `doUnwind`, `doRelay` and `doSync`.
contract HedgeInvariantsTest is RemoteBase {
    uint256 internal constant UNIT = 1e15; // one Core size unit, 0.001 NVDA
    uint256 internal constant MAX_SEIZE = 10_000; // units per liquidation, five times maxUnhedged

    address internal whale = makeAddr("whale"); // a position large enough to stay liquidatable for a whole run
    address internal buyer = makeAddr("buyer");
    bool internal heldBackWithoutAShort; // `liquidate` reverted HedgePending with no short in flight

    function setUp() public override {
        super.setUp();
        core.forceDexBalance(hedge, 10 * CORE_MARGIN); // these runs are about orders: margin never gets in the way
        _openBorrower(whale, 3000e18, 7600);
        usdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        _takeAndHedge();

        // the pool stays at $217, over the hook's ask; the wider band lets unwinds sell there too
        RiskParams.Params memory p = DeployHelpers.defaultRisk();
        p.oracleBandBps = 2000;
        _setRisk(p);
        vm.prank(owner);
        risk.setMarketOpen(true); // the short unwind cooldown

        bytes4[] memory actions = new bytes4[](5);
        actions[0] = this.doLiquidate.selector;
        actions[1] = this.doBuy.selector;
        actions[2] = this.doUnwind.selector;
        actions[3] = this.doRelay.selector;
        actions[4] = this.doSync.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── actions ──────────────────────────────────────────────────────────

    function doLiquidate(uint256 units) external {
        (int64 pending,) = _pending();
        vm.prank(keeper);
        try vault.liquidate(market, whale, bound(units, 1, MAX_SEIZE) * UNIT) {}
        catch (bytes memory err) {
            if (bytes4(err) == ISeiz3Vault.HedgePending.selector && pending >= 0) heldBackWithoutAShort = true;
        }
    }

    function doBuy(uint256 units) external {
        (uint256 capacity,,,) = hook.quote();
        if (capacity == 0) return; // the curve would fill it, not the vault
        bool zeroForOne = !nvdax0;
        vm.prank(buyer);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: int256(bound(units, 1, capacity / UNIT) * UNIT),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @dev After the cooldown, with a heartbeat from the relayer so the gateway stays fresh.
    function doUnwind() external {
        _nextBlock(risk.cooldown());
        _post(gateway.executedNonce());
        try vault.unwindStep() {} catch {}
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
        _nextBlock(5);
        _post(n);
    }

    function doSync() external {
        try vault.syncHedge() {} catch {}
    }

    // ─── what always holds ────────────────────────────────────────────────

    /// @dev Audit finding 02: anyone can start a buy-back, so one must never keep the vault out of a liquidation.
    function invariant_onlyAShortInFlightHoldsALiquidationBack() public view {
        assertFalse(heldBackWithoutAShort);
    }

    function invariant_atMostOneBuyBackAndOneShortInFlight() public view {
        uint256 buyBacks;
        uint256 shorts;
        uint64 n = gateway.actionCount();
        for (uint64 i = gateway.executedNonce() + 1; i <= n; ++i) {
            if (gateway.orders(i).isBuy) ++buyBacks;
            else ++shorts;
        }
        assertLe(buyBacks, 1);
        assertLe(shorts, 1);
    }

    /// @dev Whatever fills late or not at all, the stock without a short is at most one liquidation plus the drift the
    ///      vault tolerates.
    function invariant_unhedgedStockStaysWithinOneLiquidation() public view {
        int64 szi = core.szi(hedge);
        assertLe(szi, 0, "never long");
        assertLe(_coreUnits(vault.inventory()) + szi, int64(uint64(MAX_SEIZE) + risk.get().maxUnhedged));
    }

    /// @dev However a run ends, two rounds with a HyperCore that fills bring the short back to the stock.
    function afterInvariant() public {
        core.setFillBps(10_000);
        for (uint256 i; i < 2; ++i) {
            _relay();
            _sync();
        }
        (int64 pending,) = _pending();
        assertEq(pending, 0);
        assertEq(vault.confirmedShort(), core.szi(hedge));
        assertLe(_abs(_coreUnits(vault.inventory()) + core.szi(hedge)), risk.get().maxUnhedged);
        assertEq(vault.pauseFlags(), 0);
    }
}
