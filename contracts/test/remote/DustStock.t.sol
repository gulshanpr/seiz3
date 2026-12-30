// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 27 (.solidity-auditor/runs/20261223-030250/full-report.md), and its lead "Dust stock keeps the
///         withdrawal reserve locked". Whoever calls `liquidate` picks the size, so the vault can be left with less stock
///         than one Core size unit. Any stock at all, even dust that no order can hedge, held `withdrawReserve` back from
///         the LPs. And at some prices nobody could sell it: `unwindStep` reverted `Slippage` on dust worth a few
///         millionths of a USDC, because the pool rounds what it pays down and the least the vault took was not rounded.
/// @dev Sizes and prices come from the setup and RiskParams, so the tests hold for any of them. These tests failed before
///      the fix.
contract DustStockTest is RemoteBase {
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx

    address internal stranger = makeAddr("stranger");
    address internal buyer = makeAddr("buyer");

    // ─── the reported bug ─────────────────────────────────────────────────

    /// @dev The stranger pays only gas. The dust is worth a millionth of a USDC, and less than that after the pool's fee.
    function test_strangerCantLeaveStockThatCantBeSold() public {
        uint256 dust = Math.ceilDiv(1e18, CRASH_PX);
        _leaveDust(CRASH_PX, dust);

        _unwind();
        assertEq(vault.inventory(), 0, "sold");
        assertEq(vault.pauseFlags(), 0);
    }

    function testFuzz_unwind_sellsAnyDust(uint256 px, uint256 dust) public {
        dust = _anyDust(dust);
        _leaveDust(_anyPx(px), dust);

        _unwind();
        assertEq(vault.inventory(), 0, "sold");
        assertEq(vault.instantLiquidity(), _idle(), "nothing is held back any more");
    }

    /// @dev The LPs don't have to wait for that sale: the pool may be out of band, or nobody there to call it.
    function testFuzz_dustDoesntKeepTheReserveFromTheLps(uint256 px, uint256 dust) public {
        assertGt(risk.get().withdrawReserve, 0, "setup");
        dust = _anyDust(dust);
        _leaveDust(_anyPx(px), dust);

        assertEq(vault.inventory(), dust, "still there");
        assertEq(vault.instantLiquidity(), _idle());
    }

    /// @dev The hook sells whole Core size units, so a buyer who takes them all leaves the dust as well.
    function testFuzz_buyerLeavesNoStockThatCantBeSold(uint256 dust) public {
        dust = _anyDust(dust);
        _setPrice(CRASH_PX); // the pool is still at the price before, over the hook's ask
        vm.prank(stranger);
        vault.liquidate(market, borrower, _chunk() + dust);
        _settle();
        _buy(_chunk());
        _settle();
        assertEq(vault.inventory(), dust, "setup: the buyer took all but the dust");
        assertEq(vault.instantLiquidity(), _idle(), "nothing is held back for it");

        _wait(risk.cooldown());
        _movePool(CRASH_PX);
        _unwind();
        assertEq(vault.inventory(), 0, "sold");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Any amount under one Core size unit, each order of magnitude as likely as the next: what matters is how many
    ///      millionths of a USDC it is worth, and evenly spread, nearly all of it would be worth many thousands.
    function _anyDust(uint256 seed) internal pure returns (uint256) {
        uint256 most = 10 ** (seed % (18 - SZ_DEC) + 1);
        return bound(uint256(keccak256(abi.encode(seed))), most / 10, most - 1);
    }

    /// @dev Any price on HyperCore's grid at which the borrower can be liquidated (borrowed at 76% LTV, liquidatable over
    ///      77%), down to half of the highest.
    function _anyPx(uint256 seed) internal pure returns (uint256) {
        uint256 tick = 10 ** SZ_DEC;
        uint256 highest = START_PX * 76 / 77 / tick - 1;
        return bound(seed, highest / 2, highest) * tick;
    }

    /// @dev The most one unwind sells, NVDAx.
    function _chunk() internal view returns (uint256) {
        return Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
    }

    function _idle() internal view returns (uint256) {
        return usdc.balanceOf(address(vault));
    }

    /// @dev The stranger has the vault buy one full chunk and `dust` at `px`, then sell the chunk. The pool ends at `px`,
    ///      and the vault can sell again.
    function _leaveDust(uint256 px, uint256 dust) internal {
        _setPrice(px);
        vm.prank(stranger);
        vault.liquidate(market, borrower, _chunk() + dust);
        _settle();
        _movePool(px);
        _unwind();
        _settle();
        assertEq(vault.inventory(), dust, "setup: one full chunk sold");
        assertEq(vault.confirmedShort(), 0, "setup: and its short closed");
        _wait(risk.cooldown());
    }

    /// @dev The pool at `px`, as deep there as it was at the start.
    function _movePool(uint256 px) internal {
        _alignPool(px);
        _addLiquidity(_poolDepth(), 1000, bytes32(vm.getBlockTimestamp())); // the first range may end above this price
    }

    function _unwind() internal {
        vm.prank(stranger);
        vault.unwindStep();
    }

    /// @dev The relayer places the order in flight, then the stranger syncs.
    function _settle() internal {
        _relay();
        vm.prank(stranger);
        vault.syncHedge();
    }

    /// @dev Buy `nvdaxOut` in the vault's pool, whatever it costs.
    function _buy(uint256 nvdaxOut) internal {
        bool zeroForOne = !nvdax0;
        usdc.mint(buyer, 2 * Units.value(nvdaxOut, START_PX));
        vm.startPrank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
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
        vm.stopPrank();
    }
}
