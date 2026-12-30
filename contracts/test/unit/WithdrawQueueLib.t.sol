// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {WithdrawQueueLib} from "../../src/libs/WithdrawQueueLib.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";

contract WithdrawQueueLibTest is Test {
    using WithdrawQueueLib for WithdrawQueueLib.Queue;

    uint256 internal constant MAX_SHARES = 1e30; // a million billion USDC

    WithdrawQueueLib.Queue internal q;
    uint256 internal waiting; // the total the vault keeps
    HyperCoreGateway internal gateway = new HyperCoreGateway(address(this), address(1), address(this), 0, 0);

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    // ─── the order ────────────────────────────────────────────────────────

    function test_claim_paysInTheOrderOfTheRequests() public {
        _join(alice, 100);
        _join(bob, 100);
        _join(carol, 100);

        assertEq(_claim(carol, 200), 0);
        assertEq(_claim(bob, 150), 50, "past alice's 100");
        assertEq(_claim(bob, 100), 0, "the 100 that are left are hers");
        assertEq(_claim(alice, 100), 100);
        assertEq(_claim(carol, 50), 0);
        assertEq(_claim(carol, 60), 10);
        assertEq(_claim(bob, 50), 50);
        assertEq(_claim(carol, 1000), 90);
        assertEq(waiting, 0);
    }

    function test_claim_nothingQueued() public {
        assertEq(_claim(alice, 100), 0);
        _join(bob, 100);
        assertEq(_claim(alice, 1000), 0);
        assertEq(_claim(bob, 0), 0);
        assertEq(_claim(bob, 100), 100);
        assertEq(_claim(bob, 100), 0, "paid only once");
    }

    // ─── more than one request ────────────────────────────────────────────

    /// The two requests are one LP's, but not one stretch of the line: bob stands between them.
    function test_join_again_keepsBothPlaces() public {
        _join(alice, 100);
        _join(bob, 100);
        _join(alice, 50);

        assertEq(_claim(alice, 120), 100, "the first of them only");
        assertEq(_claim(alice, 100), 0, "bob is next");
        assertEq(_claim(alice, 130), 30);
        assertEq(_claim(bob, 100), 100);
        assertEq(_claim(alice, 20), 20);
        assertEq(waiting, 0);
    }

    function test_claim_isLimitedToAHundredRequests() public {
        for (uint256 i; i < 250; ++i) {
            _join(alice, 1);
        }
        assertEq(_claim(alice, 1000), 100);
        assertEq(_claim(alice, 1000), 100);
        assertEq(_claim(alice, 1000), 50);
        assertEq(waiting, 0);
    }

    // ─── money that is gone again before it is claimed ────────────────────

    /// 300 reached all three; carol claimed, and then only 100 was left. Bob could have claimed then and may still do
    /// it now, before alice. He gets nothing he couldn't have had, and it takes both to leave their money unclaimed.
    function test_claim_afterTheMoneyShrank() public {
        _join(alice, 100);
        _join(bob, 100);
        _join(carol, 100);
        assertEq(_claim(carol, 300), 100);

        assertEq(_claim(bob, 60), 60, "never more than there is");
        assertEq(_claim(alice, 0), 0);
        assertEq(_claim(alice, 100), 100, "and alice keeps her place for what comes next");
        assertEq(_claim(bob, 40), 40);
    }

    /// 300 reached both of alice's requests, but only 150 is left for the two together.
    function test_claim_afterTheMoneyShrank_requestsShareWhatIsLeft() public {
        _join(alice, 100);
        _join(alice, 100);
        _join(bob, 100);
        assertEq(_claim(bob, 300), 100);

        assertEq(_claim(alice, 150), 150);
        assertEq(_claim(alice, 50), 50);
        assertEq(waiting, 0);
    }

    // ─── any order of joins and claims ────────────────────────────────────

    /// With money that only ever goes to the LPs who claim, everyone gets exactly what is left after those in front.
    function testFuzz_claim_paysWhatThoseInFrontLeave(uint256[24] memory steps) public {
        address[3] memory lps = [alice, bob, carol];
        address[24] memory who; // the same line, written out: request i belongs to who[i] …
        uint256[24] memory left; // … and still has left[i] to come
        uint256 money;
        for (uint256 i; i < steps.length; ++i) {
            address lp = lps[steps[i] % 3];
            uint256 amount = bound(steps[i] >> 8, 1, MAX_SHARES);
            if (steps[i] % 2 == 0) {
                _join(lp, amount);
                (who[i], left[i]) = (lp, amount);
                continue;
            }
            money += amount;
            uint256 expected;
            uint256 rest = money;
            for (uint256 j; j < i; ++j) {
                uint256 part = Math.min(left[j], rest);
                rest -= part;
                if (who[j] != lp) continue;
                left[j] -= part;
                expected += part;
            }
            assertEq(_claim(lp, money), expected);
            money -= expected;
        }

        // with enough for everybody, everybody is paid in full
        _claim(carol, waiting);
        _claim(alice, waiting);
        _claim(bob, waiting);
        assertEq(waiting, 0);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _join(address lp, uint256 shares) internal {
        q.join(lp, shares, WithdrawQueueLib.PRICE_UNIT, gateway);
        waiting += shares;
    }

    function _claim(address lp, uint256 funded) internal returns (uint256 paid) {
        uint256 assets;
        (paid, assets) = q.claim(lp, waiting, funded, WithdrawQueueLib.PRICE_UNIT, HyperCoreGateway(address(0)));
        assertLe(paid, funded);
        assertEq(assets, paid, "at a price of one");
        waiting -= paid;
    }
}
