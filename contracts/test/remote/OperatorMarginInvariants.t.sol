// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Units} from "../../src/libs/Units.sol";
import {SharePriceInvariantsTest} from "./SharePriceInvariants.t.sol";

/// @notice Audit finding 4 as a rule: whatever happens, the share price counts only what is on this chain and what the
///         operator owes it (`hedgeGain`), and once the operator has paid, the vault holds all it counts.
/// @dev Finding 3's runs, with the operator moving margin and paying the hedge's gain in between. Its rules still hold:
///      neither of the two may move the share price.
contract OperatorMarginInvariantsTest is SharePriceInvariantsTest {
    function setUp() public override {
        super.setUp();
        usdc.mint(owner, 1_000_000_000e6);
        vm.prank(owner);
        usdc.approve(address(vault), type(uint256).max);

        bytes4[] memory actions = new bytes4[](2);
        actions[0] = this.doMoveMargin.selector;
        actions[1] = this.doPayHedgeGain.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
    }

    /// @dev Up or down, down to what the hedge has earned: that is not the operator's to take.
    function doMoveMargin(uint64 margin) external {
        uint256 before = _worth(lp);
        vm.prank(owner);
        vault.startMarginMove();
        uint64 was = core.dexBalance(hedge, DEX);
        uint256 own = vault.coreMargin();
        core.forceDexBalance(hedge, uint64(bound(margin, was > own ? was - own : 0, 1_000_000e6)));
        _post(gateway.executedNonce());
        uint256 shown = _worth(lp); // what vested in that second is not the move's
        vm.prank(owner);
        vault.unpause();
        _compare(shown);
        if (vault.lockedGain() == 0) _compare(before);
    }

    function doPayHedgeGain(uint256 amount) external {
        uint256 before = _worth(lp);
        vm.prank(owner);
        vault.payHedgeGain(amount);
        _compare(before);
    }

    function invariant_theSharePriceCountsOnlyWhatIsHereOrOwed() public view {
        // a call that waited and then reverted leaves the time it waited behind, but not its snapshot
        if (!gateway.fresh()) return;
        assertLe(vault.totalAssets(), _here() + vault.hedgeGain());
    }

    /// @dev However a run ends: the operator pays, and nothing the LPs own is out of the vault's reach.
    function afterInvariant() public override {
        super.afterInvariant();
        if (vault.hedgeGain() != 0) {
            vm.prank(owner);
            vault.payHedgeGain(type(uint256).max);
        }
        assertEq(vault.hedgeGain(), 0);
        assertLe(vault.totalAssets(), _here());
    }

    /// @dev What the vault has on this chain.
    function _here() internal view returns (uint256) {
        return usdc.balanceOf(address(vault)) + Units.value(vault.inventory(), px);
    }
}
