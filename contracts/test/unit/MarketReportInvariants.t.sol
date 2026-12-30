// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {CreReport, IKeystoneForwarder} from "../utils/CreReport.sol";
import {SimulationForwarder} from "../utils/SimulationForwarder.sol";

/// @dev Everything that moves RiskParams' market facts, in any order: the owner's own values, the feed going on and off,
///      the forwarder changing, a DON reporting through Chainlink's forwarder and a stranger through the simulation one.
///      Keeps the last report that landed and who delivered it, apart from the contract's own bookkeeping. What must
///      not happen is counted, not asserted: an invariant run discards a handler call that reverts.
contract MarketReportHandler is Test {
    struct Report {
        bool open;
        uint256 capacity;
        uint64 observedAt;
    }

    RiskParams internal immutable risk;
    SimulationForwarder internal immutable simulation;
    address internal immutable keystone; // Chainlink's forwarder: only the DON's reports come through it
    address internal immutable owner;
    address internal immutable stranger = makeAddr("stranger");

    bool public ownerOpen;
    address public lastForwarder; // delivered the last report that landed
    Report internal _last;

    uint256 public outOfOrder; // reports that landed though they were no newer than the last
    uint256 public openedToAll; // reports that landed from someone who is no forwarder
    uint256 public wronglyRefused; // newer reports from the trusted forwarder that didn't land

    constructor(RiskParams risk_, SimulationForwarder simulation_, address keystone_, address owner_) {
        risk = risk_;
        simulation = simulation_;
        keystone = keystone_;
        owner = owner_;
    }

    function last() external view returns (Report memory) {
        return _last;
    }

    function ownerSetsMarket(bool open) external {
        vm.prank(owner);
        risk.setMarketOpen(open);
        ownerOpen = open;
    }

    function ownerSetsCap(uint256 cap) external {
        RiskParams.Params memory p = risk.params();
        p.maxLiquidation = bound(cap, 0, 1_000_000e6);
        vm.prank(owner);
        risk.setParams(p);
    }

    function ownerSetsFeed(uint32 age, bool off) external {
        vm.prank(owner);
        risk.setMaxReportAge(off ? 0 : uint32(bound(age, 1, 1 days)));
    }

    function ownerSetsForwarder(uint256 pick) external {
        address[4] memory forwarders = [keystone, address(simulation), DeployHelpers.CRE_OFF, address(0)];
        vm.prank(owner);
        risk.setForwarderAddress(forwarders[pick % forwarders.length]);
    }

    function donReports(bool open, uint256 capacity, uint256 behind) external {
        Report memory r = Report(open, capacity, _observed(behind));
        vm.prank(keystone);
        try risk.onReport("", abi.encode(r.open, r.capacity, r.observedAt)) {
            _landed(r, keystone);
        } catch {
            if (risk.getForwarderAddress() == keystone && r.observedAt > _last.observedAt) ++wronglyRefused;
        }
    }

    /// @dev A stranger picks the contents freely, and goes through the simulation forwarder: it logs a refused report
    ///      instead of reverting.
    function strangerReportsAnything(bool open, uint256 capacity, uint256 behind) external {
        Report memory r = Report(open, capacity, _observed(behind));
        CreReport.Workflow memory w = CreReport.Workflow({id: bytes32(0), name: bytes10(0), owner: stranger});
        bytes memory raw = CreReport.encode(bytes32(0), w, abi.encode(r.open, r.capacity, r.observedAt));
        (, uint64 before,) = risk.lastReport();
        vm.prank(stranger);
        IKeystoneForwarder(address(simulation)).report(address(risk), raw, "", new bytes[](0));
        (, uint64 observedAt,) = risk.lastReport();
        if (observedAt != before) _landed(r, address(simulation));
    }

    function strangerCallsDirectly(bool open, uint256 capacity) external {
        vm.prank(stranger);
        try risk.onReport("", abi.encode(open, capacity, _observed(0))) {
            ++openedToAll;
        } catch {}
    }

    function timePasses(uint256 secs) external {
        vm.warp(vm.getBlockTimestamp() + bound(secs, 1, 10 minutes));
    }

    /// @dev Up to ten minutes old, or up to a minute ahead: what RiskParams allows for clocks that differ.
    function _observed(uint256 behind) internal view returns (uint64) {
        return uint64(vm.getBlockTimestamp() + 60 - bound(behind, 0, 11 minutes));
    }

    function _landed(Report memory r, address forwarder) internal {
        if (r.observedAt <= _last.observedAt) ++outOfOrder;
        _last = r;
        lastForwarder = forwarder;
    }
}

/// @notice Audit finding 18: whatever a stranger reports and whenever, the vault's cap and market flag are the owner's or
///         the trusted forwarder's. A stranger's report counts only while the owner has both turned the feed on and
///         trusted the simulation forwarder, and stops counting as soon as either is undone.
contract MarketReportInvariantsTest is Test {
    RiskParams internal risk;
    SimulationForwarder internal simulation;
    MarketReportHandler internal handler;

    function setUp() public {
        vm.warp(1_800_000_000);
        address owner = makeAddr("owner");
        address keystone = makeAddr("keystoneForwarder");
        simulation = new SimulationForwarder();
        risk = new RiskParams(owner, address(simulation), DeployHelpers.defaultRisk()); // as on the live stack
        handler = new MarketReportHandler(risk, simulation, keystone, owner);
        targetContract(address(handler));
    }

    function invariant_onlyTheOwnerAndTheTrustedForwarderCount() public view {
        uint256 age = risk.maxReportAge();
        address trusted = risk.getForwarderAddress();
        MarketReportHandler.Report memory r = handler.last();
        uint256 cap = risk.params().maxLiquidation;
        bool open = handler.ownerOpen();

        if (age != 0 && r.observedAt != 0 && handler.lastForwarder() == trusted) {
            bool fresh = vm.getBlockTimestamp() <= r.observedAt + age;
            uint256 reported = fresh ? r.capacity : 0; // too old: no liquidations, after-hours pricing
            if (reported < cap) cap = reported;
            open = fresh && r.open;
        }

        assertEq(risk.get().maxLiquidation, cap, "the liquidation cap");
        assertEq(risk.marketOpen(), open, "the market flag");
    }

    /// Nothing a report carries reaches the owner's other parameters, or the cap the owner set.
    function invariant_reportsOnlyLowerTheCap() public view {
        RiskParams.Params memory set = risk.params();
        RiskParams.Params memory enforced = risk.get();
        assertLe(enforced.maxLiquidation, set.maxLiquidation);
        enforced.maxLiquidation = set.maxLiquidation;
        assertEq(abi.encode(enforced), abi.encode(set));
    }

    /// The last report's time never goes back, whichever forwarder reports and whether the feed is on: a report that
    /// reverted can't be sent again once a later one is in.
    function invariant_theLastReportStays() public view {
        (, uint64 observedAt,) = risk.lastReport();
        assertEq(observedAt, handler.last().observedAt);
        assertEq(handler.outOfOrder(), 0);
    }

    /// Only a trusted forwarder delivers, and it always can, so the feed is current when the owner turns it on.
    function invariant_onlyTheTrustedForwarderDelivers() public view {
        assertEq(handler.openedToAll(), 0, "nobody reports without a forwarder");
        assertEq(handler.wronglyRefused(), 0, "the trusted forwarder's newer reports land");
    }
}
