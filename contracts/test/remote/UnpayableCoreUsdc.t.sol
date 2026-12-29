// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 4 (.solidity-auditor/runs/20261223-030250/full-report.md): the share price counts all the USDC
///         on HyperCore, and nothing can bring it back to this chain. It is paid out all the same, from the idle USDC, so
///         whoever leaves first is paid with the money of whoever leaves last.
contract UnpayableCoreUsdcTest is RemoteBase {
    uint256 internal constant LOWER_PX = 185.65e6; // 5% under CRASH_PX

    address internal lp2 = makeAddr("lp2");

    function setUp() public override {
        super.setUp();
        _addLiquidity(_poolDepth(), 3000, "wide"); // the pool also trades at LOWER_PX
    }

    /// The operator's 20,000 USDC of margin count as the LPs' money: a vault with 100,000 USDC in it says it has 120,000.
    function test_operatorMargin_isPaidOutOfTheLastLpsDeposit() public {
        assertEq(vault.totalAssets(), LP_DEPOSIT + CORE_MARGIN);
        uint256 deposit = vault.totalAssets();
        _deposit(lp2, deposit); // half of the shares

        uint256 first = _leave(lp);
        uint256 last = _leave(lp2);

        assertApproxEqAbs(first, LP_DEPOSIT + CORE_MARGIN, 1, "the first one out takes 20,000 USDC more than it put in");
        assertApproxEqAbs(last, deposit - CORE_MARGIN, 1, "the last one out gets 20,000 USDC less");
        assertLe(usdc.balanceOf(address(vault)), 1, "the vault is empty");
        assertApproxEqAbs(_worth(lp2), CORE_MARGIN, 1, "and still says it owes the last one 20,000 USDC");
    }

    /// The same with what the hedge earns. The stock falls while the vault holds it, and the short earns that much on
    /// HyperCore. There it stays: the vault is flat, and no call turns it into USDC the vault can pay.
    function test_hedgeGain_neverReachesTheVault() public {
        _takeAndHedge();
        _setPrice(LOWER_PX);
        _sellEverything();
        _wait(vault.GAIN_VESTING());

        uint256 gain = core.accountValue(hedge) - CORE_MARGIN;
        assertGt(gain, 385e6, "5% of 7,817 USDC of stock");
        assertEq(vault.totalAssets(), usdc.balanceOf(address(vault)) + CORE_MARGIN + gain, "the share price counts it");
        _leave(lp);
        assertLe(usdc.balanceOf(address(vault)), 1, "the vault is empty");
        assertApproxEqAbs(_worth(lp), CORE_MARGIN + gain, 1, "and owes the LP the margin and the gain");
    }

    /// @dev Redeem all that the vault can pay right now.
    function _leave(address who) internal returns (uint256 out) {
        uint256 shares = vault.maxRedeem(who);
        vm.prank(who);
        out = vault.redeem(shares, who, who);
    }

    /// @dev The keeper unwinds to flat, with the pool on the oracle.
    function _sellEverything() internal {
        _alignPool(LOWER_PX);
        while (vault.inventory() != 0) {
            _wait(risk.cooldown());
            vault.unwindStep();
            _relay();
            _sync();
        }
    }
}
