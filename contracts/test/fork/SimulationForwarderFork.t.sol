// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {CreReport, IKeystoneForwarder} from "../utils/CreReport.sol";
import {SimulationForwarder} from "../utils/SimulationForwarder.sol";

interface ITypeAndVersion {
    function typeAndVersion() external view returns (string memory);
}

/// @notice Chainlink's CRE simulation forwarder on Base Sepolia, the real contract, on a fork. It shows what
///         test/utils/SimulationForwarder.sol copies from it, which test/remote/UnauthenticatedForwarder.t.sol rests
///         on. Skips without BASE_SEPOLIA_RPC_URL.
/// Run: BASE_SEPOLIA_RPC_URL=https://sepolia.base.org pnpm contracts:test:fork
contract SimulationForwarderForkTest is Test {
    address internal constant SIM_FORWARDER = 0x82300bd7c3958625581cc2F77bC6464dcEcDF3e5;
    uint32 internal constant PERP_INDEX = 650_002; // testnet xyz:NVDA, as on the live stack
    uint32 internal constant DEX = 65;

    address internal owner = makeAddr("owner");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_SEPOLIA_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 84_532, "not Base Sepolia");
    }

    function test_isChainlinksSimulationForwarder() public view {
        assertEq(ITypeAndVersion(SIM_FORWARDER).typeAndVersion(), "MockKeystoneForwarder 1.0.0");
    }

    function test_deliversAStrangersReportWithNoSignature() public {
        HyperCoreGateway gateway = _gatewayTrusting(SIM_FORWARDER);
        HyperCoreGateway.Snapshot memory s = _snapshot();
        bytes32 executionId = keccak256("a stranger's report");

        vm.expectEmit(SIM_FORWARDER);
        emit SimulationForwarder.ReportProcessed(address(gateway), executionId, CreReport.REPORT_ID, true);
        vm.prank(stranger);
        IKeystoneForwarder(SIM_FORWARDER).report(address(gateway), _raw(executionId, s), "", new bytes[](0));

        assertEq(gateway.lastSnapshot().accountValue, s.accountValue, "the gateway took the stranger's snapshot");
    }

    function test_aRefusedReportIsOnlyLogged() public {
        HyperCoreGateway gateway = _gatewayTrusting(makeAddr("anotherForwarder"));
        bytes32 executionId = keccak256("a refused report");

        vm.expectEmit(SIM_FORWARDER);
        emit SimulationForwarder.ReportProcessed(address(gateway), executionId, CreReport.REPORT_ID, false);
        vm.prank(stranger);
        IKeystoneForwarder(SIM_FORWARDER).report(address(gateway), _raw(executionId, _snapshot()), "", new bytes[](0));

        assertEq(gateway.lastSnapshot().observedAt, 0, "nothing posted");
    }

    /// @dev The fix, against the real forwarder: DeployRemote.s.sol with no CRE_* variable set, on Base Sepolia.
    function test_deployDefaultRefusesAStrangersReport() public {
        address forwarder =
            DeployHelpers.creForwarder({explicitForwarder: address(0), production: false, simulation: false});
        assertEq(forwarder.code.length, 0, "CRE_OFF is no contract on Base Sepolia");
        HyperCoreGateway gateway = _gatewayTrusting(forwarder);
        bytes32 executionId = keccak256("a stranger's report, after the fix");

        vm.expectEmit(SIM_FORWARDER);
        emit SimulationForwarder.ReportProcessed(address(gateway), executionId, CreReport.REPORT_ID, false);
        vm.prank(stranger);
        IKeystoneForwarder(SIM_FORWARDER).report(address(gateway), _raw(executionId, _snapshot()), "", new bytes[](0));

        assertEq(gateway.lastSnapshot().observedAt, 0, "nothing posted");
    }

    function _gatewayTrusting(address forwarder) internal returns (HyperCoreGateway g) {
        g = new HyperCoreGateway(owner, forwarder, makeAddr("relayer"), PERP_INDEX, DEX);
        vm.prank(owner);
        g.setAccount(makeAddr("vault"));
    }

    function _snapshot() internal view returns (HyperCoreGateway.Snapshot memory s) {
        s.observedAt = uint64(block.timestamp);
        s.accountValue = 1_000_000_000e6; // a billion USDC on HyperCore
        s.oraclePx = 212_000;
        s.markPx = 212_000;
        s.exists = true;
    }

    /// @dev Metadata that names no deployed workflow, and no signatures alongside it.
    function _raw(bytes32 executionId, HyperCoreGateway.Snapshot memory s) internal view returns (bytes memory) {
        CreReport.Workflow memory any = CreReport.Workflow({id: bytes32(0), name: bytes10(0), owner: stranger});
        return CreReport.encode(executionId, any, abi.encode(s));
    }
}
