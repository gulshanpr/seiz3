// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";

/// @notice Audit finding 10: whenever the gateway says `settled()`, its position is the one HyperCore holds after every
///         order. The fuzzer mixes the vault's orders, the relayer's snapshots and the DON's, each read at one moment
///         and delivered at another, with up to three seconds or none at all between any two steps.
/// @dev The test is its own handler. HyperCore is one number here (`szi`), and only the vault's orders move it.
abstract contract SettlementInvariants is Test {
    uint32 internal constant PERP_INDEX = 10_002;
    uint32 internal constant DEX = 1;

    address internal forwarder = makeAddr("forwarder");
    address internal relayer = makeAddr("relayer");
    address internal vault = makeAddr("vault");
    HyperCoreGateway internal gateway;

    int64 internal szi; // the hedge account's true position
    uint64 internal placed; // orders HyperCore has seen
    HyperCoreGateway.Snapshot internal relayerRead; // taken, not delivered yet (observedAt 0: none)
    HyperCoreGateway.Snapshot internal donRead;

    function setUp() public virtual {
        vm.warp(1_760_000_000);
        gateway = new HyperCoreGateway(address(this), forwarder, relayer, PERP_INDEX, DEX);
        gateway.setAccount(vault);
        targetContract(address(this));
    }

    /// @dev How far HyperCore's clock is off when the relayer reads it, in seconds.
    function _clockError(uint256 seed) internal pure virtual returns (int256);

    // ─── actions ──────────────────────────────────────────────────────────

    function doOrder(uint64 size) external {
        vm.prank(vault);
        gateway.placeOrder(110_002, false, 1, uint64(bound(size, 1, 1000)), false, 1);
    }

    /// @dev The relayer places every waiting order and reads the account back. As the real one, it has one transaction
    ///      out at a time.
    function doRelayerRead(uint256 clockSeed) external {
        if (relayerRead.observedAt != 0) return;
        _place();
        relayerRead = _read(int256(vm.getBlockTimestamp()) + _clockError(clockSeed), placed);
    }

    function doRelayerDeliver() external {
        if (relayerRead.observedAt != 0) _deliverRelayerRead();
    }

    function doDonRead() external {
        donRead = _read(int256(vm.getBlockTimestamp()), 0);
    }

    function doDonDeliver() external {
        if (donRead.observedAt == 0) return;
        vm.prank(forwarder);
        gateway.onReport("", abi.encode(donRead));
        delete donRead;
    }

    function doWait(uint256 secs) external {
        vm.warp(vm.getBlockTimestamp() + bound(secs, 1, 3));
    }

    // ─── what always holds ────────────────────────────────────────────────

    function invariant_settledMeansThePositionAfterEveryOrder() public view {
        if (!gateway.settled() || gateway.lastSnapshot().observedAt == 0) return;
        assertEq(placed, gateway.actionCount(), "HyperCore has seen every order");
        assertEq(gateway.lastSnapshot().szi, szi);
    }

    /// @dev However a run ends, one more round of the relayer settles everything: no order waits for ever.
    function afterInvariant() public {
        if (relayerRead.observedAt != 0) _deliverRelayerRead();
        vm.warp(vm.getBlockTimestamp() + 10); // the relayer's heartbeat
        _place();
        relayerRead = _read(int256(vm.getBlockTimestamp()), placed);
        _deliverRelayerRead();
        assertTrue(gateway.settled());
        assertEq(gateway.lastSnapshot().szi, szi);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _place() internal {
        for (uint64 n = gateway.actionCount(); placed < n;) {
            szi -= int64(gateway.orders(++placed).sz);
        }
    }

    function _read(int256 at, uint64 executed) internal view returns (HyperCoreGateway.Snapshot memory s) {
        s.observedAt = uint64(uint256(at));
        s.szi = szi;
        s.exists = true;
        s.executedNonce = executed;
    }

    function _deliverRelayerRead() internal {
        vm.prank(relayer);
        gateway.relay(relayerRead);
        delete relayerRead;
    }
}

/// @notice Both sources, on one clock that runs true.
contract SettlementTwoSourcesTest is SettlementInvariants {
    function _clockError(uint256) internal pure override returns (int256) {
        return 0;
    }
}

/// @notice The relayer alone, as on the live stack, reading a clock that jumps five seconds either way: `settled()` may
///         not depend on the times at all.
contract SettlementUnsteadyClockTest is SettlementInvariants {
    function setUp() public override {
        super.setUp();
        bytes4[] memory actions = new bytes4[](4);
        actions[0] = this.doOrder.selector;
        actions[1] = this.doRelayerRead.selector;
        actions[2] = this.doRelayerDeliver.selector;
        actions[3] = this.doWait.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
    }

    function _clockError(uint256 seed) internal pure override returns (int256) {
        return int256(bound(seed, 0, 10)) - 5;
    }
}
