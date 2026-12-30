// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 26 (.solidity-auditor/runs/20261223-030250/full-report.md): the share price is as old as the
///         gateway's last snapshot, and HyperCore is public. An LP who sees a loss there leaves at the price from before
///         it, and the LPs who stay pay its part.
contract ExitBeforeLossTest is RemoteBase {
    uint256 internal constant LOWER_PX = CRASH_PX * 9 / 10;

    address internal watcher = makeAddr("watcher"); // an LP like the other one, but it reads HyperCore

    function setUp() public override {
        super.setUp();
        _deposit(watcher, LP_DEPOSIT);
    }

    /// The stock is bought and its short isn't on HyperCore yet when the price falls again.
    function test_priceFallsBeforeTheShort_theWatcherLeavesAtTheOldPrice() public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        core.setPx(_raw(LOWER_PX)); // on HyperCore, not yet in the gateway

        uint256 out = _leave(watcher);
        uint256 locked = vault.lockedGain();
        _relay();

        uint256 loss = Units.value(SEIZE, CRASH_PX - LOWER_PX);
        assertApproxEqAbs(out, LP_DEPOSIT, 2, "the watcher loses nothing");
        uint256 vested = locked - vault.lockedGain(); // of the liquidation's gain, in these few seconds
        assertApproxEqAbs(_worth(lp), LP_DEPOSIT - loss + vested, 2, "the other LP pays both halves");
    }

    /// What it costs to open the short is known before it shows: the order is public, and it fills under the oracle price.
    function test_costOfTheShort_theWatcherLeavesBeforeItShows() public {
        core.setFeeBps(30);
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);

        uint256 out = _leave(watcher);
        uint256 locked = vault.lockedGain();
        _relay();

        uint256 cost = CORE_MARGIN - core.accountValue(hedge);
        assertGt(cost, 0);
        assertApproxEqAbs(out, LP_DEPOSIT, 2, "the watcher loses nothing");
        uint256 vested = locked - vault.lockedGain();
        assertApproxEqAbs(_worth(lp), LP_DEPOSIT - cost + vested, 2, "the other LP pays both halves");
    }

    /// @dev Everything `who` has, at once.
    function _leave(address who) internal returns (uint256 out) {
        uint256 shares = vault.balanceOf(who);
        vm.prank(who);
        out = vault.redeem(shares, who, who);
    }
}
