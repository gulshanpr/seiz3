// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {VestingLib} from "../../src/libs/VestingLib.sol";

contract VestingLibTest is Test {
    using VestingLib for VestingLib.Schedule;

    uint256 internal constant PERIOD = 1 days;
    uint256 internal constant MAX_GAIN = 1e18; // a trillion USDC

    VestingLib.Schedule internal s;
    VestingLib.Schedule internal untouched; // the same gain without the loss, to compare with

    function setUp() public {
        vm.warp(1_760_000_000);
    }

    // ─── one gain ─────────────────────────────────────────────────────────

    function test_locked_fallsLinearly() public {
        assertEq(s.locked(), 0, "nothing to release yet");
        s.add(1000e6, PERIOD);
        assertEq(s.locked(), 1000e6, "nothing released in the block of the gain");
        skip(PERIOD / 4);
        assertEq(s.locked(), 750e6);
        skip(PERIOD / 4);
        assertEq(s.locked(), 500e6);
        skip(PERIOD / 2 - 1);
        assertGt(s.locked(), 0);
        skip(1);
        assertEq(s.locked(), 0, "all of it after the period");
    }

    // ─── a gain on top of a locked one ────────────────────────────────────

    function test_add_weighsTheTimeLeftByAmount() public {
        s.add(1000e6, PERIOD);
        skip(PERIOD / 2); // 500 left, for half a period
        (uint256 total, uint256 end) = s.add(1500e6, PERIOD);
        assertEq(total, 2000e6);
        assertEq(end, vm.getBlockTimestamp() + PERIOD * 7 / 8, "(500 * 1/2 + 1500 * 1) / 2000");
    }

    function test_add_zeroGainChangesNothing() public {
        s.add(0, PERIOD); // no division by zero on an empty schedule
        assertEq(s.locked(), 0);

        (, uint256 end) = s.add(1000e6, PERIOD);
        skip(PERIOD / 4);
        (uint256 total, uint256 endAfter) = s.add(0, PERIOD);
        assertEq(total, 750e6);
        assertEq(endAfter, end);
    }

    function testFuzz_add_keepsWhatIsLockedAndBoundsTheEnd(uint256 first, uint256 second, uint256 waited) public {
        first = bound(first, 1, MAX_GAIN);
        second = bound(second, 1, MAX_GAIN);
        (, uint256 endBefore) = s.add(first, PERIOD);
        skip(bound(waited, 0, 2 * PERIOD));
        uint256 left = s.locked();

        (uint256 total, uint256 end) = s.add(second, PERIOD);
        assertEq(total, left + second);
        assertEq(s.locked(), total, "merging releases nothing");
        assertLe(end, vm.getBlockTimestamp() + PERIOD, "never further away than a period");
        if (left != 0) assertGe(end, endBefore, "what was locked isn't out any sooner");
    }

    /// Whoever adds a gain can't speed up the release: the merged schedule never pays out faster than the two would
    /// side by side.
    function testFuzz_add_neverReleasesFasterThanSideBySide(uint256 first, uint256 second, uint256 waited) public {
        first = bound(first, 1, MAX_GAIN);
        second = bound(second, 1, MAX_GAIN);
        waited = bound(waited, 0, PERIOD - 1);
        s.add(first, PERIOD);
        skip(waited);
        uint256 left = s.locked();
        uint256 timeLeft = PERIOD - waited;

        (uint256 total, uint256 end) = s.add(second, PERIOD);
        // total / run <= left / timeLeft + second / PERIOD, cross-multiplied; `add` rounds `run` down to a second
        uint256 run = end - vm.getBlockTimestamp() + 1;
        assertLe(total * timeLeft * PERIOD, (left * PERIOD + second * timeLeft) * run);
    }

    /// Nor hold the gain back: dust doesn't move the end by a second.
    function testFuzz_add_dustDoesNotMoveTheEnd(uint256 gain, uint256 dust, uint256 waited) public {
        (, uint256 end) = s.add(bound(gain, PERIOD, MAX_GAIN), PERIOD);
        skip(bound(waited, 0, PERIOD - 1));
        dust = bound(dust, 0, s.locked() / PERIOD);
        (, uint256 endAfter) = s.add(dust, PERIOD);
        assertEq(endAfter, end);
    }

    function testFuzz_add_everythingIsOutAPeriodAfterTheLastGain(uint256[8] memory gains, uint256[8] memory waits)
        public
    {
        uint256 sum;
        for (uint256 i; i < gains.length; ++i) {
            uint256 gain = bound(gains[i], 0, MAX_GAIN);
            s.add(gain, PERIOD);
            sum += gain;
            assertLe(s.locked(), sum, "never more than was put in");
            skip(bound(waits[i], 0, PERIOD));
        }
        skip(PERIOD);
        assertEq(s.locked(), 0);
    }

    // ─── a loss ───────────────────────────────────────────────────────────

    function test_absorb_takesTheLossAndKeepsTheEnd() public {
        s.add(1000e6, PERIOD);
        skip(PERIOD / 4); // 750 left
        assertEq(s.absorb(150e6), 600e6);
        assertEq(s.locked(), 600e6);
        skip(PERIOD / 4);
        assertEq(s.locked(), 400e6, "what is left goes out evenly until the same end");
        skip(PERIOD / 2);
        assertEq(s.locked(), 0);
    }

    function test_absorb_moreThanIsLockedLeavesNothing() public {
        assertEq(s.absorb(1e6), 0, "nothing was locked");

        s.add(1000e6, PERIOD);
        skip(PERIOD / 2);
        assertEq(s.absorb(501e6), 0);
        assertEq(s.locked(), 0);

        (uint256 total, uint256 end) = s.add(100e6, PERIOD);
        assertEq(total, 100e6, "the next gain doesn't pay for an old loss");
        assertEq(end, vm.getBlockTimestamp() + PERIOD);
    }

    function test_absorb_afterTheEnd() public {
        s.add(1000e6, PERIOD);
        skip(2 * PERIOD);
        assertEq(s.absorb(1e6), 0);
        assertEq(s.locked(), 0);
        skip(PERIOD);
        assertEq(s.locked(), 0);
    }

    /// A loss is worth exactly itself: it releases nothing, now or later, that wasn't due anyway.
    function testFuzz_absorb_takesExactlyTheLoss(uint256 gain, uint256 loss, uint256 waited, uint256 later) public {
        gain = bound(gain, 1, MAX_GAIN);
        s.add(gain, PERIOD);
        untouched.add(gain, PERIOD);
        skip(bound(waited, 0, 2 * PERIOD));
        uint256 before = s.locked();
        loss = bound(loss, 0, MAX_GAIN);

        uint256 left = s.absorb(loss);
        assertEq(left, before > loss ? before - loss : 0);
        assertEq(s.locked(), left);

        skip(bound(later, 0, PERIOD));
        assertLe(left - s.locked(), before - untouched.locked() + 1, "never released faster than without the loss");
        if (untouched.locked() == 0) assertEq(s.locked(), 0, "nor held back past the end");
    }
}
