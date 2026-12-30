// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Units} from "../../src/libs/Units.sol";
import {SharePriceInvariantsTest} from "./SharePriceInvariants.t.sol";

/// @notice Audit finding 23 as a rule: whatever happens and however long the relayer is silent in between, `maxWithdraw` and
///         `maxRedeem` answer, what they say can really leave, and nobody stays locked in for more than `GONE_AFTER`.
/// @dev Finding 3's runs, with silences in between. Its rules still hold, so leaving at the floor price moves the share
///      price of the others no more than leaving at the normal one.
contract StaleGatewayInvariantsTest is SharePriceInvariantsTest {
    function setUp() public override {
        super.setUp();
        bytes4[] memory actions = new bytes4[](1);
        actions[0] = this.doSilence.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
    }

    /// @dev Time without a snapshot. Short silences add up to long ones until some other call brings the relayer back.
    function doSilence(uint256 secs) external {
        _nextBlock(bound(secs, 1, gateway.GONE_AFTER()));
    }

    function invariant_whatMaxRedeemSaysCanLeave() public {
        uint256 before = vm.snapshotState();
        address[2] memory lps = [lp, whale];
        for (uint256 i; i < lps.length; ++i) {
            uint256 most = vault.maxWithdraw(lps[i]);
            uint256 shares = vault.maxRedeem(lps[i]);
            if (shares == 0) {
                assertEq(most, 0);
                continue; // redeeming nothing still asks for a price
            }
            vm.prank(lps[i]);
            assertEq(vault.redeem(shares, lps[i], lps[i]), most);
        }
        vm.revertToState(before);
    }

    /// @dev With USDC to spare: at a price of zero, or with all of it owed to the queue, there is nothing to leave with.
    function invariant_nobodyIsLockedInForGood() public {
        uint256 before = vm.snapshotState();
        vm.warp(uint256(gateway.lastSnapshot().observedAt) + gateway.GONE_AFTER() + 1);
        assertEq(vault.maxRedeem(lp) == 0, vault.balanceOf(lp) == 0 || vault.instantLiquidity() == 0);
        vm.revertToState(before);
    }

    /// @dev Closed only while the snapshot is old and something is open.
    function invariant_theExitsCloseOnlyForAReason() public view {
        if (vault.maxRedeem(lp) != 0 || vault.balanceOf(lp) == 0) return;
        (int64 pending,) = _pending();
        bool open = Units.toCoreSize(vault.inventory(), SZ_DEC) != 0 || pending != 0 || core.szi(hedge) != 0;
        assertTrue(open || vault.instantLiquidity() == 0);
    }
}
