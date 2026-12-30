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

    /// Whatever the account held before, whatever is sent there, and whenever the attacker comes: the operator tries
    /// after every step, and the share price never moves.
    function testFuzz_activation_neverMovesTheSharePrice(uint64 before, uint64 sent, uint256 deposit, uint8 when)
        public
    {
        before = uint64(bound(before, 0, 1000 * CORE_MARGIN));
        sent = uint64(bound(sent, 1, 1000 * CORE_MARGIN));
        deposit = bound(deposit, 1e6, 1000 * LP_DEPOSIT);
        when = uint8(bound(when, 0, 3));
        uint256 worth = _worth(lp);

        core.forceDexBalance(hedge, before);
        _post(0);
        if (when == 0) _deposit(attacker, deposit);
        core.forceDexBalance(hedge, before + sent);
        assertFalse(_tryToActivate(before + sent), "on a snapshot from before the transfer");
        if (when == 1) _deposit(attacker, deposit);
        _post(0);
        if (when == 2) _deposit(attacker, deposit);
        assertTrue(_tryToActivate(before + sent), "once it shows");
        if (when == 3) _deposit(attacker, deposit);
        _post(0);

        assertApproxEqAbs(_worth(lp), worth, 1);
        assertEq(vault.hedgeGain(), 0);
        assertLe(_leave(attacker), deposit, "the attacker takes some of the margin");
        assertApproxEqAbs(vault.maxWithdraw(lp), LP_DEPOSIT, 1, "the LP can't leave with its whole deposit");
    }

    /// All the gateway shows is booked, also what the operator didn't mention. Less than it said, and nothing happens.
    function testFuzz_activateCore_booksAllThatShowsOrNothing(uint64 shown, uint64 margin) public {
        shown = uint64(bound(shown, 0, 1000 * CORE_MARGIN));
        margin = uint64(bound(margin, 0, 1000 * CORE_MARGIN));
        core.forceDexBalance(hedge, shown);
        _post(0);

        bool active = _tryToActivate(margin);
        assertEq(active, margin != 0 && shown >= margin);
        assertEq(vault.coreFunded(), active);
        assertEq(vault.coreMargin(), active ? shown : 0);
        assertEq(vault.totalAssets(), LP_DEPOSIT);
    }

    /// To the unit: what the gateway shows is enough, one more isn't.
    function test_activateCore_needsEveryUnitOfTheMargin() public {
        _post(0);
        assertFalse(_tryToActivate(CORE_MARGIN + 1));
        assertTrue(_tryToActivate(CORE_MARGIN));
    }

    /// 0 would let any snapshot through, however old the balance it shows.
    function test_activateCore_wantsToKnowTheMargin() public {
        _post(0);
        assertEq(gateway.lastSnapshot().accountValue, int64(CORE_MARGIN), "funded, and it shows");
        assertFalse(_tryToActivate(0));
    }

    /// USDC still in the account's spot balance is margin too: moving it to the perp DEX later changes nothing.
    function testFuzz_activateCore_countsTheSpotBalance(uint64 inSpot) public {
        inSpot = uint64(bound(inSpot, 0, CORE_MARGIN));
        _postSplit(inSpot);
        assertTrue(_tryToActivate(CORE_MARGIN));
        assertEq(vault.coreMargin(), CORE_MARGIN);

        _postSplit(0);
        assertEq(vault.totalAssets(), LP_DEPOSIT);
        assertEq(vault.hedgeGain(), 0);
    }

    // ─── margin the gateway still shows ───────────────────────────────────

    /// The other way round: the operator takes margin out and activates before the relayer's next heartbeat. The vault
    /// books what is no longer there, and the LPs pay for it.
    function test_activateCore_booksMarginThatIsGone() public {
        _post(0);
        core.forceDexBalance(hedge, CORE_MARGIN / 2);
        assertTrue(_tryToActivate(CORE_MARGIN / 2));
        _post(0);
        assertEq(_worth(lp), LP_DEPOSIT - CORE_MARGIN / 2, "the LP pays for what the operator took out");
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

    /// @dev The operator's call. False if the vault refuses it for want of margin; any other revert fails the test.
    function _tryToActivate(uint256 margin) internal returns (bool) {
        vm.prank(owner);
        try vault.activateCore(margin) {
            return true;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), ISeiz3Vault.LowMargin.selector);
            return false;
        }
    }

    /// @dev A snapshot of CORE_MARGIN with `inSpot` of it in the spot balance (8 decimals there).
    function _postSplit(uint64 inSpot) internal {
        _nextBlock(1);
        HyperCoreGateway.Snapshot memory s = _snapshot(0);
        s.accountValue = int64(CORE_MARGIN - inSpot);
        s.spotUsdcWei = inSpot * 100;
        vm.prank(relayer);
        gateway.relay(s);
    }

    /// @dev Redeem all that the vault can pay right now.
    function _leave(address who) internal returns (uint256 out) {
        uint256 shares = vault.maxRedeem(who);
        vm.prank(who);
        out = vault.redeem(shares, who, who);
    }
}
