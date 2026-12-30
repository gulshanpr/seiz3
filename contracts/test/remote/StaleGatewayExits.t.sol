// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 23 (.solidity-auditor/runs/20261223-030250/full-report.md): every exit prices the LP's shares, and
///         that reads the gateway even when the vault has nothing on HyperCore that could change. So once the relayer has
///         been silent for `maxStateAge`, no LP can leave, whatever USDC the vault holds, until it speaks again.
/// @dev Two LPs, half of the vault each. One of them asked for all of it while a part was stock, so it waits in the queue;
///      the other deposited after that, so there is USDC for both of them.
contract StaleGatewayExitsTest is RemoteBase {
    address internal lp2 = makeAddr("lp2");

    function setUp() public override {
        super.setUp();
        _takeAndHedge();
        _alignPool(CRASH_PX);
        _addLiquidity(_poolDepth(), 1000, "crash"); // the crash can end below the range the pool was seeded with

        uint256 all = vault.balanceOf(lp);
        vm.prank(lp);
        vault.transfer(lp2, all);
        vm.prank(lp2);
        vault.requestWithdraw(all);
        assertEq(vault.queued(lp2), all, "setup: more than the vault can pay");
        _deposit(lp, LP_DEPOSIT);
    }

    /// No stock, no short, no order: all the LPs own is USDC in the vault, and none of it can leave.
    function testFuzz_outage_blocksEveryExitOfAnEmptyVault(uint256 silence) public {
        _sellOut();
        assertEq(vault.inventory(), 0);
        assertEq(core.szi(hedge), 0);
        uint256 worth = _worth(lp);
        assertGe(usdc.balanceOf(address(vault)), worth, "the USDC is here");

        _silence(silence);
        _assertNobodyCanLeave();

        _post(gateway.executedNonce()); // one snapshot, which says nothing new, and all of it can be paid again
        assertGe(_worth(lp), worth);
        assertGt(vault.maxWithdraw(lp), 0);
    }

    /// With stock, most of what the LPs own is still USDC in the vault. It is out of their reach for just as long.
    function testFuzz_outage_blocksEveryExitOfAVaultWithStock(uint256 silence) public {
        assertGt(vault.inventory(), 0);
        assertGt(vault.instantLiquidity(), 0, "there is USDC to spare");

        _silence(silence);
        _assertNobodyCanLeave();
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The relayer stops: from just over the gateway's limit to ten years.
    function _silence(uint256 secs) internal {
        _nextBlock(bound(secs, uint256(gateway.maxStateAge()) + 1, 3650 days));
    }

    function _assertNobodyCanLeave() internal {
        bytes memory stale =
            abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, gateway.lastSnapshot().observedAt);
        uint256 shares = vault.balanceOf(lp);

        vm.expectRevert(stale);
        vault.maxWithdraw(lp);
        vm.expectRevert(stale);
        vault.maxRedeem(lp);
        vm.startPrank(lp);
        vm.expectRevert(stale);
        vault.withdraw(1, lp, lp);
        vm.expectRevert(stale);
        vault.redeem(shares, lp, lp);
        vm.expectRevert(stale);
        vault.requestWithdraw(shares);
        vm.stopPrank();
        vm.prank(lp2);
        vm.expectRevert(stale);
        vault.claimQueued();
    }

    /// @dev Unwind until neither stock nor short is left.
    function _sellOut() internal {
        while (vault.inventory() != 0) {
            _wait(risk.cooldown());
            vault.unwindStep();
            _relay();
            _sync();
        }
    }
}
