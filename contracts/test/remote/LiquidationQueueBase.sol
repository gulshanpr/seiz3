// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice What the tests for audit finding 16 share: a vault that holds stock, a second borrower to liquidate, and any
///         amount of idle USDC without moving the share price.
abstract contract LiquidationQueueBase is RemoteBase {
    address internal risky = makeAddr("risky"); // stays liquidatable however much of it these tests liquidate
    address internal anyone = makeAddr("anyone");

    function setUp() public virtual override {
        super.setUp();
        _openRisky();
        _takeAndHedge();
    }

    /// @dev Large next to what the tests seize, or a mild crash would leave it healthy after the first liquidation.
    function _openRisky() internal {
        uint256 collateral = 10 * risk.get().maxLiquidation * 1e18 / START_PX + 100 * SEIZE;
        uint256 supply = Units.value(collateral, START_PX);
        usdc.mint(lender, supply);
        vm.prank(lender);
        morpho.supply(market, supply, 0, lender, "");
        _openBorrower(risky, collateral, 7600);
    }

    function _liquidateRisky(uint256 seized) internal {
        vm.prank(anyone);
        vault.liquidate(market, risky, seized);
    }

    /// @dev The most stock one liquidation may take at `px`.
    function _largest(uint256 px) internal view returns (uint256) {
        return risk.get().maxLiquidation * 1e18 / px;
    }

    /// @dev What the vault would pay for `seized` if it had plenty: tried, then undone. 0 if it wouldn't take it then
    ///      either.
    function _cost(uint256 seized) internal returns (uint256 cost) {
        uint256 snapshot = vm.snapshotState();
        usdc.mint(address(vault), 1000 * LP_DEPOSIT);
        uint256 before = _idle();
        vm.prank(anyone);
        try vault.liquidate(market, risky, seized) {
            cost = before - _idle();
        } catch {}
        vm.revertToState(snapshot);
    }

    /// @dev Move value between the vault and what the hedge has earned on HyperCore. The share price stays.
    function _setIdle(uint256 idle) internal {
        core.forceDexBalance(hedge, uint64(core.dexBalance(hedge, DEX) + _idle() - idle));
        deal(address(usdc), address(vault), idle);
        _post(gateway.executedNonce());
    }

    function _idle() internal view returns (uint256) {
        return usdc.balanceOf(address(vault));
    }

    /// @dev What a liquidation has to leave: the reserve and what the queued shares are worth, worked out from the share
    ///      price and rounded up.
    function _kept() internal view returns (uint256) {
        return risk.get().withdrawReserve
            + Math.mulDiv(vault.queuedShares(), vault.totalAssets() + 1, vault.totalSupply() + 1e6, Math.Rounding.Ceil);
    }
}
