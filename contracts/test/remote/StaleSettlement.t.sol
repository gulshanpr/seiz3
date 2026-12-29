// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 10 (.solidity-auditor/runs/20261223-030250/full-report.md): the gateway counted an
///         acknowledgement even when it dropped the snapshot that carried it, and then called the orders settled on the
///         snapshot it had kept. When that one was from before the order, `syncHedge` found no short and sent it again:
///         twice the stock was short in the first two cases here. Now a snapshot settles only the orders that were
///         acknowledged when it was stored, and an acknowledgement in the same second replaces it.
/// @dev Snapshot times are whole seconds of HyperCore's clock, so two observations either side of a fill can share one.
///      Each test starts with a heartbeat in this very second, a short in flight and a HyperCore that has filled it.
///      Sizes and waits come from the setup (`RemoteBase`) and from `RiskParams`, so the tests hold for any of them.
contract StaleSettlementTest is RemoteBase {
    address internal anyone = makeAddr("anyone");
    int64 internal short; // what the liquidation needs on HyperCore, in Core size units

    function setUp() public override {
        super.setUp();
        _setPrice(CRASH_PX); // posts a heartbeat: no position yet
    }

    function test_ackInTheSameSecond_confirmsTheShort() public {
        _fillShort(SEIZE);
        _acknowledge(uint64(vm.getBlockTimestamp()));
        assertTrue(gateway.settled());
        assertEq(
            gateway.position(address(vault), PERP_INDEX).szi, short, "the snapshot with the fill replaced the other"
        );

        _afterOrderDelay();
        _syncByAnyone();
        _assertHedgedByOneOrder();
    }

    /// When HyperCore's clock reads a second less than it did for the last snapshot, the gateway keeps that one. It is
    /// from before the order, so the vault waits for the next.
    function test_ackFromAClockBehind_waitsForTheNextSnapshot() public {
        _fillShort(SEIZE);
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

    /// Whatever the size and whatever HyperCore's clock said, the short goes out once and the next heartbeat is enough
    /// to confirm it. The sizes lie on both sides of `maxUnhedged`: under it the vault used to accept having no short.
    function testFuzz_anySizeAndAckTime_sendsTheShortOnce(uint256 seized, uint256 behind) public {
        _fillShort(bound(seized, Math.max(SEIZE / 100, Units.fromCoreSize(1, SZ_DEC)), SEIZE));
        _acknowledge(uint64(vm.getBlockTimestamp() - bound(behind, 0, gateway.maxStateAge())));
        _afterOrderDelay();
        if (gateway.settled()) _syncByAnyone();

        _post(gateway.executedNonce());
        _syncByAnyone();
        _assertHedgedByOneOrder();
    }

    /// A true retry still works: when HyperCore filled nothing, the acknowledgement in the same second says so. Only a
    /// short within `maxUnhedged` isn't sent again: the vault may go without that much.
    function test_rejectedOrder_isSentAgain() public {
        _fillShort(SEIZE);
        core.forcePosition(hedge, 0, 0); // as if HyperCore had turned the order down
        HyperCoreGateway.Snapshot memory s = _snapshot(1);
        vm.prank(relayer);
        gateway.relay(s);

        _afterOrderDelay();
        _syncByAnyone();
        (int64 pending, uint8 tries) = _pending();
        if (_abs(short) <= risk.get().maxUnhedged) {
            assertEq(pending, 0, "small enough to go without");
            assertEq(vault.confirmedShort(), 0, "and the vault knows it has no short");
            return;
        }
        assertEq(pending, short, "the whole short is on its way again");
        assertEq(tries, 2);

        _relay();
        _afterOrderDelay();
        _syncByAnyone();
        assertEq(core.szi(hedge), short);
        assertEq(vault.confirmedShort(), short);
    }

    // ─── the tie goes to an acknowledgement, and only to that ─────────────

    /// The DON's view of the same second, from before the fill, can't undo what the relayer's settled.
    function test_donReportInTheSameSecond_doesNotReplaceTheAck() public {
        _fillShort(SEIZE);
        HyperCoreGateway.Snapshot memory don = gateway.lastSnapshot(); // no position yet
        _acknowledge(uint64(vm.getBlockTimestamp()));

        vm.expectEmit(address(gateway));
        emit HyperCoreGateway.SnapshotIgnored(creForwarder, don.observedAt, don.observedAt);
        vm.prank(creForwarder);
        gateway.onReport("", abi.encode(don));
        assertEq(gateway.lastSnapshot().szi, short);
        assertTrue(gateway.settled());
    }

    /// The DON never vouches for an order, so its report doesn't win a tie by claiming to.
    function test_donReportInTheSameSecond_cannotClaimAnAck() public {
        _fillShort(SEIZE);
        HyperCoreGateway.Snapshot memory don = _snapshot(1);
        vm.prank(creForwarder);
        gateway.onReport("", abi.encode(don));
        assertEq(gateway.lastSnapshot().szi, 0, "the heartbeat stays");
        assertEq(gateway.executedNonce(), 0);
        assertFalse(gateway.settled());
    }

    /// Repeating an acknowledgement is a heartbeat: it replaces nothing in its own second.
    function test_repeatedAckInTheSameSecond_isIgnored() public {
        _fillShort(SEIZE);
        _acknowledge(uint64(vm.getBlockTimestamp()));
        HyperCoreGateway.Snapshot memory again = _snapshot(1);
        again.szi = 0;
        vm.prank(relayer);
        gateway.relay(again);
        assertEq(gateway.lastSnapshot().szi, short);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Liquidate, and let HyperCore fill the short in the second of the last heartbeat. Not acknowledged yet.
    function _fillShort(uint256 seized) internal {
        _liquidate(seized);
        _place(gateway.actionCount());
        core.processBlock();
        short = -_coreUnits(seized);
        assertLt(short, 0, "there is something to hedge");
        assertEq(core.szi(hedge), short, "HyperCore filled the short");
        assertEq(gateway.lastSnapshot().observedAt, vm.getBlockTimestamp(), "in the second of the last snapshot");
    }

    /// @dev Until `syncHedge` may run. No heartbeat on the way, unless the delay is longer than a snapshot lives.
    function _afterOrderDelay() internal {
        _nextBlock(risk.get().orderDelaySec);
        if (!gateway.fresh()) _post(gateway.executedNonce());
    }

    function _syncByAnyone() internal {
        vm.prank(anyone);
        vault.syncHedge();
    }

    function _assertHedgedByOneOrder() internal view {
        (int64 pending,) = _pending();
        assertEq(pending, 0, "confirmed");
        assertEq(vault.confirmedShort(), short);
        assertEq(gateway.actionCount(), 1, "and the short was sent once");
    }

    /// @dev The relayer reads the account back, filled short and all, at `observedAt` and acknowledges the order.
    function _acknowledge(uint64 observedAt) internal {
        HyperCoreGateway.Snapshot memory s = _snapshot(gateway.actionCount());
        s.observedAt = observedAt;
        assertEq(s.szi, short, "the relayer saw the short");
        vm.prank(relayer);
        gateway.relay(s);
    }
}
