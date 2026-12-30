// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {WithdrawQueueLib} from "../../src/libs/WithdrawQueueLib.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";

/// @notice What a claim pays, and which requests it pays (audit finding 26). The order of the line is in
///         `WithdrawQueueLib.t.sol`.
contract WithdrawQueuePriceTest is Test {
    using WithdrawQueueLib for WithdrawQueueLib.Queue;

    uint256 internal constant UNIT = WithdrawQueueLib.PRICE_UNIT;
    uint256 internal constant MAX_SHARES = 1e30; // a million billion USDC
    HyperCoreGateway internal constant NO_WAIT = HyperCoreGateway(address(0));

    WithdrawQueueLib.Queue internal q;
    HyperCoreGateway internal gateway;
    address internal alice = makeAddr("alice");

    function setUp() public {
        vm.warp(1_760_000_000);
        gateway = new HyperCoreGateway(address(this), address(1), address(this), 0, 0); // this test is its relayer
        gateway.setAccount(address(this)); // and its vault
    }

    // ─── the price ────────────────────────────────────────────────────────

    function test_claim_paysTheLowerOfTheTwoPrices() public {
        q.join(alice, 100, 3 * UNIT, gateway);
        q.join(alice, 100, 5 * UNIT, gateway);
        (uint256 paid, uint256 assets) = q.claim(alice, 200, 200, 4 * UNIT, NO_WAIT);
        assertEq(paid, 200);
        assertEq(assets, 100 * 3 + 100 * 4);
    }

    /// Paid in any number of parts, each request goes by its own price, and never for more than its shares are worth now.
    function testFuzz_claim_paysEveryPartAtItsOwnPrice(uint256[8] memory shares, uint256[8] memory prices, uint256 cut)
        public
    {
        uint256 waiting;
        for (uint256 i; i < shares.length; ++i) {
            shares[i] = bound(shares[i], 1, MAX_SHARES);
            prices[i] = bound(prices[i], 1, UNIT);
            q.join(alice, shares[i], prices[i], gateway);
            waiting += shares[i];
        }
        uint256 now_ = bound(uint256(keccak256(abi.encode(prices))), 1, UNIT);
        cut = bound(cut, 0, waiting);

        (uint256 paid, uint256 assets) = q.claim(alice, waiting, cut, now_, NO_WAIT);
        assertEq(paid, cut);
        assertLe(assets, Math.mulDiv(paid, now_, UNIT), "never more than they are worth now");
        uint256 rest;
        (paid, rest) = q.claim(alice, waiting - cut, waiting, now_, NO_WAIT);
        assertEq(paid, waiting - cut);

        uint256 due;
        for (uint256 i; i < shares.length; ++i) {
            due += shares[i] * Math.min(prices[i], now_);
        }
        assertLe(assets + rest, due / UNIT);
        assertGe(assets + rest + 1, due / UNIT, "one rounding for the second claim");
    }

    // ─── the wait ─────────────────────────────────────────────────────────

    /// The first request that has to wait ends the claim. What is behind it is younger, so it has to wait as well.
    function test_claim_stopsAtTheFirstRequestTheSnapshotMisses() public {
        q.join(alice, 100, UNIT, gateway);
        _snapshot(1);
        q.join(alice, 10, UNIT, gateway); // in the second of the snapshot
        skip(5);
        q.join(alice, 1, UNIT, gateway);

        assertEq(_claim(111), 100);
        assertEq(_claim(11), 0);
        _snapshot(1);
        assertEq(_claim(11), 11);
    }

    /// Any request and any snapshot: it shows the request's moment if it is from a later second, and from after HyperCore
    /// had been sent every order the vault had made by then.
    function testFuzz_shows_goesByTimeAndOrders(uint8 before, uint8 later, uint8 acknowledged, uint8 age) public {
        for (uint256 i; i < before; ++i) {
            _order();
        }
        uint64 askedAt = uint64(vm.getBlockTimestamp()); // the compiler may read `block.timestamp` again after a warp
        uint64 orders = gateway.actionCount();
        for (uint256 i; i < later; ++i) {
            _order();
        }
        acknowledged = uint8(bound(acknowledged, 0, uint256(before) + later > 255 ? 255 : uint256(before) + later));
        uint64 observedAt = askedAt + 128 - age;
        vm.warp(askedAt + 128);
        _post(observedAt, acknowledged);

        assertEq(gateway.shows(askedAt, orders), observedAt > askedAt && acknowledged >= orders);
    }

    function test_shows_nothingBeforeTheFirstSnapshot() public view {
        assertFalse(gateway.shows(0, 0));
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _claim(uint256 waiting) internal returns (uint256 paid) {
        (paid,) = q.claim(alice, waiting, waiting, UNIT, gateway);
    }

    function _order() internal {
        gateway.placeOrder(0, false, 1, 1, false, 1);
    }

    function _snapshot(uint256 secs) internal {
        skip(secs);
        _post(uint64(vm.getBlockTimestamp()), gateway.actionCount());
    }

    function _post(uint64 observedAt, uint64 acknowledged) internal {
        HyperCoreGateway.Snapshot memory s;
        (s.observedAt, s.executedNonce) = (observedAt, acknowledged);
        gateway.relay(s);
    }
}
