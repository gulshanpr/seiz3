// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 16 (.solidity-auditor/runs/20261223-030250/full-report.md): `onMorphoLiquidate` used to keep
///         only `withdrawReserve` back, so anyone who called `liquidate` spent the idle USDC that queued LPs were owed.
/// @dev Each test starts with a hedged vault that holds stock, and with a second borrower to liquidate.
contract LiquidationQueueReserveTest is RemoteBase {
    uint256 internal constant ROUNDING = 5; // in millionths of a USDC

    address internal risky = makeAddr("risky"); // stays liquidatable through several liquidations
    address internal anyone = makeAddr("anyone");

    function setUp() public override {
        super.setUp();
        _openBorrower(risky, 10 * COLLATERAL, 7600);
        _takeAndHedge();
    }

    /// @dev Part of the vault is stock, so an LP who wants everything has to queue. All the free USDC is owed to it, and
    ///      a stranger tries to have the vault spend it on more stock first.
    function test_liquidation_cantSpendWhatAQueuedLpWaitsFor() public {
        uint256 shares = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(shares);
        assertEq(vault.queued(lp), shares, "more than the vault can pay now");
        assertEq(vault.instantLiquidity(), 0, "and all it can pay is owed to the LP");
        uint256 free = _idle() - risk.get().withdrawReserve;

        vm.prank(anyone);
        vm.expectRevert(ISeiz3Vault.ExceedsIdle.selector);
        vault.liquidate(market, risky, SEIZE);

        uint256 before = usdc.balanceOf(lp);
        vm.prank(lp);
        vault.claimQueued();
        assertApproxEqAbs(usdc.balanceOf(lp) - before, free, ROUNDING, "it is all still there for the LP");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _idle() internal view returns (uint256) {
        return usdc.balanceOf(address(vault));
    }
}
