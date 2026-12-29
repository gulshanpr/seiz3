// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @notice Releases gains linearly over time instead of all at once, so joining just before a gain and leaving just
///         after it earns nothing. One schedule holds every gain that is still locked.
library VestingLib {
    using SafeCast for uint256;

    struct Schedule {
        uint128 amount; // locked at `start`
        uint64 start; // when `amount` last changed
        uint64 end; // nothing is locked from here on
    }

    /// @notice What is still locked now, rounded down.
    function locked(Schedule storage s) internal view returns (uint256) {
        uint256 end = s.end;
        if (block.timestamp >= end) return 0;
        return uint256(s.amount) * (end - block.timestamp) / (end - s.start);
    }

    /// @notice Lock `gain` on top of what is still locked.
    /// @dev The schedule then runs for the average of the time left and `period`, weighted by amount, as in Yearn V3's
    ///      profit locking. Restarting the full period instead would let anyone hold back a large gain by adding dust
    ///      to it. The end never moves closer, and is never further than `period` from now.
    /// @return total everything locked now, `gain` included
    /// @return end when all of it is released
    function add(Schedule storage s, uint256 gain, uint256 period) internal returns (uint256 total, uint256 end) {
        uint256 left = locked(s);
        uint256 weighted = gain * period;
        if (left != 0) weighted += left * (s.end - block.timestamp);
        total = left + gain;
        end = block.timestamp + (total == 0 ? 0 : weighted / total);
        (s.amount, s.start, s.end) = (total.toUint128(), block.timestamp.toUint64(), end.toUint64());
    }

    /// @notice Take `loss` out of what is still locked, as far as that goes.
    /// @dev The end stays, so what is left is released more slowly, never faster.
    /// @return left what is still locked
    function absorb(Schedule storage s, uint256 loss) internal returns (uint256 left) {
        left = Math.saturatingSub(locked(s), loss);
        (s.amount, s.start) = (left.toUint128(), block.timestamp.toUint64());
    }
}
