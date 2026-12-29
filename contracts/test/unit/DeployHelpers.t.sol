// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";

/// @dev `DeployHelpers.creForwarder` behind an external call, so `expectRevert` sees its reverts.
contract CreForwarderHarness {
    function creForwarder(address explicitForwarder, bool production, bool simulation) external view returns (address) {
        return DeployHelpers.creForwarder(explicitForwarder, production, simulation);
    }
}

/// @notice The CRE forwarder DeployRemote.s.sol gives RiskParams and the gateway: none unless one is named (audit
///         finding 1, test/remote/UnauthenticatedForwarder.t.sol).
contract DeployHelpersTest is Test {
    CreForwarderHarness internal h;

    function setUp() public {
        h = new CreForwarderHarness();
    }

    function testFuzz_creForwarder_offByDefault(uint64 chainId) public {
        vm.chainId(chainId);
        address forwarder = h.creForwarder({explicitForwarder: address(0), production: false, simulation: false});
        assertEq(forwarder, DeployHelpers.CRE_OFF);
        assertNotEq(forwarder, address(0), "ReceiverTemplate lets every caller through a zero forwarder");
    }

    function test_creForwarder_offByDefaultOnBaseSepolia() public {
        vm.chainId(DeployHelpers.BASE_SEPOLIA_CHAIN_ID); // where the simulation forwarder used to be the default
        assertEq(h.creForwarder(address(0), false, false), DeployHelpers.CRE_OFF);
    }

    function test_creForwarder_productionOnBaseSepolia() public {
        vm.chainId(DeployHelpers.BASE_SEPOLIA_CHAIN_ID);
        assertEq(h.creForwarder(address(0), true, false), DeployHelpers.BASE_SEPOLIA_FORWARDER);
    }

    function test_creForwarder_simulationOnlyWhenNamed() public {
        vm.chainId(DeployHelpers.BASE_SEPOLIA_CHAIN_ID);
        assertEq(h.creForwarder(address(0), false, true), DeployHelpers.BASE_SEPOLIA_SIM_FORWARDER);
    }

    function testFuzz_creForwarder_explicitWins(
        address explicitForwarder,
        bool production,
        bool simulation,
        uint64 chainId
    ) public {
        vm.assume(explicitForwarder != address(0));
        vm.chainId(chainId);
        assertEq(h.creForwarder(explicitForwarder, production, simulation), explicitForwarder);
    }

    function testFuzz_creForwarder_bothFlagsRevert(uint64 chainId) public {
        vm.chainId(chainId);
        vm.expectRevert(bytes("CRE_PRODUCTION and CRE_SIMULATION: set one"));
        h.creForwarder(address(0), true, true);
    }

    function testFuzz_creForwarder_aFlagOffBaseSepoliaReverts(uint64 chainId, bool production) public {
        vm.assume(chainId != DeployHelpers.BASE_SEPOLIA_CHAIN_ID);
        vm.chainId(chainId);
        vm.expectRevert(bytes("no Chainlink forwarder known on this chain: set CRE_FORWARDER"));
        h.creForwarder(address(0), production, !production);
    }
}
