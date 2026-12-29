// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 7 (.solidity-auditor/runs/20261223-030250/full-report.md): a hook purchase of any size used to
///         restart the cooldown between unwinds, so a buyer of 0.001 NVDA every five minutes kept the vault from selling
///         for as long as it liked. Now only `unwindStep` starts it.
///         Not covered here: a buy-back in flight still holds an unwind back until it is synced, whatever its size, so a
///         buyer who returns after every sync can still block it. That is finding 12 (no minimum fill in the hook).
/// @dev Each test starts after hours with 40 NVDA of hedged stock, no order in flight, and the pool just over the hook's
///      ask, where the bots keep it: the hook sells there and `unwindStep` may sell too.
contract UnwindCooldownTest is RemoteBase {
    uint256 internal constant DUST = 1e15; // one Core size unit: 0.001 NVDA, about $0.20
    uint256 internal constant CHUNK = 2e18; // the most one sale can move (maxUnhedged)

    address internal buyer = makeAddr("buyer");
    uint256 internal cooldown;

    function setUp() public override {
        super.setUp();
        _takeAndHedge();
        (, uint256 ask,,) = hook.quote();
        _alignPool(ask * 10_005 / 10_000);
        cooldown = risk.cooldown();

        usdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
    }

    // ─── purchases no longer hold the unwind back ─────────────────────────

    function test_unwindStep_rightAfterADustPurchaseSettles() public {
        _wait(cooldown);
        _buy(DUST);
        _settle();

        _unwind();
        assertEq(vault.inventory(), SEIZE - DUST - CHUNK);
    }

    /// @dev The buyer that used to stop the unwind: 0.001 NVDA a second before every cooldown ends. The vault sells its
    ///      40 NVDA as fast as it would alone, a chunk every five minutes and the seconds a buy-back takes.
    function test_unwind_keepsItsPaceUnderDustPurchases() public {
        uint256 start = vm.getBlockTimestamp();
        uint256 steps;
        while (vault.inventory() != 0) {
            _unwind();
            _settle();
            ++steps;
            if (vault.inventory() == 0) break;
            _wait(vault.lastUnwindAt() + cooldown - 1 - vm.getBlockTimestamp());
            _buy(DUST);
            _settle();
        }

        assertEq(steps, 20, "40 NVDA in chunks of 2");
        assertLt(vm.getBlockTimestamp() - start, 20 * (cooldown + 10), "under two hours");
        assertEq(core.szi(hedge), 0, "the short is closed");
    }

    // ─── the vault's own sells still wait for each other ──────────────────

    function test_unwindStep_waitsOutItsOwnCooldown() public {
        _assertWaitsForTheLastPush(300);
        vm.prank(owner);
        risk.setMarketOpen(true);
        _wait(300);
        _assertWaitsForTheLastPush(10);
    }

    /// @dev Any purchase at any time after a push. The cooldown ends when it would have ended without it, to the second.
    function testFuzz_purchase_leavesTheCooldownAlone(uint256 size, uint256 delay) public {
        size = bound(size, 1, CHUNK / DUST) * DUST;
        _unwind();
        uint64 pushedAt = vault.lastUnwindAt();
        _settle();
        _wait(bound(delay, 1, 280)); // leaves a few seconds to settle the purchase before the cooldown ends
        _buy(size);
        assertEq(vault.inventory(), SEIZE - CHUNK - size, "filled by the vault, cooldown or not");
        assertEq(vault.lastUnwindAt(), pushedAt);
        _settle();

        _wait(pushedAt + cooldown - 1 - vm.getBlockTimestamp());
        vm.expectRevert(ISeiz3Vault.Cooldown.selector);
        vault.unwindStep();
        _wait(1);
        _unwind();
        assertEq(vault.lastUnwindAt(), pushedAt + cooldown);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _assertWaitsForTheLastPush(uint256 secs) internal {
        assertEq(risk.cooldown(), secs);
        _unwind();
        _settle();
        _wait(vault.lastUnwindAt() + secs - 1 - vm.getBlockTimestamp());
        vm.expectRevert(ISeiz3Vault.Cooldown.selector);
        vault.unwindStep();
        _wait(1);
        _unwind();
        _settle();
    }

    function _unwind() internal {
        vm.prank(keeper);
        vault.unwindStep();
    }

    /// @dev The relayer fills the buy-back and the keeper confirms it.
    function _settle() internal {
        _relay();
        _sync();
    }

    /// @dev USDC → exactly `nvdaxOut` NVDAx, through the public router.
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
}
