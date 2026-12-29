// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Units} from "../../src/libs/Units.sol";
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

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The most NVDAx, in whole Core size units, that HyperCore takes no order for at `px`.
    function _tooSmall(uint256 px) internal pure returns (uint256) {
        return (CORE_MINIMUM * 10 ** SZ_DEC - 1) / px * UNIT;
    }

    /// @dev The stranger has the vault buy one full unwind chunk and `rest`, then sell both, `rest` last.
    function _leaveShort(uint256 rest) internal {
        uint256 chunk = Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
        vm.prank(stranger);
        vault.liquidate(market, borrower, chunk + rest);
        _settle();
        _unwind();
        assertEq(vault.inventory(), rest, "setup: one full chunk sold");
        _wait(risk.cooldown());
        _unwind();
        assertEq(vault.inventory(), 0, "setup: all sold");
    }

    function _unwind() internal {
        _alignPool(core.oraclePx() * 10 ** SZ_DEC);
        _addLiquidity(_poolDepth(), 1000, bytes32(vm.getBlockTimestamp())); // the first range may end above this price
        vm.prank(stranger);
        vault.unwindStep();
        _settle();
    }

    /// @dev The relayer places the order in flight, then the stranger syncs.
    function _settle() internal {
        _relay();
        vm.prank(stranger);
        vault.syncHedge();
    }
}
