// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 25: `tries` is a `uint8` and stays at its maximum, and an order's id (`cloid`) is made from the
///         hedge cycle and `tries`. So every retry past the 255th carried the id of the one before it. The relayer never
///         places an id twice, so it acknowledged those orders without sending them: once HyperCore had rejected that many,
///         the vault never got its hedge, even with HyperCore taking orders again.
/// @dev How long HyperCore rejects orders is fuzzed around the counter's maximum. These tests failed before the fix.
contract SaturatedRetriesTest is RemoteBase {
    uint256 internal constant MAX_TRIES = type(uint8).max;

    address internal stranger = makeAddr("stranger");

    mapping(uint128 cloid => bool) internal known; // to HyperCore, whether it filled the order or rejected it
    uint256 internal skipped; // orders the relayer didn't place because their id was

    // ─── the reported bug ─────────────────────────────────────────────────

    /// @dev The liquidation's short is rejected for a long time, then HyperCore takes orders again.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_syncHedge_shortsTheStockAfterAnyNumberOfRejections(uint256 rejections) public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        _rejected(bound(rejections, MAX_TRIES, 2 * MAX_TRIES));

        _relayOnce();
        _syncAs(stranger);
        assertEq(core.szi(hedge), -_coreUnits(SEIZE), "the stock has its short");
        assertEq(skipped, 0, "every order reached HyperCore");
        assertEq(_pendingDelta(), 0);
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev The same for the buy-back after a sale: the short would stay over the stock.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_syncHedge_buysTheShortBackAfterAnyNumberOfRejections(uint256 rejections) public {
        _takeAndHedge();
        uint64 over = risk.get().maxUnhedged + 1;
        core.forcePosition(hedge, core.szi(hedge) - int64(over), core.entryNtl(hedge) + over * core.markPx());
        _post(gateway.executedNonce());
        _syncAs(stranger);
        assertEq(_pendingDelta(), int64(over));
        _rejected(bound(rejections, MAX_TRIES, 2 * MAX_TRIES));

        _relayOnce();
        _syncAs(stranger);
        assertEq(core.szi(hedge), -_coreUnits(SEIZE), "the short is the stock's again");
        assertEq(skipped, 0, "every order reached HyperCore");
        assertEq(_pendingDelta(), 0);
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev HyperCore rejects the order in flight and the retries after it, `n` in all. The next retry is on its way.
    function _rejected(uint256 n) internal {
        core.setDropNext(type(uint256).max);
        for (uint256 i; i < n; ++i) {
            _relayOnce();
            _syncAs(stranger);
        }
        core.setDropNext(0);
    }

    /// @dev `_relay`, with the check both of the relayer's backends make before they place an order: an id HyperCore has
    ///      seen is a `duplicate`. It is acknowledged and not sent again, so a restart can't fill an order twice.
    function _relayOnce() internal {
        uint64 n = gateway.actionCount();
        for (uint64 i = gateway.executedNonce() + 1; i <= n; ++i) {
            uint128 cloid = gateway.orders(i).cloid;
            if (known[cloid]) {
                ++skipped;
                continue;
            }
            known[cloid] = true;
            _place(i);
        }
        core.processBlock();
        _nextBlock(risk.get().orderDelaySec);
        _post(n);
    }

    function _syncAs(address who) internal {
        vm.prank(who);
        vault.syncHedge();
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }
}
