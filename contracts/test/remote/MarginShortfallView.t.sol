// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 22: `syncHedge` pauses the vault by the margin its short needs, but `marginShortfall` went by the
///         stock. With a short over the stock (HyperCore didn't fill all of a buy-back) the vault could be paused for
///         lack of margin and report that none was missing. The bots' alert stayed silent. The keeper takes 0 to mean
///         that a sync opens the vault, so it synced on every tick and never got to the sale that frees the margin.
/// @dev No test knows the numbers of one setup: `maxUnhedged`, the dust in the stock and the margin are fuzzed, and what
///      to expect is worked out from them.
contract MarginShortfallViewTest is RemoteBase {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant RANGE_BPS = 1000; // how far the pool's liquidity reaches on each side of the price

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

    // ─── setup ────────────────────────────────────────────────────────────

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
