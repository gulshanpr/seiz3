// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 17 under random orderings: HyperCore closes parts of the short, the account's margin goes up and
///         down, orders are filled, half filled or rejected, and the operator tops up or just unpauses.
/// @dev The test is its own handler. Each action checks what the vault did with it; the invariants read the verdicts.
contract UncoveredReshortInvariantsTest is RemoteBase {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant MAX_SEIZE = 10_000; // units per liquidation; also the vault's cap

    address internal whale = makeAddr("whale"); // a position large enough to stay liquidatable for a whole run

    // what no action may ever do
    bool internal sentAShortItCannotOpen;
    bool internal openedWithoutTheMargin;
    bool internal idleOpenAndBare;
    bool internal boughtOnTopOfBareStock;

    function setUp() public override {
        super.setUp();
        _openBorrower(whale, 3000e18, 7600);
        _takeAndHedge();
        RiskParams.Params memory p = risk.get();
        p.maxLiquidation = Units.value(MAX_SEIZE * UNIT, CRASH_PX);
        _setRisk(p);

        bytes4[] memory actions = new bytes4[](6);
        actions[0] = this.doLiquidate.selector;
        actions[1] = this.doRelay.selector;
        actions[2] = this.doSync.selector;
        actions[3] = this.doCoreCloses.selector;
        actions[4] = this.doMargin.selector;
        actions[5] = this.doUnpause.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── actions ──────────────────────────────────────────────────────────

    function doLiquidate(uint256 units) external {
        (int64 delta,) = _pending();
        bool bare = _bare(vault.confirmedShort() + delta);
        vm.prank(keeper);
        try vault.liquidate(market, whale, bound(units, _minUnits(CRASH_PX), MAX_SEIZE) * UNIT) {
            if (bare) boughtOnTopOfBareStock = true;
        } catch {}
    }

    /// @dev Place and acknowledge every waiting order; `outcomes` picks what HyperCore does with each.
    function doRelay(uint256 outcomes) external {
        uint64 n = gateway.actionCount();
        for (uint64 i = gateway.executedNonce() + 1; i <= n; ++i) {
            core.setFillBps(uint16(outcomes % 3 * 5000)); // rejected, half filled or filled
            outcomes /= 3;
            _place(i);
            core.processBlock();
        }
        _nextBlock(risk.get().orderDelaySec);
        _post(n);
    }

    function doSync() external {
        uint64 orders = gateway.actionCount();
        try vault.syncHedge() {}
        catch {
            return;
        }
        uint256 stock = _notional(_coreUnits(vault.inventory()));
        uint256 value = core.accountValue(hedge);
        RiskParams.Params memory p = risk.get();
        (int64 delta,) = _pending();
        bool bare = _bare(vault.confirmedShort());
        bool open = vault.pauseFlags() == 0;

        if (gateway.actionCount() > orders && !gateway.orders(orders + 1).isBuy) {
            sentAShortItCannotOpen = sentAShortItCannotOpen || value < stock / p.leverage;
        }
        if (open && bare) {
            openedWithoutTheMargin =
                openedWithoutTheMargin || value < stock * (BPS + p.marginBufferBps) / (uint256(p.leverage) * BPS);
        }
        if (open && bare && delta == 0) idleOpenAndBare = true;
    }

    /// @dev The account has just been read, so the vault's next sync sees exactly this.
    function doCoreCloses(uint256 units) external {
        uint64 short = _abs(core.szi(hedge));
        _hold(short - uint64(bound(units, 0, short)), core.accountValue(hedge));
    }

    /// @dev From nothing to twice what the stock needs.
    function doMargin(uint256 value) external {
        uint256 stock = _notional(_coreUnits(vault.inventory()));
        _hold(_abs(core.szi(hedge)), bound(value, 0, stock));
    }

    function doUnpause() external {
        vm.prank(owner);
        vault.unpause();
    }

    // ─── what always holds ────────────────────────────────────────────────

    function invariant_neverSendsAShortTheAccountCannotOpen() public view {
        assertFalse(sentAShortItCannotOpen);
    }

    /// @dev The reported attack: deposits and liquidations open again without the margin for the stock's short.
    function invariant_neverOpensWithoutMarginForTheStock() public view {
        assertFalse(openedWithoutTheMargin);
    }

    /// @dev After a sync the short is there, on its way, or the vault is paused.
    function invariant_aSyncNeverLeavesBareStockUnnoticed() public view {
        assertFalse(idleOpenAndBare);
    }

    function invariant_neverBuysOnTopOfBareStock() public view {
        assertFalse(boughtOnTopOfBareStock);
    }

    /// @dev However a run ends, enough margin and a HyperCore that fills bring everything back without the owner.
    function afterInvariant() public {
        core.setFillBps(uint16(BPS));
        _hold(_abs(core.szi(hedge)), 10 * uint256(CORE_MARGIN) + _notional(_coreUnits(vault.inventory())));
        for (uint256 i; i < 3; ++i) {
            _relay();
            _sync();
        }
        (int64 delta,) = _pending();
        assertEq(delta, 0);
        assertEq(vault.pauseFlags(), 0);
        assertFalse(_bare(core.szi(hedge)), "the stock has its short");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Whether a short of `szi` leaves more stock uncovered than the vault tolerates.
    function _bare(int64 szi) internal view returns (bool) {
        return _coreUnits(vault.inventory()) + szi > int64(risk.get().maxUnhedged);
    }

    /// @dev The account is short `units`, opened at the current price, and worth `value`.
    function _hold(uint64 units, uint256 value) internal {
        core.forcePosition(hedge, -int64(units), units * core.markPx());
        core.forceDexBalance(hedge, uint64(value));
        _post(gateway.executedNonce());
    }

    function _notional(int64 units) internal pure returns (uint256) {
        return Units.value(_abs(units) * UNIT, CRASH_PX);
    }
}
