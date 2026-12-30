// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 21 (.solidity-auditor/runs/20261223-030250/full-report.md): somebody who sees a margin top-up on
///         HyperCore deposits before the relayer posts it, and leaves with a part of it. Finding 4's fix has the operator
///         announce a move (`startMarginMove`), which closes deposits until `unpause`. But `unpause` books whatever the
///         gateway shows, and that can be from before the transfer.
contract MarginTopUpCaptureTest is RemoteBase {
    uint64 internal constant MOVED = CORE_MARGIN / 2;

    address internal attacker = makeAddr("attacker");

    /// The operator does everything right but for a few seconds: `unpause` before the relayer's next heartbeat.
    function test_topUp_unpausedBeforeItShows_isSharedWithADepositor() public {
        vm.prank(owner);
        vault.startMarginMove();
        core.forceDexBalance(hedge, CORE_MARGIN + MOVED);
        vm.prank(owner);
        vault.unpause();

        _deposit(attacker, LP_DEPOSIT); // as much as the only other LP
        _post(0);
        assertApproxEqAbs(_leave(attacker), LP_DEPOSIT + MOVED / 2, 2, "half of the top-up");
        assertApproxEqAbs(vault.maxWithdraw(lp), LP_DEPOSIT - MOVED / 2, 2, "paid with the other LP's USDC");
    }

    /// The other way round: the vault goes on counting margin that has left, and the LPs pay for it.
    function test_marginTakenOut_unpausedBeforeItShows_isPaidByTheLps() public {
        vm.prank(owner);
        vault.startMarginMove();
        core.forceDexBalance(hedge, CORE_MARGIN - MOVED);
        vm.prank(owner);
        vault.unpause();

        _post(0);
        assertEq(_worth(lp), LP_DEPOSIT - MOVED);
    }

    /// Between the two calls the share price follows the stock but not its short: the LPs keep what the stock gains, and
    /// what the short loses is booked as margin the operator took out.
    function test_priceMoveDuringAMarginMove_isTheOperators() public {
        _takeAndHedge();
        _wait(vault.GAIN_VESTING());
        uint256 worth = _worth(lp);
        vm.prank(owner);
        vault.startMarginMove();
        _setPrice(START_PX); // back up to where it was before the crash
        vm.prank(owner);
        vault.unpause(); // the operator has moved nothing

        uint256 change = Units.value(SEIZE, START_PX - CRASH_PX);
        assertApproxEqAbs(_worth(lp), worth + change, 1);
        assertEq(vault.coreMargin(), CORE_MARGIN - change);
    }

    /// @dev Redeem all that the vault can pay right now.
    function _leave(address who) internal returns (uint256 out) {
        uint256 shares = vault.maxRedeem(who);
        vm.prank(who);
        out = vault.redeem(shares, who, who);
    }
}
