// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 27 (.solidity-auditor/runs/20261223-030250/full-report.md), and its lead "Dust stock keeps the
///         withdrawal reserve locked". Whoever calls `liquidate` picks the size, so the vault can be left with less stock
///         than one Core size unit. Any stock at all, even dust that no order can hedge, held `withdrawReserve` back from
///         the LPs. And at some prices nobody could sell it: `unwindStep` reverted `Slippage` on dust worth a few
///         millionths of a USDC, because the pool rounds what it pays down and the least the vault took was not rounded.
///         Now that least is rounded down too, and stock under one Core size unit counts as none, as in `syncHedge`.
/// @dev Sizes, prices and limits come from the setup, RiskParams and the hook, so the tests hold for any of them.
contract DustStockTest is RemoteBase {
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant BPS = 10_000;

    address internal stranger = makeAddr("stranger");
    address internal buyer = makeAddr("buyer");

    // ─── the reported bug (these four failed before the fix) ──────────────

    /// @dev The stranger pays only gas. The dust is worth a millionth of a USDC, and less than that after the pool's fee.
    function test_strangerCantLeaveStockThatCantBeSold() public {
        uint256 dust = Math.ceilDiv(1e18, CRASH_PX);
        _leaveStock(CRASH_PX, dust);

        _unwind();
        assertEq(vault.inventory(), 0, "sold");
        assertEq(vault.pauseFlags(), 0);
    }

    function testFuzz_unwind_sellsAnyDust(uint256 px, uint256 dust) public {
        dust = _anyDust(dust);
        _leaveStock(_anyPx(px), dust);

        _unwind();
        assertEq(vault.inventory(), 0, "sold");
        assertEq(vault.instantLiquidity(), _idle(), "nothing is held back any more");
    }

    /// @dev The LPs don't have to wait for that sale: the pool may be out of band, or nobody there to call it.
    function testFuzz_dustDoesntKeepTheReserveFromTheLps(uint256 px, uint256 dust) public {
        assertGt(risk.get().withdrawReserve, 0, "setup");
        dust = _anyDust(dust);
        _leaveStock(_anyPx(px), dust);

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

    // ─── what the LPs get out ─────────────────────────────────────────────

    /// @dev Nobody can sell the dust while the pool is out of band, and the only LP leaves with all it has all the same.
    function testFuzz_lpLeavesWhileTheDustCantBeSold(uint256 dust) public {
        _leaveStock(CRASH_PX, _anyDust(dust));
        _movePool(CRASH_PX * (BPS - 2 * uint256(risk.get().oracleBandBps)) / BPS);
        vm.expectRevert(ISeiz3Vault.OracleBand.selector);
        vault.unwindStep();

        uint256 shares = vault.balanceOf(lp);
        uint256 worth = _worth(lp);
        assertGt(worth, _idle() - risk.get().withdrawReserve, "setup: it needs a part of the reserve");
        assertEq(vault.maxRedeem(lp), shares);
        vm.prank(lp);
        vault.redeem(shares, lp, lp);
        assertEq(usdc.balanceOf(lp), worth);
    }

    /// @dev One Core size unit decides: from there on an order can hedge it, and the reserve is held back as before. With
    ///      that much stock every exit goes through the queue, so it shows in what a claim leaves in the vault.
    function testFuzz_reserveIsHeldFromOneSizeUnitOn(uint256 px, uint256 units, uint256 dust) public {
        units = bound(units, 1, risk.get().maxUnhedged);
        _leaveStock(_anyPx(px), units * UNIT + bound(dust, 0, UNIT - 1));
        _wait(vault.GAIN_VESTING()); // a share price that still rises leaves a little more behind

        _exit(lp, vault.balanceOf(lp));
        assertGt(vault.queued(lp), 0, "the rest has to wait");
        assertApproxEqAbs(_idle(), risk.get().withdrawReserve, 2);
    }

    /// @dev Also while an order is in flight, whatever stock is left. Once it is settled, dust holds nothing back.
    function testFuzz_reserveIsHeldForTheOrderInFlight(uint256 px, uint256 dust) public {
        _sellTheChunk(_anyPx(px), _anyDust(dust));
        (int64 delta,) = _pending();
        assertGt(delta, 0, "setup: the buy-back is on its way");
        _wait(vault.GAIN_VESTING());

        _exit(lp, vault.balanceOf(lp));
        assertGt(vault.queued(lp), 0, "the rest has to wait");
        assertApproxEqAbs(_idle(), risk.get().withdrawReserve, 2);

        _sync();
        vm.prank(lp);
        vault.claimQueued();
        assertApproxEqAbs(_idle(), 0, 2, "the reserve is paid out too");
    }

    // ─── what the vault takes for its stock ───────────────────────────────

    /// @dev Dust sells wherever the pool's price, less its fee, is within `maxSlippageBps` of the oracle.
    function testFuzz_unwind_sellsDustAtEveryPriceWithinTheLimit(uint256 px, uint256 dust, uint256 slip, uint256 poolPx)
        public
    {
        px = _anyPx(px);
        slip = bound(slip, 0, risk.get().oracleBandBps);
        _leaveStock(px, _anyDust(dust));
        _setSlippage(slip);
        _movePool(bound(poolPx, _lowestPoolPx(px, slip) + 1, px * (BPS + risk.get().oracleBandBps) / BPS));

        _unwind();
        assertEq(vault.inventory(), 0);
    }

    /// @dev The check still does its job from the smallest stock an order can hedge: under that price nothing is sold.
    function testFuzz_unwind_refusesABadPriceFromOneSizeUnitOn(uint256 px, uint256 stock, uint256 slip, uint256 poolPx)
        public
    {
        px = _anyPx(px);
        slip = bound(slip, 0, risk.get().oracleBandBps);
        stock = bound(stock, UNIT, _chunk());
        _leaveStock(px, stock);
        _setSlippage(slip);
        uint256 lowest = _lowestPoolPx(px, slip);
        uint256 margin = Math.ceilDiv(2 * lowest, Units.value(UNIT, px)); // what rounding can hide on one size unit
        _movePool(bound(poolPx, px * (BPS - risk.get().oracleBandBps) / BPS + 1, lowest - margin));

        vm.expectRevert(ISeiz3Vault.Slippage.selector);
        vault.unwindStep();
        assertEq(vault.inventory(), stock);
    }

    /// @dev To the unit, for any stock: a sale goes through if, and only if, the pool pays the value at the Core oracle less
    ///      `maxSlippageBps`, rounded down. What it pays is measured on the same sale without a limit.
    function testFuzz_unwind_minimumIsExact(uint256 px, uint256 stock, uint256 slip, uint256 poolPx) public {
        px = _anyPx(px);
        uint256 band = risk.get().oracleBandBps;
        stock = stock % 2 == 0 ? _anyDust(stock) : bound(stock, 1, _chunk());
        _leaveStock(px, stock);
        _movePool(bound(poolPx, px * (BPS - band) / BPS + 1, px * (BPS + band) / BPS));

        uint256 before = _idle();
        uint256 clean = vm.snapshotState();
        _setSlippage(BPS - 1);
        _unwind();
        uint256 paid = _idle() - before;
        uint256 value = Units.value(stock - vault.inventory(), px);
        vm.revertToState(clean);

        slip = bound(slip, 0, band);
        _setSlippage(slip);
        if (paid < value * (BPS - slip) / BPS) vm.expectRevert(ISeiz3Vault.Slippage.selector);
        vault.unwindStep();
        assertEq(_idle() - before, paid < value * (BPS - slip) / BPS ? 0 : paid);
    }

    // ─── over several liquidations ────────────────────────────────────────

    /// @dev Dust that nobody sold joins the next liquidation's stock. However it adds up, all of it is hedged and sold.
    function testFuzz_dustJoinsTheNextLiquidation(uint256[3] memory dust, uint256[3] memory units) public {
        uint256 left;
        for (uint256 i; i < dust.length; ++i) {
            _setPrice(START_PX);
            address who = address(uint160(0xD0000 + i)); // a liquidation leaves the last one healthier
            _openBorrower(who, COLLATERAL, 7600);
            _setPrice(CRASH_PX);
            uint256 bought = bound(units[i], _minUnits(CRASH_PX), risk.get().maxUnhedged) * UNIT + _anyDust(dust[i]);
            vm.prank(stranger);
            vault.liquidate(market, who, bought);
            _settle();
            assertEq(vault.inventory(), left + bought);
            assertEq(vault.pauseFlags(), 0);

            _movePool(CRASH_PX);
            while (vault.inventory() >= UNIT) {
                _wait(risk.cooldown());
                _unwind();
                _settle();
            }
            left = vault.inventory();
            assertEq(vault.instantLiquidity(), _idle());
        }
        if (left != 0) {
            _wait(risk.cooldown());
            _unwind();
        }
        assertEq(vault.inventory(), 0);
        assertEq(vault.pauseFlags(), 0);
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

    /// @dev The vault Idle at `px` with `stock` left (up to one chunk), the pool at that price too, and free to sell again.
    function _leaveStock(uint256 px, uint256 stock) internal {
        _sellTheChunk(px, stock);
        _settle();
        assertEq(vault.confirmedShort(), -_coreUnits(stock), "setup: hedged");
        _wait(risk.cooldown());
    }

    /// @dev The stranger has the vault buy one full chunk and `rest` at `px`, then sell the chunk.
    function _sellTheChunk(uint256 px, uint256 rest) internal {
        _setPrice(px);
        vm.prank(stranger);
        vault.liquidate(market, borrower, _chunk() + rest);
        _settle();
        _movePool(px);
        _unwind();
        assertEq(vault.inventory(), rest, "setup: one full chunk sold");
    }

    /// @dev The pool price, USDC per NVDAx, at which a sale without price impact pays the least the vault takes.
    function _lowestPoolPx(uint256 px, uint256 slip) internal view returns (uint256) {
        return Math.ceilDiv(px * (BPS - slip) * 1e6, BPS * (1e6 - uint256(hook.settings().feeOpen)));
    }

    function _setSlippage(uint256 bps) internal {
        RiskParams.Params memory p = risk.params();
        p.maxSlippageBps = uint16(bps);
        _setRisk(p);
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
