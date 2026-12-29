// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 10 (.solidity-auditor/runs/20261223-030250/full-report.md): the gateway counts an
///         acknowledgement even when it drops the snapshot that carries it, and then calls the orders settled on the
///         snapshot it kept. When that one is from before the order, `syncHedge` finds no short and sends it again.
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

    function test_ackInTheSameSecond_sendsTheShortTwice() public {
        _acknowledge(uint64(vm.getBlockTimestamp()));
        _assertShortSentTwice();
    }

    /// The same when HyperCore's clock reads a second less than it did for the last snapshot.
    function test_ackFromAClockBehind_sendsTheShortTwice() public {
        _acknowledge(uint64(vm.getBlockTimestamp()) - 1);
        _assertShortSentTwice();
    }

    function _assertShortSentTwice() internal {
        assertTrue(gateway.settled(), "the gateway says its position shows the fill");
        assertEq(gateway.position(address(vault), PERP_INDEX).szi, 0, "but it is the one from before the order");

        _nextBlock(risk.get().orderDelaySec);
        vm.prank(anyone);
        vault.syncHedge();
        assertEq(gateway.actionCount(), 2, "a second order for a short that is already there");

        _relay();
        assertEq(vault.inventory(), SEIZE);
        assertEq(core.szi(hedge), 2 * SHORT, "twice the stock is short: the LPs now bet 40 NVDA against the price");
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
