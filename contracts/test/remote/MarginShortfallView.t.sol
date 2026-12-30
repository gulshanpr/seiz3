// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {Vm} from "forge-std/Vm.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 22: `syncHedge` pauses the vault by the margin its short needs, but `marginShortfall` went by the
///         stock. With a short over the stock (HyperCore didn't fill all of a buy-back) the vault could be paused for
///         lack of margin and report that none was missing. The bots' alert stayed silent. The keeper takes 0 to mean
///         that a sync opens the vault, so it synced on every tick and never got to the sale that frees the margin.
///         Now both go by the same short.
/// @dev No test knows the numbers of one setup: the risk rules, the stock, the short and the margin are fuzzed. What the
///      view should say is read from what the next sync does (`MarginChecked`), not worked out a second time here. The
///      two tests at the top failed before the fix.
contract MarginShortfallViewTest is RemoteBase {
    using stdStorage for StdStorage;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant RANGE_BPS = 1000; // how far the pool's liquidity reaches on each side of the price

    /// @dev The risk parameters that decide which short needs how much margin.
    struct Rules {
        uint16 leverage;
        uint16 marginBufferBps;
        uint64 maxUnhedged;
    }

    /// @dev Next to nothing: `_startOverShort` adds the liquidity it needs, where it needs it.
    function _poolDepth() internal pure override returns (uint256) {
        return 1e6;
    }

    // ─── the issue ────────────────────────────────────────────────────────

    function testFuzz_marginShortfall_showsWhyTheVaultIsPaused(uint256 limit, uint256 dust, uint256 value) public {
        _startOverShort(limit, dust);
        _pauseWithMarginForTheStockOnly(value);
        assertGt(vault.marginShortfall(), 0, "the operator and the keeper can see why");
    }

    function testFuzz_keeper_getsOutOfTheMarginPause(uint256 limit, uint256 dust, uint256 value) public {
        _startOverShort(limit, dust);
        _pauseWithMarginForTheStockOnly(value);
        // the margin covers the stock, so all it takes is to buy back what the short is over: one step and its sync
        _keeperTick();
        _keeperTick();
        assertEq(vault.pauseFlags(), 0, "open again");
    }

    /// @dev From any shortage, down to an empty account: the keeper sells until the margin covers what is left.
    function testFuzz_keeper_getsOutOfAnyMarginPause(uint256 limit, uint256 dust, uint256 value) public {
        _startOverShort(limit, dust);
        _setAccountValue(bound(value, 0, _required(_shortUnits()) - 1));
        _sync();
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN());

        // a step to buy back what the short is over, one for each chunk of stock and one for its dust, each with a sync
        uint256 ticks = 2 * (3 + _stockUnits() / risk.get().maxUnhedged);
        for (; vault.pauseFlags() != 0; --ticks) {
            assertGt(ticks, 0, "the keeper gets there");
            _keeperTick();
        }
        assertGe(core.accountValue(hedge), _required(_shortUnits()), "the margin covers the short");
    }

    // ─── the view says what the next sync does ────────────────────────────

    /// @dev Any stock (or none), any short on HyperCore, any margin and any rules.
    function testFuzz_marginShortfall_isWhatTheNextSyncFindsMissing(
        Rules memory rules,
        uint256 stock,
        uint256 short,
        uint256 value
    ) public {
        _anyState(rules, stock, short, value);
        uint256 shortfall = vault.marginShortfall();
        assertEq(shortfall, _missingAtTheNextSync());
        assertEq(shortfall > 0, _marginPaused());
    }

    /// @dev What the bots' alert tells the operator to send: with one USDC unit less the vault stays paused.
    function testFuzz_marginShortfall_isExactlyTheTopUpThatEndsThePause(
        Rules memory rules,
        uint256 stock,
        uint256 short,
        uint256 value
    ) public {
        _anyState(rules, stock, short, value);
        _sync();
        vm.assume(_marginPaused());
        if (_pendingDelta() != 0) {
            core.setFillBps(0); // what the sync sent changes nothing, so the top-up is all that does
            _relay();
        }

        uint256 topUp = vault.marginShortfall();
        core.forceDexBalance(hedge, uint64(core.accountValue(hedge) + topUp - 1));
        _post(gateway.executedNonce());
        assertEq(vault.marginShortfall(), 1);
        _sync();
        assertTrue(_marginPaused(), "one unit short");

        if (_pendingDelta() != 0) _relay();
        core.forceDexBalance(hedge, uint64(core.accountValue(hedge) + 1));
        _post(gateway.executedNonce());
        assertEq(vault.marginShortfall(), 0);
        _sync();
        assertFalse(_marginPaused());
    }

    // ─── the states where the short and the stock differ ──────────────────

    /// @dev HyperCore closed the short, and the account can't open it again. No short needs no margin, so the short alone
    ///      would show nothing missing while the vault waits for a top-up.
    function testFuzz_marginShortfall_countsStockWithoutAShort(Rules memory rules, uint256 value) public {
        _takeAndHedge();
        _setRules(rules);
        _coreHolds(0, bound(value, 0, _required(_stockUnits()) - 1));
        _sync();
        assertTrue(_marginPaused());
        assertEq(vault.marginShortfall(), _required(_stockUnits()) - core.accountValue(hedge));
    }

    /// @dev Before HyperCore has filled a liquidation's order, its short isn't there yet. It counts all the same.
    function testFuzz_marginShortfall_countsAShortOnItsWay(Rules memory rules, uint256 value) public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        _setRules(rules);
        _coreHolds(0, bound(value, 0, 2 * _required(_stockUnits())));
        assertEq(_pendingDelta(), -_coreUnits(SEIZE));
        uint256 shortfall = vault.marginShortfall();

        _coreHolds(_stockUnits(), core.accountValue(hedge)); // filled
        _nextBlock(risk.get().orderDelaySec);
        _post(gateway.actionCount());
        assertEq(vault.marginShortfall(), shortfall);
        assertEq(_missingAtTheNextSync(), shortfall);
    }

    /// @dev A short up to `maxUnhedged` under the stock is hedged: a sync asks for no more, so there is nothing to top up.
    ///      Going by the larger of the two would report a shortfall here, and the keeper wouldn't send that sync.
    function testFuzz_marginShortfall_isZeroWhenASyncOpensTheVault(Rules memory rules, uint256 missing) public {
        _takeAndHedge();
        _setRules(rules);
        missing = bound(missing, 1, risk.get().maxUnhedged);
        _coreHolds(_stockUnits(), 0);
        _sync();
        assertTrue(_marginPaused());

        _coreHolds(_stockUnits() - missing, _required(_stockUnits() - missing));
        assertEq(vault.marginShortfall(), 0);
        _keeperTick();
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev Without stock it used to be 0 whatever was open on HyperCore. Now it reads the gateway there too, so like
    ///      every other HyperCore read it reverts on an old snapshot instead of giving a number that may be wrong.
    function test_marginShortfall_revertsOnAStaleSnapshot() public {
        assertEq(vault.inventory(), 0);
        assertEq(vault.marginShortfall(), 0);
        uint64 observedAt = gateway.lastSnapshot().observedAt;
        vm.warp(observedAt + gateway.maxStateAge() + 1);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, observedAt));
        vault.marginShortfall();
    }

    // ─── setup ────────────────────────────────────────────────────────────

    /// @dev One time in four the vault has no stock. HyperCore's short can be anything up to twice the largest stock.
    function _anyState(Rules memory rules, uint256 stock, uint256 short, uint256 value) internal {
        _setPrice(CRASH_PX);
        if (stock % 4 != 0) {
            _liquidate(bound(stock, _smallest(CRASH_PX), SEIZE));
            _relay();
            _sync();
        }
        _setRules(rules);
        short = bound(short, 0, 2 * SEIZE / UNIT);
        uint256 larger = short > _stockUnits() ? short : _stockUnits();
        _coreHolds(short, bound(value, 0, 2 * _required(larger)));
    }

    function _setRules(Rules memory rules) internal {
        RiskParams.Params memory p = risk.get();
        p.leverage = uint16(bound(rules.leverage, 1, 50));
        p.marginBufferBps = uint16(bound(rules.marginBufferBps, 0, BPS));
        p.maxUnhedged = uint64(bound(rules.maxUnhedged, 1, SEIZE / UNIT / 2));
        _setRisk(p);
        // the account's own leverage on HyperCore, up to which it takes a short
        stdstore.enable_packed_slots().target(address(core)).sig("leverage()").checked_write(p.leverage);
    }

    /// @dev The account is short `units`, opened at the current price, and worth `value`.
    function _coreHolds(uint256 units, uint256 value) internal {
        core.forcePosition(hedge, -int64(uint64(units)), uint64(units * core.markPx()));
        core.forceDexBalance(hedge, uint64(value));
        assertEq(core.accountValue(hedge), value);
        _post(gateway.executedNonce());
    }

    /// @dev The vault has sold one chunk and HyperCore has rejected the buy-back. The short is `maxUnhedged` over the
    ///      stock, which `syncHedge` calls hedged, so nothing is in flight.
    function _startOverShort(uint256 limit, uint256 dust) internal {
        RiskParams.Params memory p = risk.get();
        // a limit that sells the stock in few enough steps to run them all
        p.maxUnhedged = uint64(bound(limit, SEIZE / UNIT / 10, SEIZE / UNIT / 3));
        _setRisk(p);

        _setPrice(CRASH_PX);
        _liquidate(SEIZE - bound(dust, 0, UNIT - 1));
        _relay();
        _sync();

        // selling V into D of USDC spread over RANGE_BPS below the price moves the price by about V * RANGE_BPS / D
        _alignPool(CRASH_PX);
        _addLiquidity(_notional(p.maxUnhedged) * RANGE_BPS * 2 / p.maxImpactBps, RANGE_BPS, "chunk");

        _unwind();
        core.setDropNext(1);
        _relay();
        _sync();
        assertEq(_shortUnits(), _stockUnits() + p.maxUnhedged);
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev The account has enough for a short as big as the stock, but not for the one it has.
    function _pauseWithMarginForTheStockOnly(uint256 value) internal {
        _setAccountValue(bound(value, _required(_stockUnits()), _required(_shortUnits()) - 1));
        _sync();
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN());
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev What the keeper does with stock in a vault that is paused (`evaluate` in packages/keeper/src/riskCalc.ts).
    function _keeperTick() internal {
        (int64 delta,) = _pending();
        if (delta != 0) {
            _relay();
            _sync();
        } else if (vault.marginShortfall() == 0) {
            _sync();
        } else {
            _unwind();
        }
    }

    /// @dev One `unwindStep`, as soon as the cooldown allows it.
    function _unwind() internal {
        _alignPool(CRASH_PX);
        _wait(risk.cooldown());
        vm.prank(keeper);
        vault.unwindStep();
    }

    /// @dev The account, with what its short has earned or lost, is worth `value`.
    function _setAccountValue(uint256 value) internal {
        core.forceDexBalance(hedge, uint64(uint256(int256(value) - core.uPnl(hedge))));
        _post(gateway.executedNonce());
        assertEq(core.accountValue(hedge), value);
    }

    /// @dev Syncs, and returns how much under its limit the vault found the account, by its own event.
    function _missingAtTheNextSync() internal returns (uint256) {
        vm.recordLogs();
        _sync();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vault) || logs[i].topics[0] != ISeiz3Vault.MarginChecked.selector) continue;
            (uint256 found, uint256 required, bool ok) = abi.decode(logs[i].data, (uint256, uint256, bool));
            return ok ? 0 : required - found;
        }
        revert("the sync didn't check the margin");
    }

    function _marginPaused() internal view returns (bool) {
        return vault.pauseFlags() & vault.PAUSE_MARGIN() != 0;
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }

    function _stockUnits() internal view returns (uint256) {
        return vault.inventory() / UNIT;
    }

    function _shortUnits() internal view returns (uint256) {
        return _abs(core.szi(hedge));
    }

    /// @dev USDC value of `units` at the Core oracle price.
    function _notional(uint256 units) internal view returns (uint256) {
        return Units.value(units * UNIT, uint256(core.oraclePx()) * 10 ** SZ_DEC);
    }

    /// @dev The margin under which a short of `units` pauses the vault.
    function _required(uint256 units) internal view returns (uint256) {
        RiskParams.Params memory p = risk.get();
        return _notional(units) * (BPS + p.marginBufferBps) / (uint256(p.leverage) * BPS);
    }
}
