// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 16 (.solidity-auditor/runs/20261223-030250/full-report.md): `onMorphoLiquidate` keeps only
///         `withdrawReserve` back, so anyone who calls `liquidate` spends the idle USDC that queued LPs are owed.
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

    // ─── proof of concept: these pass on the vulnerable contract ──────────

    /// @dev Part of the vault is stock, so an LP who wants everything has to queue. All the free USDC is owed to it, and
    ///      a stranger has the vault spend it on more stock first.
    function test_poc_liquidationSpendsWhatAQueuedLpWaitsFor() public {
        uint256 shares = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(shares);
        assertEq(vault.queued(lp), shares, "more than the vault can pay now");
        assertEq(vault.instantLiquidity(), 0, "and all it can pay is owed to the LP");
        uint256 free = _idle() - risk.get().withdrawReserve;

        uint256 before = _idle();
        vm.prank(anyone);
        vault.liquidate(market, risky, SEIZE);
        uint256 spent = before - _idle();
        assertGt(spent, 0);

        before = usdc.balanceOf(lp);
        vm.prank(lp);
        vault.claimQueued();
        assertApproxEqAbs(usdc.balanceOf(lp) - before, free - spent, ROUNDING, "the LP is short by what the vault paid");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _idle() internal view returns (uint256) {
        return usdc.balanceOf(address(vault));
    }
}
