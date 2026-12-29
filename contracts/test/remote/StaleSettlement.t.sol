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

    /// Whatever HyperCore's clock said, the short goes out once and the next heartbeat is enough to confirm it.
    function testFuzz_anyAckTime_sendsTheShortOnce(uint256 behind) public {
        _acknowledge(uint64(vm.getBlockTimestamp() - bound(behind, 0, gateway.maxStateAge())));
        _nextBlock(risk.get().orderDelaySec);
        if (gateway.settled()) _syncByAnyone();

        _post(gateway.executedNonce());
        _syncByAnyone();
        _assertHedgedByOneOrder();
    }

    /// A true retry still works: when HyperCore filled nothing, the acknowledgement in the same second says so.
    function test_rejectedOrder_isSentAgain() public {
        core.forcePosition(hedge, 0, 0); // as if HyperCore had turned the order down
        HyperCoreGateway.Snapshot memory s = _snapshot(1);
        vm.prank(relayer);
        gateway.relay(s);

        _nextBlock(risk.get().orderDelaySec);
        _syncByAnyone();
        (int64 pending, uint8 tries) = _pending();
        assertEq(pending, SHORT, "the whole short is on its way again");
        assertEq(tries, 2);

        _relay();
        _syncByAnyone();
        assertEq(core.szi(hedge), SHORT);
        assertEq(vault.confirmedShort(), SHORT);
    }

    // ─── the tie goes to an acknowledgement, and only to that ─────────────

    /// The DON's view of the same second, from before the fill, can't undo what the relayer's settled.
    function test_donReportInTheSameSecond_doesNotReplaceTheAck() public {
        HyperCoreGateway.Snapshot memory don = gateway.lastSnapshot(); // no position yet
        _acknowledge(uint64(vm.getBlockTimestamp()));

        vm.expectEmit(address(gateway));
        emit HyperCoreGateway.SnapshotIgnored(creForwarder, don.observedAt, don.observedAt);
        vm.prank(creForwarder);
        gateway.onReport("", abi.encode(don));
        assertEq(gateway.lastSnapshot().szi, SHORT);
        assertTrue(gateway.settled());
    }

    /// The DON never vouches for an order, so its report doesn't win a tie by claiming to.
    function test_donReportInTheSameSecond_cannotClaimAnAck() public {
        HyperCoreGateway.Snapshot memory don = _snapshot(1);
        vm.prank(creForwarder);
        gateway.onReport("", abi.encode(don));
        assertEq(gateway.lastSnapshot().szi, 0, "the heartbeat stays");
        assertEq(gateway.executedNonce(), 0);
        assertFalse(gateway.settled());
    }

    /// Repeating an acknowledgement is a heartbeat: it replaces nothing in its own second.
    function test_repeatedAckInTheSameSecond_isIgnored() public {
        _acknowledge(uint64(vm.getBlockTimestamp()));
        HyperCoreGateway.Snapshot memory again = _snapshot(1);
        again.szi = 0;
        vm.prank(relayer);
        gateway.relay(again);
        assertEq(gateway.lastSnapshot().szi, SHORT);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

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
