// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {ForgedSnapshotBase} from "./UnauthenticatedForwarder.t.sol";

/// @notice Audit finding 18 (.solidity-auditor/runs/20261223-030250/full-report.md): RiskParams takes a market report
///         from anyone who calls the forwarder it trusts, and its feed is on from the deploy. Through Chainlink's
///         simulation forwarder, which checks no signature, a stranger sets the liquidation cap and the market flag.
/// @dev Sizes, prices and waits come from the setup (`RemoteBase`), `RiskParams` and the hook's settings.
abstract contract MarketReportBase is ForgedSnapshotBase {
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

/// @notice The stack as it was deployed on Base Sepolia: RiskParams trusts the simulation forwarder.
contract OpenMarketReportsTest is MarketReportBase {
    function _trustedForwarder() internal pure override returns (address) {
        return SIM_FORWARDER;
    }

    function setUp() public override {
        super.setUp();
        _setPrice(CRASH_PX);
    }

    function test_strangerStopsEveryLiquidation() public {
        assertGt(risk.maxReportAge(), 0, "the feed is on from the deploy");
        _assertLiquidates();

        _strangerReports({open: false, capacity: 0});
        _assertNothingLiquidates();

        // one report is enough: once it is too old, the vault waits for a next one that never comes
        _wait(uint256(risk.maxReportAge()) + 1);
        _assertNothingLiquidates();
    }

    function test_strangerOverridesTheMarketFlag() public {
        assertFalse(risk.marketOpen(), "after the bell, says the owner");
        (, uint256 askClosed, uint24 feeClosed,) = hook.quote();
        uint32 cooldownClosed = risk.cooldown();

        _strangerReports({open: true, capacity: type(uint256).max});

        assertTrue(risk.marketOpen(), "open, says a stranger");
        (, uint256 ask, uint24 fee,) = hook.quote();
        assertLt(ask, askClosed, "the hook sells the vault's stock at the open-market spread");
        assertLt(fee, feeClosed);
        assertLt(risk.cooldown(), cooldownClosed, "and the vault unwinds at the open-market pace");
    }

    /// The report's Option A alone: the owner takes the forwarder away, and the stranger's last report stays in force.
    function test_takingTheForwarderAwayDoesNotEndIt() public {
        _strangerReports({open: false, capacity: 0});

        _trust(DeployHelpers.CRE_OFF);
        _assertNothingLiquidates();

        _wait(uint256(risk.maxReportAge()) + 1);
        _assertNothingLiquidates();
    }

    /// The feed is off, as on the live stack, but reports are stored all the same. When the owner turns it on with a
    /// forwarder that does check signatures, the stranger's report is what it starts with.
    function test_reportStoredWhileTheFeedIsOff_takesOverWhenItGoesOn() public {
        uint32 age = risk.maxReportAge();
        _setFeed(0);
        _strangerReports({open: false, capacity: 0});
        _assertLiquidates();

        _trust(DeployHelpers.BASE_SEPOLIA_FORWARDER);
        _setFeed(age);
        _assertNothingLiquidates();
    }
}

/// @notice What finding 1's fix already closes: a deploy trusts `DeployHelpers.CRE_OFF`, so no stranger's report lands.
contract MarketReportsWithNoForwarderTest is MarketReportBase {
    function _trustedForwarder() internal view override returns (address) {
        return DeployHelpers.creForwarder({explicitForwarder: address(0), production: false, simulation: false});
    }

    function test_strangerChangesNothing() public {
        _setPrice(CRASH_PX);
        _setFeed(300); // on, so that a report would count
        bool open = risk.marketOpen();

        _strangerReports({open: !open, capacity: 0});

        assertEq(risk.marketOpen(), open, "the owner's market flag");
        assertEq(abi.encode(risk.get()), abi.encode(risk.params()), "and the owner's caps");
        _assertLiquidates();
    }
}
