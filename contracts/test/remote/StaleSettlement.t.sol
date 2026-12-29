// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 10 (.solidity-auditor/runs/20261223-030250/full-report.md): the gateway counted an
///         acknowledgement even when it dropped the snapshot that carried it, and then called the orders settled on the
///         snapshot it had kept. When that one was from before the order, `syncHedge` found no short and sent it again:
///         80 NVDA short against 40 NVDA of stock in the first two cases here. Now a snapshot settles only the orders
///         that were acknowledged when it was stored, and an acknowledgement in the same second replaces it.
/// @dev Snapshot times are whole seconds of HyperCore's clock, so two observations either side of a fill can share one.
///      Each test starts with a heartbeat in this very second, a short in flight and a HyperCore that has filled it.
contract StaleSettlementTest is RemoteBase {
    int64 internal constant SHORT = -40_000; // SEIZE in Core size units

    address internal anyone = makeAddr("anyone");

    function setUp() public override {
        super.setUp();
        _setPrice(CRASH_PX); // posts a heartbeat: no position yet
        _liquidate(SEIZE);
        _place(1);
        core.processBlock();
        assertEq(core.szi(hedge), SHORT, "HyperCore filled the short");
        assertEq(gateway.lastSnapshot().observedAt, vm.getBlockTimestamp(), "in the second of the last snapshot");
    }

    function test_ackInTheSameSecond_confirmsTheShort() public {
        _acknowledge(uint64(vm.getBlockTimestamp()));
        assertTrue(gateway.settled());
        assertEq(
            gateway.position(address(vault), PERP_INDEX).szi, SHORT, "the snapshot with the fill replaced the other"
        );

        _nextBlock(risk.get().orderDelaySec);
        _syncByAnyone();
        _assertHedgedByOneOrder();
    }

    /// When HyperCore's clock reads a second less than it did for the last snapshot, the gateway keeps that one. It is
    /// from before the order, so the vault waits for the next.
    function test_ackFromAClockBehind_waitsForTheNextSnapshot() public {
        _acknowledge(uint64(vm.getBlockTimestamp()) - 1);
        assertEq(gateway.executedNonce(), 1, "the acknowledgement counts");
        assertEq(gateway.position(address(vault), PERP_INDEX).szi, 0, "the position is from before the order");
        assertFalse(gateway.settled(), "so it settles nothing");

        _nextBlock(risk.get().orderDelaySec);
        vm.expectRevert(ISeiz3Vault.TooEarly.selector);
        vault.syncHedge();

        _post(gateway.executedNonce()); // the relayer's next heartbeat
        assertTrue(gateway.settled());
        _syncByAnyone();
        _assertHedgedByOneOrder();
    }

    function _syncByAnyone() internal {
        vm.prank(anyone);
        vault.syncHedge();
    }

    function _assertHedgedByOneOrder() internal view {
        (int64 pending,) = _pending();
        assertEq(pending, 0, "confirmed");
        assertEq(vault.confirmedShort(), SHORT);
        assertEq(gateway.actionCount(), 1, "and the short was sent once");
    }

    /// @dev The relayer reads the account back, filled short and all, at `observedAt` and acknowledges the order.
    function _acknowledge(uint64 observedAt) internal {
        HyperCoreGateway.Snapshot memory s = _snapshot(gateway.actionCount());
        s.observedAt = observedAt;
        assertEq(s.szi, SHORT, "the relayer saw the short");
        vm.prank(relayer);
        gateway.relay(s);
    }
}
