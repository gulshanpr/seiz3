// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 09: `unwindStep` checks the hedge only as it stands before the sale. A short that is already
///         `maxUnhedged` over the stock passes, and the sale then adds up to `maxUnhedged` more.
/// @dev Each test starts with the vault Idle, 40 NVDA of stock, a short of 40 and the pool on the oracle price.
contract UnwindDriftTest is RemoteBase {
    int64 internal constant MAX = 2000; // maxUnhedged in Core size units: 2 NVDA

    function setUp() public override {
        super.setUp();
        _takeAndHedge();
        _alignPool(CRASH_PX);
        assertEq(risk.get().maxUnhedged, uint64(MAX));
    }

    // ─── proof of concept: these pass on the vulnerable contract ──────────

    /// @dev HyperCore rejects one buy-back (an IOC order that finds no ask). The sync accepts the 2 NVDA that leaves,
    ///      since it is within the limit, and the next step sells 2 more.
    function test_poc_twoUnwindsLeaveTheShortTwiceTheLimitOverTheStock() public {
        _unwind();
        core.setDropNext(1);
        _relay();
        _sync();
        assertEq(_overShort(), MAX, "at the limit, and the vault calls that hedged");
        (int64 delta,) = _pending();
        assertEq(delta, 0);

        _unwind();
        assertEq(vault.inventory(), SEIZE - 4e18, "the vault sold 2 more");
        assertEq(_overShort(), 2 * MAX, "twice the limit");
    }

    /// @dev One leftover is enough: any part of a buy-back that HyperCore doesn't fill comes on top of the next sale.
    function test_poc_aHalfFilledBuyBackComesOnTopOfTheNextSale() public {
        _unwind();
        core.setFillBps(5000);
        _relay();
        _sync();
        assertEq(_overShort(), MAX / 2);

        _unwind();
        assertEq(_overShort(), MAX + MAX / 2, "one and a half times the limit");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev One `unwindStep`, as soon as the cooldown allows it.
    function _unwind() internal {
        _wait(risk.cooldown());
        vm.prank(keeper);
        vault.unwindStep();
    }

    /// @dev How far HyperCore's short is over the vault's stock, in Core size units.
    function _overShort() internal view returns (int64) {
        return -core.szi(hedge) - _coreUnits(vault.inventory());
    }
}
