// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Chainlink's Keystone forwarder entry point, as both Base Sepolia forwarders expose it.
interface IKeystoneForwarder {
    function report(
        address receiver,
        bytes calldata rawReport,
        bytes calldata reportContext,
        bytes[] calldata signatures
    ) external;
}

/// @notice A raw CRE report, as a Keystone forwarder takes it in `report`: a 45-byte forwarder header, the 64 bytes of
///         metadata the receiver's `onReport` gets, then the report itself.
/// @dev The layout is the one the CRE CLI sent to the gateway through Base Sepolia's simulation forwarder on
///      2026-11-07 (tx 0x6bd09bb4386dcf3fbbd87ad5850a25e91785789d47ba047dfd691e7a34fbc0b9).
library CreReport {
    /// @dev version (1) · workflow execution id (32) · timestamp (4) · DON id (4) · DON config version (4)
    uint256 internal constant HEADER_LENGTH = 45;
    /// @dev + workflow id (32) · workflow name (10) · workflow owner (20) · report id (2)
    uint256 internal constant METADATA_END = 109;
    /// @dev The report id `encode` writes, which the forwarder logs in `ReportProcessed`.
    bytes2 internal constant REPORT_ID = 0x0001;

    /// @notice What the receiver's `onReport(metadata, report)` sees as the sender's workflow.
    struct Workflow {
        bytes32 id;
        bytes10 name;
        address owner;
    }

    function encode(bytes32 executionId, Workflow memory w, bytes memory report) internal pure returns (bytes memory) {
        return abi.encodePacked(
            uint8(1), executionId, uint32(100), uint32(1), uint32(1), w.id, w.name, w.owner, REPORT_ID, report
        );
    }
}
