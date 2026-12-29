// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The unwind cooldown under random orderings of purchases, liquidations, unwinds, syncs and market hours: only
///         the vault's own last push into the pool may hold the next one back, and it always does.
/// @dev The test is its own handler: the fuzzer calls the `do…` functions. Sizes and times come from the setup and from
///      RiskParams, so the runs mean the same at any price, stock, chunk and cooldown.
contract UnwindPaceInvariantsTest is RemoteBase {
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit

    address internal whale = makeAddr("whale"); // a position large enough to stay liquidatable for a whole run
    address internal buyer = makeAddr("buyer");
    uint256 internal lastPush; // when `unwindStep` last sold something
    bool internal heldBackByOthers; // `unwindStep` reverted Cooldown though the last push was long enough ago
    bool internal pushedTooSoon; // `unwindStep` ran inside the cooldown

    function setUp() public override {
        super.setUp();
        core.forceDexBalance(hedge, 10 * CORE_MARGIN); // these runs are about pace: margin never gets in the way
        _openBorrower(whale, usdc.balanceOf(address(morpho)) * 1e18 / START_PX, 7600); // most of what is left to borrow
        usdc.mint(buyer, type(uint128).max);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        _takeAndHedge();

        // the pool stays at the price before the crash, over the hook's ask; the wider band lets unwinds sell there too
        RiskParams.Params memory p = risk.params();
        p.oracleBandBps = uint16(2 * Units.diffBps(START_PX, CRASH_PX));
        _setRisk(p);

        bytes4[] memory actions = new bytes4[](6);
        actions[0] = this.doBuy.selector;
        actions[1] = this.doUnwind.selector;
        actions[2] = this.doLiquidate.selector;
        actions[3] = this.doSettle.selector;
        actions[4] = this.doRingTheBell.selector;
        actions[5] = this.doWait.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── actions ──────────────────────────────────────────────────────────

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

    function doUnwind() external {
        bool cooling = lastPush != 0 && vm.getBlockTimestamp() < lastPush + risk.cooldown();
        try vault.unwindStep() {
            if (cooling) pushedTooSoon = true;
            lastPush = vm.getBlockTimestamp();
        } catch (bytes memory err) {
            if (bytes4(err) == ISeiz3Vault.Cooldown.selector && !cooling) heldBackByOthers = true;
        }
    }

    function doLiquidate(uint256 units) external {
        vm.prank(keeper);
        try vault.liquidate(market, whale, bound(units, 1, SEIZE / UNIT / 4) * UNIT) {} catch {}
    }

    function doSettle() external {
        _relay();
        try vault.syncHedge() {} catch {}
    }

    function doRingTheBell(bool open) external {
        vm.prank(owner);
        risk.setMarketOpen(open);
    }

    function doWait(uint256 secs) external {
        _wait(bound(secs, 1, uint256(risk.params().cooldownClosedSec) * 4 / 3));
    }

    // ─── what always holds ────────────────────────────────────────────────

    /// @dev Audit finding 7: anyone can buy from the hook, so a purchase must never hold an unwind back.
    function invariant_onlyThePushBeforeHoldsAnUnwindBack() public view {
        assertFalse(heldBackByOthers);
        assertEq(vault.lastUnwindAt(), lastPush);
    }

    function invariant_pushesStayACooldownApart() public view {
        assertFalse(pushedTooSoon);
    }
}
