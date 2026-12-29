// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 08: the vault and its hook checked the hedge only as it stood before a sale. A short already
///         `maxUnhedged` over the stock passed, and the sale then added up to `maxUnhedged` more. Now the hook sells only
///         what keeps the short within the limit, and the vault refuses anything beyond that.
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

    // ─── the short no longer ends up twice the limit over the stock ───────

    /// @dev HyperCore rejects one buy-back (an IOC order that finds no ask). The sync accepts the 2 NVDA that leaves,
    ///      since it is within the limit. The hook used to sell the next buyer 2 more on top.
    function test_hookFill_sellsNothingWhileTheShortIsAtTheLimit() public {
        _buy(2e18);
        core.setDropNext(1);
        _relay();
        _sync();
        assertEq(_overShort(), MAX, "at the limit, and the vault calls that hedged");
        (int64 delta,) = _pending();
        assertEq(delta, 0);

        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, 0, "no room for a sale");
        _buy(2e18);
        assertEq(nvdax.balanceOf(buyer), 4e18, "the buyer is served by the curve");
        assertEq(vault.inventory(), SEIZE - 2e18, "not by the vault");
        assertEq(_overShort(), MAX);
    }

    /// @dev The vault doesn't rely on the hook for it.
    function test_onHookFill_refusesASaleWhileTheShortIsAtTheLimit() public {
        _forceOverShort(MAX);
        _expectVaultRefuses(1e15);
        _expectVaultRefuses(2e18);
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

    /// @dev The hook's call to the vault, for a sale it wouldn't make itself.
    function _expectVaultRefuses(uint256 sold) internal {
        vm.prank(address(hook));
        vm.expectRevert(ISeiz3Vault.HedgeDrift.selector);
        vault.onHookFill(sold, Units.value(sold, CRASH_PX));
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
