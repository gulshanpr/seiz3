// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The hedge under random orderings of everything that sends an order (liquidations, hook purchases, unwinds and
///         syncs), with a relayer that can be late and a HyperCore that fills, half-fills or rejects each order.
/// @dev The test is its own handler: the fuzzer calls `doLiquidate`, `doBuy`, `doUnwind`, `doRelay` and `doSync`.
contract HedgeInvariantsTest is RemoteBase {
    uint256 internal constant UNIT = 1e15; // one Core size unit, 0.001 NVDA
    uint256 internal constant MAX_SEIZE = 10_000; // units per liquidation, five times maxUnhedged; also the vault's cap

    address internal whale = makeAddr("whale"); // a position large enough to stay liquidatable for a whole run
    address internal buyer = makeAddr("buyer");
    bool internal heldBackByNothingBigger; // `liquidate` reverted HedgePending with no bigger short in flight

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
        p.maxLiquidation = Units.value(MAX_SEIZE * UNIT, CRASH_PX);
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
        units = bound(units, 1, MAX_SEIZE);
        (int64 pending, uint8 tries) = _pending();
        bool waits = pending < 0 && (tries > 1 || units < _abs(pending)); // a short being retried holds back every one
        vm.prank(keeper);
        try vault.liquidate(market, whale, units * UNIT) {}
        catch (bytes memory err) {
            if (bytes4(err) == ISeiz3Vault.HedgePending.selector && !waits) heldBackByNothingBigger = true;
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
                amountSpecified: int256(bound(units, _smallestFill(CRASH_PX) / UNIT, capacity / UNIT) * UNIT),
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

    /// @dev Audit findings 02 and 05: anyone can start a buy-back or a small liquidation, so neither may keep the vault
    ///      out of a bigger one.
    function invariant_onlyABiggerShortHoldsALiquidationBack() public view {
        assertFalse(heldBackByNothingBigger);
    }

    /// @dev Each short is at least as big as all before it together, so a run at least doubles with every order on its
    ///      way from the smallest liquidation to the cap.
    function invariant_atMostOneBuyBackAndAShortRunInFlight() public view {
        uint256 buyBacks;
        uint256 shorts;
        uint256 total;
        uint64 n = gateway.actionCount();
        for (uint64 i = gateway.executedNonce() + 1; i <= n; ++i) {
            HyperCoreGateway.Order memory o = gateway.orders(i);
            if (o.isBuy) {
                ++buyBacks;
                continue;
            }
            assertGe(o.sz, total, "a liquidation never joins bigger shorts");
            total += o.sz;
            ++shorts;
        }
        assertLe(buyBacks, 1);
        assertLe(shorts, 1 + Math.log2(MAX_SEIZE / _minUnits(CRASH_PX)));
    }

    /// @dev Whatever fills late or not at all, and however many liquidations join in, the stock without a short is at most
    ///      one liquidation at the cap plus the drift the vault tolerates.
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
