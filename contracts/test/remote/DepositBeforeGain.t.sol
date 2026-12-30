// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 26 the other way round (not in the report): until an order the vault has sent shows in the gateway,
///         the stock and the short don't match, and the share price is from before whatever the price did since. Somebody
///         who sees a gain on HyperCore deposits at that price, and takes a part of the gain from the LPs who carried the
///         risk.
contract DepositBeforeGainTest is RemoteBase {
    uint256 internal constant HIGHER_PX = CRASH_PX * 21 / 20 / 10 ** SZ_DEC * 10 ** SZ_DEC; // on HyperCore's price grid
    uint256 internal constant LOWER_PX = CRASH_PX * 19 / 20 / 10 ** SZ_DEC * 10 ** SZ_DEC;
    uint256 internal constant STAKE = 10 * LP_DEPOSIT;
    uint256 internal constant ROUNDING = 3; // in millionths of a USDC

    address internal watcher = makeAddr("watcher"); // has no shares yet, but reads HyperCore

    /// The stock is bought and its short isn't on HyperCore yet when the price rises.
    function test_priceRisesBeforeTheShort_theNewDepositTakesItsPart() public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        core.setPx(_raw(HIGHER_PX)); // on HyperCore, not yet in the gateway

        _takesItsPartOf(Units.value(SEIZE, HIGHER_PX - CRASH_PX));
    }

    /// The stock is sold and its short isn't bought back yet when the price falls.
    function test_priceFallsBeforeTheBuyBack_theNewDepositTakesItsPart() public {
        _takeAndHedge();
        _wait(vault.GAIN_VESTING());
        _alignPool(CRASH_PX);
        uint256 stock = vault.inventory();
        vault.unwindStep();
        core.setPx(_raw(LOWER_PX));

        _takesItsPartOf(Units.value(stock - vault.inventory(), CRASH_PX - LOWER_PX));
    }

    /// @dev Deposits `STAKE` before the vault has seen `gain`, and compares both LPs once it has.
    function _takesItsPartOf(uint256 gain) internal {
        uint256 worth = _worth(lp);
        uint256 total = vault.totalAssets();
        _deposit(watcher, STAKE);
        _relay();

        uint256 part = gain * STAKE / (STAKE + total);
        assertGt(part, gain * 9 / 10, "most of it");
        assertGe(_worth(watcher) + ROUNDING, STAKE + part, "a gain on nothing it ever risked");
        assertLt(_worth(lp), worth + gain / 5, "the LP who did risk it keeps little");
    }
}
