// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {HedgeLib} from "../../src/libs/HedgeLib.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 25: an order's id (`cloid`) is made from the hedge cycle and `tries`, a `uint8` that stays at
///         its maximum. So every attempt past the 255th carried the id of the one before it. The relayer never places
///         an id twice: it acknowledged those orders without sending them. Once HyperCore had rejected that many, the
///         vault never got its hedge, even with HyperCore taking orders again. Now each of those attempts takes its id
///         from a new cycle, and `tries` stays where it is.
/// @dev How long HyperCore rejects orders is fuzzed around the counter's maximum. The two tests at the top failed
///      before the fix.
contract SaturatedRetriesTest is RemoteBase {
    uint256 internal constant MAX_TRIES = type(uint8).max;

    address internal stranger = makeAddr("stranger");
    address internal borrower2 = makeAddr("borrower2");

    mapping(uint128 cloid => bool) internal known; // to HyperCore, whether it filled the order or rejected it
    uint256 internal skipped; // orders the relayer didn't place because their id was

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        RiskParams.Params memory p = risk.get();
        p.maxUnhedged = 1; // the least there is, so the vault wants a short for any stock it buys
        _setRisk(p);
    }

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
        uint64 over = _abs(_coreUnits(SEIZE)); // the short is twice what the stock needs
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

    // ─── order ids ────────────────────────────────────────────────────────

    /// @dev Up to the maximum the retries share one cycle, as before. Past it every order has a cycle of its own.
    function test_syncHedge_everyRetryHasItsOwnId() public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        bytes32 cycle = vault.hedgeId();
        for (uint256 attempt = 1; attempt <= 2 * MAX_TRIES; ++attempt) {
            (int64 delta, uint8 tries) = _pending();
            assertEq(delta, -_coreUnits(SEIZE));
            assertEq(tries, attempt < MAX_TRIES ? attempt : MAX_TRIES);
            if (attempt <= MAX_TRIES) assertEq(vault.hedgeId(), cycle);

            uint128 cloid = gateway.orders(gateway.actionCount()).cloid;
            assertEq(cloid, HedgeLib.makeCloid(vault.hedgeId(), tries));
            assertFalse(known[cloid], "a new id");
            _rejected(1);
        }
        assertEq(skipped, 0);
    }

    /// @dev Once the hedge is in place the count starts over, with ids that HyperCore hasn't seen either.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_syncHedge_startsOverOnceHedged(uint256 rejections) public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        _rejected(bound(rejections, 0, 2 * MAX_TRIES));
        _relayOnce();
        _syncAs(stranger);

        core.forcePosition(hedge, 0, 0); // HyperCore closes the short, and the next sync finds that
        _post(gateway.executedNonce());
        _syncAs(stranger);
        (int64 delta, uint8 tries) = _pending();
        assertEq(delta, -_coreUnits(SEIZE));
        assertEq(tries, 1);
        _relayOnce();
        _syncAs(stranger);
        assertEq(core.szi(hedge), delta);
        assertEq(skipped, 0);
    }

    // ─── the vault still knows that HyperCore isn't filling its order ─────

    /// @dev `unpause` clears the pause but not the order. If the count started over at 1 for the sake of a new id, the
    ///      vault would take the order for one that is just on its way, and buy more stock on top of what has no short.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_liquidate_waitsHoweverOftenTheShortWasRejected(uint256 extra) public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        _rejected(MAX_TRIES);
        for (uint256 i; i <= bound(extra, 0, MAX_TRIES); ++i) {
            vm.prank(owner);
            vault.unpause();
            assertEq(uint8(vault.hedgeState()), uint8(ISeiz3Vault.HedgeState.Retrying));
            vm.prank(keeper);
            vm.expectRevert(ISeiz3Vault.HedgePending.selector);
            vault.liquidate(market, borrower2, SEIZE);
            _rejected(1);
        }

        _relayOnce();
        _syncAs(stranger);
        vm.prank(keeper);
        vault.liquidate(market, borrower2, SEIZE);
        assertEq(vault.inventory(), 2 * SEIZE, "as soon as the short is there");
    }

    /// @dev And one more rejection pauses it again, whatever `maxTries` is.
    /// forge-config: default.fuzz.runs = 16
    function testFuzz_syncHedge_pausesAgainAtTheNextRejection(uint256 rejections, uint8 maxTries) public {
        RiskParams.Params memory p = risk.get();
        p.maxTries = uint8(bound(maxTries, 1, MAX_TRIES));
        _setRisk(p);
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        _rejected(bound(rejections, MAX_TRIES, 2 * MAX_TRIES));
        assertEq(vault.pauseFlags(), vault.PAUSE_HEDGE());

        vm.prank(owner);
        vault.unpause();
        _rejected(1);
        assertEq(vault.pauseFlags(), vault.PAUSE_HEDGE());
        assertEq(vault.maxDeposit(stranger), 0, "deposits stay closed");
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

    /// @dev `_relay`, with the check both of the relayer's backends make before they place an order: an id HyperCore
    ///      has seen is a `duplicate`. It is acknowledged and not sent again, so a restart can't fill an order twice.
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
