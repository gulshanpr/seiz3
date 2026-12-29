// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 7 (.solidity-auditor/runs/20261223-030250/full-report.md): a hook purchase of any size restarts
///         the cooldown between unwinds, so a buyer of 0.001 NVDA every five minutes keeps the vault from selling.
/// @dev Each test starts after hours with 40 NVDA of hedged stock, no order in flight, and the pool just over the hook's
///      ask, where the bots keep it: the hook sells there and `unwindStep` may sell too.
contract UnwindCooldownTest is RemoteBase {
    uint256 internal constant DUST = 1e15; // one Core size unit: 0.001 NVDA, about $0.20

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

    function test_dustPurchase_restartsTheCooldown() public {
        _wait(cooldown); // nothing sold for five minutes: the vault may unwind
        _buy(DUST);
        _relay();
        _sync();

        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.Cooldown.selector);
        vault.unwindStep();
    }

    /// @dev The buyer has no race to win: it buys a second before the cooldown ends, when nobody can unwind yet.
    function test_dustPurchases_stopTheUnwindForADay() public {
        uint256 purse = usdc.balanceOf(buyer);
        uint256 end = vm.getBlockTimestamp() + 1 days;
        while (vm.getBlockTimestamp() < end) {
            _buy(DUST);
            _relay();
            _sync();
            _wait(vault.lastUnwindAt() + cooldown - 1 - vm.getBlockTimestamp());
            vm.prank(keeper);
            vm.expectRevert(ISeiz3Vault.Cooldown.selector);
            vault.unwindStep();
        }

        assertGt(vault.inventory(), SEIZE - 0.3e18, "40 NVDA should have been sold in 100 minutes");
        assertLt(purse - usdc.balanceOf(buyer), 60e6, "for less than 60 USDC, and the buyer keeps the stock");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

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
