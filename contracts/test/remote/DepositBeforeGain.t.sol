// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 26 the other way round (not in the report): until an order the vault has sent shows in the gateway,
///         the stock and the short don't match, and the share price is from before whatever the price did since. Somebody
///         who saw a gain on HyperCore could deposit at that price: in the first two cases here, with ten times what the LP
///         has, it took over 90% of a gain the LP had carried the risk for. Now deposits are closed until the order shows.
contract DepositBeforeGainTest is RemoteBase {
    uint256 internal constant HIGHER_PX = CRASH_PX * 21 / 20 / 10 ** SZ_DEC * 10 ** SZ_DEC; // on HyperCore's price grid
    uint256 internal constant LOWER_PX = CRASH_PX * 19 / 20 / 10 ** SZ_DEC * 10 ** SZ_DEC;
    uint256 internal constant STAKE = 10 * LP_DEPOSIT;
    uint256 internal constant ROUNDING = 3; // in millionths of a USDC

    address internal watcher = makeAddr("watcher"); // has no shares yet, but reads HyperCore

    // ─── the gain stays with the LPs who carried the risk ─────────────────

    /// The stock is bought and its short isn't on HyperCore yet when the price rises.
    function test_priceRisesBeforeTheShort_theGainIsTheLps() public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        core.setPx(_raw(HIGHER_PX)); // on HyperCore, not yet in the gateway

        _comesForNothing(Units.value(SEIZE, HIGHER_PX - CRASH_PX));
    }

    /// The stock is sold and its short isn't bought back yet when the price falls.
    function test_priceFallsBeforeTheBuyBack_theGainIsTheLps() public {
        _takeAndHedge();
        _wait(vault.GAIN_VESTING());
        _alignPool(CRASH_PX);
        uint256 stock = vault.inventory();
        vault.unwindStep();
        core.setPx(_raw(LOWER_PX));

        _comesForNothing(Units.value(stock - vault.inventory(), CRASH_PX - LOWER_PX));
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Wants to deposit `STAKE` before the vault has seen `gain`, and does as soon as it can.
    function _comesForNothing(uint256 gain) internal {
        uint256 worth = _worth(lp);
        uint256 locked = vault.lockedGain();
        _expectClosed();
        _relay();
        _expectClosed(); // the vault learns of the fill with the next sync
        _sync();
        _deposit(watcher, STAKE);

        assertApproxEqAbs(_worth(watcher), STAKE, ROUNDING, "worth what it paid");
        uint256 vested = locked - vault.lockedGain(); // of the gains from trades, in these few seconds
        assertApproxEqAbs(_worth(lp), worth + gain + vested, ROUNDING, "all of the gain");
    }

    /// @dev `max…` says so (ERC-4626), and both ways in refuse.
    function _expectClosed() internal {
        assertEq(vault.maxDeposit(watcher), 0);
        assertEq(vault.maxMint(watcher), 0);
        vm.startPrank(watcher);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxDeposit.selector, watcher, 1, 0));
        vault.deposit(1, watcher);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxMint.selector, watcher, 1, 0));
        vault.mint(1, watcher);
        vm.stopPrank();
    }
}
