// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 15 (.solidity-auditor/runs/20261223-030250/full-report.md): activation used to add the
///         operator's margin to the share price, so a deposit just before it and a redemption just after took a part.
///         Finding 4's fix books what the gateway shows at activation as the operator's. But the gateway shows the
///         hedge account as it was up to `maxStateAge` ago: margin sent after that snapshot wasn't in it, and came in
///         with the next one as if the hedge had earned it. In the first test here, before this fix, the attacker left
///         with half of it, paid with the other LP's USDC. Now the operator says what the account holds, and activation
///         waits until the gateway shows it.
/// @dev Each test starts just before activation, with one LP in the vault.
contract ActivationSharePriceTest is RemoteBase {
    address internal attacker = makeAddr("attacker");

    function setUp() public override {
        super.setUp();
        // RemoteBase's vault is active already: put one that isn't in its place, on a gateway of its own
        gateway = new HyperCoreGateway(owner, creForwarder, relayer, PERP_INDEX, DEX);
        vault = _newVault();
        vm.startPrank(owner);
        gateway.setAccount(address(vault));
        gateway.setHedgeAccount(hedge);
        vault.setMarketAllowed(market, true);
        vm.stopPrank();
        _deposit(lp, LP_DEPOSIT);
    }

    // ─── margin the gateway doesn't show yet ──────────────────────────────

    /// HyperCore has known the hedge account for long, so `coreUserExists` is true. The operator funds it and activates
    /// before the relayer's next heartbeat.
    function test_activateCore_waitsForTheMarginToShow() public {
        core.forceDexBalance(hedge, 0);
        _post(0);
        core.forceDexBalance(hedge, CORE_MARGIN);
        vm.startPrank(owner);
        vm.expectRevert(ISeiz3Vault.LowMargin.selector);
        vault.activateCore(CORE_MARGIN);
        vm.stopPrank();
        assertFalse(vault.coreFunded());

        _deposit(attacker, LP_DEPOSIT);
        _post(0);
        vm.prank(owner);
        vault.activateCore(CORE_MARGIN); // the same call, one heartbeat later
        assertEq(vault.coreMargin(), CORE_MARGIN, "all of it is the operator's");
        assertEq(vault.hedgeGain(), 0, "a hedge that never traded has earned nothing");

        assertLe(_leave(attacker), LP_DEPOSIT);
        assertApproxEqAbs(vault.maxWithdraw(lp), LP_DEPOSIT, 1);
    }

    // ─── the attack in the report ─────────────────────────────────────────

    /// Closed by finding 4's fix: with the margin in the snapshot, activation books all of it as the operator's.
    function testFuzz_depositBeforeActivation_getsNoneOfTheMargin(uint256 deposit, uint64 margin) public {
        deposit = bound(deposit, 1e6, 1000 * LP_DEPOSIT);
        margin = uint64(bound(margin, 1, 1000 * CORE_MARGIN));
        core.forceDexBalance(hedge, margin);
        _post(0);

        _deposit(attacker, deposit);
        vm.prank(owner);
        vault.activateCore(margin);
        assertLe(_leave(attacker), deposit, "the attacker takes some of the margin");
        assertApproxEqAbs(vault.maxWithdraw(lp), LP_DEPOSIT, 1, "the LP can't leave with its whole deposit");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Redeem all that the vault can pay right now.
    function _leave(address who) internal returns (uint256 out) {
        uint256 shares = vault.maxRedeem(who);
        vm.prank(who);
        out = vault.redeem(shares, who, who);
    }
}
