// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit lead "A last short below $10 can keep the vault paused"
///         (.solidity-auditor/runs/20261223-030250/full-report.md). HyperCore rejects orders under $10. With no stock
///         left, `syncHedge` accepted nothing but a fully closed short, so when the last buy-back was worth less than
///         that, it retried until the vault paused, and `unpause` didn't help: the next sync paused it again. Whoever
///         calls `liquidate` picks the size, and with it how much stock the last unwind has left to sell.
///         Now a short that is too small to close counts as closed.
/// @dev Sizes come from the setup and RiskParams, so the tests hold for any price, minimum and limit.
contract SmallLastShortTest is RemoteBase {
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant CORE_MINIMUM = 10e6; // USDC, 6 dec: HyperCore rejects an order worth less

    address internal stranger = makeAddr("stranger");
    address internal borrower2 = makeAddr("borrower2");

    function setUp() public override {
        super.setUp();
        core.setMinOrderValue(CORE_MINIMUM);
        _openBorrower(borrower2, COLLATERAL, 7600);
        _setPrice(CRASH_PX);

        // the tests move the pool themselves: on the way up that is a purchase, and the hook would fill it
        Seiz3HookRemote.Settings memory s = hook.settings();
        s.fillsEnabled = false;
        vm.prank(owner);
        hook.setSettings(s);
    }

    /// @dev The stranger does all of it and pays only gas: the vault buys the stock, and sells it a chunk at a time.
    ///      HyperCore still gets one order for the last short, in case it takes it.
    function test_strangerCantPauseTheVaultWithALastShortTooSmallToClose() public {
        uint256 rest = _tooSmall(CRASH_PX);
        _leaveShort(rest);
        assertEq(core.szi(hedge), -_coreUnits(rest), "HyperCore rejected the last buy-back");
        assertEq(core.lastOrder().filled, 0);
        assertEq(core.lastOrder().sz, Units.sizeToWire(uint64(_coreUnits(rest)), SZ_DEC), "it was asked to");

        assertEq(vault.pauseFlags(), 0);
        (int64 delta,) = _pending();
        assertEq(delta, 0, "nothing is retried");
        assertEq(vault.confirmedShort(), -_coreUnits(rest), "the vault still shows it");
        assertGt(vault.maxDeposit(lp), 0, "deposits stay open");
        vault.liquidate(market, borrower2, SEIZE);
        assertEq(vault.inventory(), SEIZE, "and the next liquidation goes through");
    }

    // ─── what becomes of it ───────────────────────────────────────────────

    /// @dev The buy-backs of the next liquidation's stock cover it too. The same attack again, and the two rests make an
    ///      order that is big enough.
    function test_theNextLiquidationsBuyBacksCoverIt() public {
        uint256 rest = _tooSmall(CRASH_PX);
        _leaveShort(rest);

        vault.liquidate(market, borrower2, _chunk() + rest);
        _settle();
        assertEq(core.szi(hedge), -_coreUnits(_chunk() + 2 * rest));
        _sellAll();
        assertEq(core.szi(hedge), 0);
        assertEq(vault.confirmedShort(), 0);
    }

    /// @dev Once the price has made it worth an order, any sync closes it.
    function test_aSyncClosesItOnceThePriceMakesItBigEnough() public {
        uint256 rest = _tooSmall(CRASH_PX);
        _leaveShort(rest);
        uint64 orders = gateway.actionCount();
        uint256 tick = 10 ** SZ_DEC; // HyperCore's price grid
        uint256 enough = Math.ceilDiv(vault.MIN_LIQUIDATION() * 1e18, rest * tick) * tick;

        _setPrice(enough - tick);
        _sync();
        assertEq(gateway.actionCount(), orders, "still too small");

        _setPrice(enough);
        _sync();
        assertEq(gateway.actionCount(), orders + 1);
        _settle();
        assertEq(core.szi(hedge), 0);
        assertEq(vault.confirmedShort(), 0);
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev It can stay open for long, and it is worth a few dollars. The reserve is for exposure that matters.
    function test_itDoesntKeepTheReserveFromTheLps() public {
        uint256 reserve = risk.get().withdrawReserve;
        assertGt(reserve, 0, "setup");
        vault.liquidate(market, borrower, _chunk());
        _settle();
        assertEq(vault.instantLiquidity(), usdc.balanceOf(address(vault)) - reserve, "held back for the stock");

        _alignPoolAndUnwind();
        assertEq(vault.inventory(), 0, "setup: all sold");
        assertEq(vault.instantLiquidity(), usdc.balanceOf(address(vault)) - reserve, "and for the order in flight");
        core.setFillBps(uint16(10_000 - _tooSmall(CRASH_PX) * 10_000 / _chunk())); // all but a rest too small to close
        _settle();
        assertLt(vault.confirmedShort(), 0, "still open");
        assertEq(vault.instantLiquidity(), usdc.balanceOf(address(vault)), "but no longer for this");
    }

    // ─── where the line is ────────────────────────────────────────────────

    /// @dev One Core size unit decides, at any price: worth less than the smallest liquidation, a short with no stock
    ///      left is closed as far as the vault goes. From there on it is retried, and if it stays open, that pauses.
    function testFuzz_lineIsTheSmallestLiquidation(uint256 px) public {
        px = _anyPx(px);
        _setPrice(px);
        uint256 enough = _minUnits(px);
        uint256 clean = vm.snapshotState();

        _forceShort(enough - 1);
        uint64 orders = gateway.actionCount();
        _sync();
        assertEq(gateway.actionCount(), orders, "too small");
        assertEq(vault.pauseFlags(), 0);
        vm.revertToState(clean);

        _forceShort(enough);
        core.setFillBps(0);
        _sync();
        for (uint256 i; i < risk.get().maxTries; ++i) {
            assertEq(vault.pauseFlags(), 0);
            _settle();
        }
        assertEq(vault.pauseFlags(), vault.PAUSE_HEDGE(), "a real gap still pauses the vault");

        core.setFillBps(10_000);
        _settle();
        assertEq(core.szi(hedge), 0);
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev A short worth the minimum to the cent is big enough, as `liquidate` has it.
    function test_shortWorthExactlyTheMinimumIsClosed() public {
        uint256 tick = 10 ** SZ_DEC;
        uint256 total = vault.MIN_LIQUIDATION() * 10 ** SZ_DEC;
        uint256 units = _minUnits(_highestPx());
        while (total % (units * tick) != 0) ++units; // the fewest that are worth exactly that at a price on the grid
        _setPrice(total / units);

        _forceShort(units);
        _sync();
        (int64 delta,) = _pending();
        assertEq(uint64(delta), units);
    }

    /// @dev With stock left nothing changed: the limit is still `maxUnhedged`, however little that is worth.
    function testFuzz_withStockLeft_theLimitIsStillMaxUnhedged(uint256 limit, bool over) public {
        limit = bound(limit, 1, 2 * _minUnits(CRASH_PX));
        vault.liquidate(market, borrower, SEIZE);
        _settle();
        _setLimit(limit);
        uint256 units = uint64(_coreUnits(SEIZE));

        _forceShort(over ? units + limit : units - limit);
        uint64 orders = gateway.actionCount();
        _sync();
        assertEq(gateway.actionCount(), orders, "hedged");
        _forceShort(over ? units + limit + 1 : units - limit - 1);
        _sync();
        assertEq(gateway.actionCount(), orders + 1, "one unit more isn't");
    }

    // ─── any price, stock and limit ───────────────────────────────────────

    /// @dev Round after round of liquidations of any size, sold a chunk at a time while the price moves. The vault is
    ///      never paused, and each round ends with the short closed or worth too little to close.
    function testFuzz_rounds_neverPauseTheVaultOrAddUp(uint256 limit, uint256[4] memory stock, uint256[4] memory px)
        public
    {
        // room for two of the smallest orders at the lowest price: a smaller chunk couldn't be bought back at all
        _setLimit(bound(limit, 2 * _minUnits(_highestPx() / 2), risk.get().maxUnhedged));
        for (uint256 i; i < stock.length; ++i) {
            _setPrice(START_PX);
            address who = address(uint160(0xB0000 + i)); // a liquidation leaves the last one healthier
            _openBorrower(who, COLLATERAL, 7600);
            uint256 at = _anyPx(px[i]);
            _setPrice(at);
            uint256 units = bound(stock[i], _minUnits(at), 3 * uint256(risk.get().maxUnhedged));
            vault.liquidate(market, who, units * UNIT);
            _settle();
            _setPrice(_anyPx(px[(i + 1) % px.length]));
            _sellAll();

            assertEq(vault.pauseFlags(), 0);
            (int64 delta,) = _pending();
            assertEq(delta, 0);
            uint256 left = uint256(uint64(-core.szi(hedge))) * UNIT;
            assertLt(Units.value(left, core.oraclePx() * 10 ** SZ_DEC), CORE_MINIMUM, "closed, or too small to close");
        }
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The most NVDAx, in whole Core size units, that HyperCore takes no order for at `px`.
    function _tooSmall(uint256 px) internal pure returns (uint256) {
        return (CORE_MINIMUM * 10 ** SZ_DEC - 1) / px * UNIT;
    }

    /// @dev The most one unwind sells, NVDAx.
    function _chunk() internal view returns (uint256) {
        return Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
    }

    /// @dev The highest price at which the borrower can be liquidated: borrowed at 76% LTV, liquidatable over 77%.
    function _highestPx() internal pure returns (uint256) {
        return (START_PX * 76 / 77 / 10 ** SZ_DEC - 1) * 10 ** SZ_DEC;
    }

    /// @dev Any price on HyperCore's grid from there down to half of it.
    function _anyPx(uint256 seed) internal pure returns (uint256) {
        uint256 tick = 10 ** SZ_DEC;
        return bound(seed, _highestPx() / 2 / tick, _highestPx() / tick) * tick;
    }

    function _setLimit(uint256 units) internal {
        RiskParams.Params memory p = risk.params();
        p.maxUnhedged = uint64(units);
        _setRisk(p);
    }

    /// @dev HyperCore's short, in Core size units, and a snapshot that shows it.
    function _forceShort(uint256 units) internal {
        core.forcePosition(hedge, -int64(uint64(units)), uint64(units) * core.markPx());
        _post(gateway.executedNonce());
    }

    /// @dev The stranger has the vault buy one full unwind chunk and `rest`, then sell both, `rest` last.
    function _leaveShort(uint256 rest) internal {
        uint256 stock = _chunk() + rest;
        vm.prank(stranger);
        vault.liquidate(market, borrower, stock);
        _settle();
        _unwind();
        assertEq(vault.inventory(), rest, "setup: one full chunk sold");
        _unwind();
        assertEq(vault.inventory(), 0, "setup: all sold");
    }

    function _sellAll() internal {
        while (vault.inventory() != 0) {
            uint256 before = vault.inventory();
            _unwind();
            assertLt(vault.inventory(), before, "every step sells");
        }
    }

    function _unwind() internal {
        _alignPoolAndUnwind();
        _settle();
    }

    function _alignPoolAndUnwind() internal {
        _wait(risk.cooldown());
        _alignPool(core.oraclePx() * 10 ** SZ_DEC);
        _addLiquidity(_poolDepth(), 1000, bytes32(vm.getBlockTimestamp())); // the first range may end above this price
        vm.prank(stranger);
        vault.unwindStep();
    }

    /// @dev The relayer places the order in flight, then the stranger syncs.
    function _settle() internal {
        _relay();
        vm.prank(stranger);
        vault.syncHedge();
    }
}
