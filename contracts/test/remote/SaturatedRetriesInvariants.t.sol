// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 25 under random orderings: HyperCore fills orders, half fills them or rejects them, sometimes
///         hundreds in a row, and moves the short on its own, while liquidations come in and the operator unpauses.
/// @dev The test is its own handler. Each action checks what the vault did with it; the invariant reads the verdicts.
contract SaturatedRetriesInvariantsTest is RemoteBase {
    uint256 internal constant MAX_TRIES = type(uint8).max;
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant MAX_SEIZE = 5000; // units per liquidation; the vault's cap leaves room for two

    address internal whale = makeAddr("whale"); // a position large enough to stay liquidatable for a whole run

    mapping(uint128 cloid => bool) internal known; // to HyperCore
    bool internal beingRetried; // HyperCore has seen the vault's order, and it didn't do

    // what no action may ever do
    bool internal sentAnIdTwice;
    bool internal boughtOnTopOfARetry;

    function setUp() public override {
        super.setUp();
        _openBorrower(whale, 3000e18, 7600);
        RiskParams.Params memory p = risk.get();
        p.maxLiquidation = Units.value(2 * MAX_SEIZE * UNIT, CRASH_PX);
        _setRisk(p);
        core.forceDexBalance(hedge, 100 * CORE_MARGIN); // margin is finding 17's business
        _setPrice(CRASH_PX);

        bytes4[] memory actions = new bytes4[](5);
        actions[0] = this.doLiquidate.selector;
        actions[1] = this.doRelayAndSync.selector;
        actions[2] = this.doRejections.selector;
        actions[3] = this.doDrift.selector;
        actions[4] = this.doUnpause.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── actions ──────────────────────────────────────────────────────────

    function doLiquidate(uint256 units) external {
        _tryToLiquidate(bound(units, _minUnits(CRASH_PX), MAX_SEIZE));
    }

    /// @dev `outcome` picks what HyperCore does with the orders: reject, half fill or fill.
    function doRelayAndSync(uint256 outcome) external {
        core.setFillBps(uint16(outcome % 3 * 5000));
        _relayAndSync();
    }

    /// @dev After each one the operator unpauses, and somebody offers the smallest position that could join the short.
    function doRejections(uint256 n) external {
        core.setFillBps(0);
        for (n = bound(n, 1, MAX_TRIES + 1); n > 0; --n) {
            _relayAndSync();
            (int64 delta,) = _pending();
            if (delta >= 0) continue;
            vm.prank(owner);
            vault.unpause();
            _tryToLiquidate(_abs(delta));
        }
    }

    /// @dev HyperCore moves the short to anything between none and twice the stock's.
    function doDrift(uint256 units) external {
        units = bound(units, 0, 2 * vault.inventory() / UNIT);
        core.forcePosition(hedge, -int64(uint64(units)), uint64(units * core.markPx()));
        _post(gateway.executedNonce());
    }

    function doUnpause() external {
        vm.prank(owner);
        vault.unpause();
    }

    // ─── what always holds ────────────────────────────────────────────────

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 32
    function invariant_everyOrderHasItsOwnIdAndARetryHoldsLiquidationsUp() public view {
        assertFalse(sentAnIdTwice, "an id twice");
        assertFalse(boughtOnTopOfARetry, "bought on top of a retry");
    }

    /// @dev However a run ends, a HyperCore that fills orders brings the hedge back without the owner.
    function afterInvariant() public {
        core.setFillBps(10_000);
        _relayAndSync(); // settles what is in flight, or finds the drift and asks for the rest
        _relayAndSync();
        (int64 delta,) = _pending();
        assertEq(delta, 0);
        assertEq(vault.pauseFlags(), 0);
        assertLe(_abs(core.szi(hedge) + _coreUnits(vault.inventory())), risk.get().maxUnhedged);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _tryToLiquidate(uint256 units) internal {
        (int64 delta,) = _pending();
        vm.prank(keeper);
        try vault.liquidate(market, whale, units * UNIT) {
            if (delta < 0 && beingRetried) boughtOnTopOfARetry = true;
            beingRetried = false;
        } catch {}
    }

    /// @dev The relayer places an id HyperCore hasn't seen and skips the others. Then a sync, which always succeeds.
    function _relayAndSync() internal {
        uint64 n = gateway.actionCount();
        for (uint64 i = gateway.executedNonce() + 1; i <= n; ++i) {
            uint128 cloid = gateway.orders(i).cloid;
            if (known[cloid]) {
                sentAnIdTwice = true;
                continue;
            }
            known[cloid] = true;
            _place(i);
        }
        core.processBlock();
        _nextBlock(risk.get().orderDelaySec);
        _post(n);

        (int64 before,) = _pending();
        vault.syncHedge();
        (int64 delta,) = _pending();
        beingRetried = before != 0 && delta != 0;
    }
}
