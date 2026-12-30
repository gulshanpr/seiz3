// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {ForgedSnapshotBase} from "./UnauthenticatedForwarder.t.sol";

/// @notice Audit finding 18 (.solidity-auditor/runs/20261223-030250/full-report.md): RiskParams took a market report from
///         anyone who called the forwarder it trusts, and its feed was on from the deploy. Through Chainlink's simulation
///         forwarder, which checks no signature, a stranger stopped every liquidation and set the market flag, even
///         after the owner had taken the forwarder away. Now the feed is off until the owner turns it on, and a report
///         counts only while the forwarder that delivered it is still trusted.
/// @dev Sizes, prices and waits come from the setup (`RemoteBase`), `RiskParams` and the hook's settings.
abstract contract MarketReportBase is ForgedSnapshotBase {
    /// @dev How old a report may get once the owner turns the feed on: five one-minute cron runs.
    uint32 internal constant FEED_AGE = 300;

    /// @dev A stranger's market report through the simulation forwarder, observed now.
    function _strangerReports(bool open, uint256 capacity) internal {
        bytes memory report = abi.encode(open, capacity, uint64(vm.getBlockTimestamp()));
        vm.prank(attacker);
        _reportThroughSimulationForwarder(address(risk), report, _anyWorkflow());
    }

    function _setFeed(uint32 age) internal {
        vm.prank(owner);
        risk.setMaxReportAge(age);
    }

    function _trust(address forwarder) internal {
        vm.prank(owner);
        risk.setForwarderAddress(forwarder);
    }

    /// @dev The borrower is under water and the vault may take them, whatever the size: the whole of `SEIZE`, and the
    ///      smallest liquidation there is. Leaves the state as it was.
    function _assertLiquidates() internal {
        uint256 before = vm.snapshotState();
        _liquidate(SEIZE);
        assertEq(vault.inventory(), SEIZE, "the vault liquidates");
        vm.revertToState(before);
        _liquidate(_smallest(CRASH_PX));
        vm.revertToState(before);
    }

    function _assertNothingLiquidates() internal {
        uint256 smallest = _smallest(CRASH_PX);
        vm.expectRevert(ISeiz3Vault.OverCap.selector);
        _liquidate(SEIZE);
        vm.expectRevert(ISeiz3Vault.OverCap.selector);
        _liquidate(smallest);
    }
}

/// @notice The stack as it is on Base Sepolia until the owner runs `scripts/base-stack.sh sepolia cre-forwarder off`:
///         RiskParams trusts the simulation forwarder, so a stranger's reports are stored.
contract OpenMarketReportsTest is MarketReportBase {
    function _trustedForwarder() internal pure override returns (address) {
        return SIM_FORWARDER;
    }

    function setUp() public override {
        super.setUp();
        _setPrice(CRASH_PX);
    }

    function test_strangerCannotStopLiquidations() public {
        assertEq(risk.maxReportAge(), 0, "the feed is off from the deploy");

        _strangerReports({open: false, capacity: 0});
        _assertStored(false, 0);
        _assertLiquidates();

        _wait(uint256(FEED_AGE) + 1);
        _assertLiquidates();
    }

    function test_strangerCannotSetTheMarketFlag() public {
        assertFalse(risk.marketOpen(), "after the bell, says the owner");
        (, uint256 askClosed, uint24 feeClosed,) = hook.quote();
        uint32 cooldownClosed = risk.cooldown();

        _strangerReports({open: true, capacity: type(uint128).max});

        _assertStored(true, type(uint128).max);
        assertFalse(risk.marketOpen(), "still after the bell");
        (, uint256 ask, uint24 fee,) = hook.quote();
        assertEq(ask, askClosed, "the hook keeps the after-hours spread");
        assertEq(fee, feeClosed);
        assertEq(risk.cooldown(), cooldownClosed, "and the vault its after-hours pace");
    }

    /// The report's Option A, with the feed on: taking the forwarder away now ends the attack.
    function test_takingTheForwarderAwayEndsIt() public {
        _setFeed(FEED_AGE);
        _strangerReports({open: false, capacity: 0});
        _assertNothingLiquidates(); // why the feed must not be on with this forwarder

        _trust(DeployHelpers.CRE_OFF);
        _assertLiquidates();

        _wait(uint256(FEED_AGE) + 1);
        _assertLiquidates();
    }

    /// The feed is off, but reports are stored all the same. When the owner turns it on with a forwarder that does check
    /// signatures, the stranger's report doesn't come back.
    function test_reportStoredWhileTheFeedIsOff_doesNotCountWhenItGoesOn() public {
        _strangerReports({open: false, capacity: 0});

        _trust(DeployHelpers.BASE_SEPOLIA_FORWARDER);
        _setFeed(FEED_AGE);
        _assertLiquidates();

        // the owner's caps apply until that forwarder reports
        _nextBlock(1);
        uint256 capacity = risk.params().maxLiquidation - 1;
        vm.prank(DeployHelpers.BASE_SEPOLIA_FORWARDER);
        risk.onReport("", abi.encode(true, capacity, uint64(vm.getBlockTimestamp())));
        assertEq(risk.get().maxLiquidation, capacity);
        assertTrue(risk.marketOpen());
    }

    /// Whatever the stranger reported and however long the feed lets it count, taking the forwarder away leaves the vault
    /// and the hook as if it had never been sent.
    function testFuzz_takingTheForwarderAwayUndoesAnyReport(
        bool ownerOpen,
        bool open,
        uint256 capacity,
        uint32 age,
        uint256 later
    ) public {
        vm.prank(owner);
        risk.setMarketOpen(ownerOpen);
        (, uint256 ask, uint24 fee,) = hook.quote();
        _setFeed(age);
        _strangerReports(open, capacity);

        _trust(DeployHelpers.CRE_OFF);
        _wait(bound(later, 1, 2 days));

        assertEq(abi.encode(risk.get()), abi.encode(risk.params()), "the owner's caps");
        assertEq(risk.marketOpen(), ownerOpen, "the owner's market flag");
        (, uint256 askAfter, uint24 feeAfter,) = hook.quote();
        assertEq(askAfter, ask);
        assertEq(feeAfter, fee);
        _assertLiquidates();
    }

    function _assertStored(bool open, uint128 capacity) internal view {
        (bool storedOpen, uint64 observedAt, uint128 storedCapacity) = risk.lastReport();
        assertEq(observedAt, vm.getBlockTimestamp(), "the report landed");
        assertEq(storedOpen, open);
        assertEq(storedCapacity, capacity);
    }
}

/// @notice What finding 1's fix already closes: a deploy trusts `DeployHelpers.CRE_OFF`, so no stranger's report lands.
contract MarketReportsWithNoForwarderTest is MarketReportBase {
    function _trustedForwarder() internal view override returns (address) {
        return DeployHelpers.creForwarder({explicitForwarder: address(0), production: false, simulation: false});
    }

    function test_strangerChangesNothing() public {
        _setPrice(CRASH_PX);
        _setFeed(FEED_AGE); // so that a report would count
        bool open = risk.marketOpen();

        _strangerReports({open: !open, capacity: 0});

        assertEq(risk.marketOpen(), open, "the owner's market flag");
        assertEq(abi.encode(risk.get()), abi.encode(risk.params()), "and the owner's caps");
        _assertLiquidates();
    }
}
