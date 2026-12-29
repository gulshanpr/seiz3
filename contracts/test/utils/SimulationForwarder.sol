// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IReceiver} from "../../src/cre/IReceiver.sol";
import {CreReport, IKeystoneForwarder} from "./CreReport.sol";

/// @notice Chainlink's CRE simulation forwarder (`MockKeystoneForwarder 1.0.0`, on Base Sepolia at
///         0x82300bd7c3958625581cc2F77bC6464dcEcDF3e5), as far as these tests need it. `cre workflow simulate
///         --broadcast` writes through it, so `report` checks no signature and no DON: anyone who calls it gets their
///         report to the receiver, with the forwarder as `msg.sender`. A receiver that reverts does not revert the
///         call; the result is only logged. test/fork/SimulationForwarderFork.t.sol shows the real one doing the same.
/// @dev Not modelled: the real one's transmission bookkeeping, which stops one delivered report id being sent twice.
contract SimulationForwarder is IKeystoneForwarder {
    event ReportProcessed(
        address indexed receiver, bytes32 indexed workflowExecutionId, bytes2 indexed reportId, bool result
    );

    function report(address receiver, bytes calldata rawReport, bytes calldata, bytes[] calldata) external {
        bytes calldata metadata = rawReport[CreReport.HEADER_LENGTH:CreReport.METADATA_END];
        bytes calldata payload = rawReport[CreReport.METADATA_END:];
        (bool delivered,) = receiver.call(abi.encodeCall(IReceiver.onReport, (metadata, payload)));
        emit ReportProcessed(receiver, bytes32(rawReport[1:33]), bytes2(metadata[62:64]), delivered);
    }
}
