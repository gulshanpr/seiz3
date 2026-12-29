// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 08: the vault and its hook check the hedge only as it stands before a sale. A short that is
///         already `maxUnhedged` over the stock passes, and the sale then adds up to `maxUnhedged` more.
/// @dev Each test starts with the vault Idle, 40 NVDA of stock and a short of 40.
contract HookFillDriftTest is RemoteBase {
    int64 internal constant MAX = 2000; // maxUnhedged in Core size units: 2 NVDA

    address internal buyer = makeAddr("buyer");

    function setUp() public override {
        super.setUp();
        usdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        _takeAndHedge();
        assertEq(risk.get().maxUnhedged, uint64(MAX));
    }

    // ─── proof of concept: these pass on the vulnerable contracts ─────────

    /// @dev HyperCore rejects one buy-back (an IOC order that finds no ask). The sync accepts the 2 NVDA that leaves,
    ///      since it is within the limit, and the hook sells the next buyer 2 more.
    function test_poc_twoPurchasesLeaveTheShortTwiceTheLimitOverTheStock() public {
        _buy(2e18);
        core.setDropNext(1);
        _relay();
        _sync();
        assertEq(_overShort(), MAX, "at the limit, and the vault calls that hedged");
        (int64 delta,) = _pending();
        assertEq(delta, 0);

        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, 2e18, "the hook still offers a full fill");
        _buy(2e18);
        assertEq(vault.inventory(), SEIZE - 4e18, "the vault sold it");
        assertEq(_overShort(), 2 * MAX, "twice the limit");
    }

    /// @dev The vault doesn't catch it either: its own check has the same gap.
    function test_poc_theVaultAcceptsTheSaleToo() public {
        _forceOverShort(MAX);
        uint256 paid = Units.value(2e18, CRASH_PX);
        usdc.mint(address(vault), paid);
        vm.prank(address(hook));
        vault.onHookFill(2e18, paid);
        assertEq(_overShort(), 2 * MAX, "twice the limit");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Buy exactly `nvdaxOut` on the vault's pool. What the hook doesn't sell comes from the curve.
    function _buy(uint256 nvdaxOut) internal {
        bool zeroForOne = !nvdax0;
        vm.prank(buyer);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: int256(nvdaxOut),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @dev HyperCore's short, `units` larger than the stock (smaller if negative), and a snapshot that shows it.
    function _forceOverShort(int64 units) internal {
        int64 size = _coreUnits(vault.inventory()) + units;
        core.forcePosition(hedge, -size, uint64(size) * _raw(CRASH_PX));
        _post(gateway.executedNonce());
    }

    /// @dev How far HyperCore's short is over the vault's stock, in Core size units.
    function _overShort() internal view returns (int64) {
        return -core.szi(hedge) - _coreUnits(vault.inventory());
    }
}
