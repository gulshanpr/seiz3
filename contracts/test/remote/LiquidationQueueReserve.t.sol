// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {LiquidationQueueBase} from "./LiquidationQueueBase.sol";

/// @notice Audit finding 16 (.solidity-auditor/runs/20261223-030250/full-report.md): `onMorphoLiquidate` used to keep
///         only `withdrawReserve` back, so anyone who called `liquidate` spent the idle USDC that queued LPs were owed.
///         A liquidation now takes only what the queue leaves, to the last millionth of a USDC.
/// @dev Each test starts with a hedged vault that holds stock and whose hedge has earned more on HyperCore than any test
///      moves, with every earlier gain vested, and with a second borrower to liquidate.
contract LiquidationQueueReserveTest is LiquidationQueueBase {
    uint256 internal constant ROUNDING = 5; // in millionths of a USDC

    function setUp() public override {
        super.setUp();
        _deposit(makeAddr("stays"), LP_DEPOSIT);
        core.forceDexBalance(hedge, uint64(core.dexBalance(hedge, DEX) + 4 * (LP_DEPOSIT + risk.get().maxLiquidation)));
        _wait(vault.GAIN_VESTING());
        assertEq(vault.lockedGain(), 0);
    }

    // ─── what the queue is owed is off limits ─────────────────────────────

    /// The finding: an LP wants everything, the vault can't pay it all yet, and a stranger has it buy stock instead.
    function test_liquidation_cantSpendWhatAQueuedLpWaitsFor() public {
        uint256 shares = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(shares);
        assertEq(vault.queued(lp), shares, "more than the vault can pay now");
        assertEq(vault.instantLiquidity(), 0, "and all it can pay is owed to the LP");
        uint256 free = _idle() - risk.get().withdrawReserve;

        uint256[2] memory sizes = [SEIZE, _smallest(CRASH_PX)];
        for (uint256 i; i < sizes.length; ++i) {
            vm.expectRevert(ISeiz3Vault.ExceedsIdle.selector);
            _liquidateRisky(sizes[i]);
        }

        _post(gateway.executedNonce());
        assertApproxEqAbs(_claim(lp), free, ROUNDING, "it is all still there for the LP");
    }

    /// Any price, any part of an LP's shares in the queue and any size: the vault liquidates as soon as it has the
    /// price of the stock on top of its reserve and the queue's part, and not a millionth of a USDC sooner. The queue
    /// can then be paid in full. (With nothing in the queue this is the rule from before the fix.)
    function testFuzz_liquidation_takesExactlyWhatTheQueueLeaves(uint256 px, uint256 shares, uint256 seized) public {
        px = _crashTo(px);
        _queue(lp, bound(shares, 0, vault.balanceOf(lp)));
        seized = bound(seized, _smallest(px), _largest(px));
        uint256 kept = _kept();
        uint256 cost = _cost(seized);

        _setIdle(kept + cost - 1);
        vm.expectRevert(ISeiz3Vault.ExceedsIdle.selector);
        _liquidateRisky(seized);

        _setIdle(kept + cost);
        _liquidateRisky(seized);
        assertEq(_idle(), kept);
        if (vault.queued(lp) == 0) return;
        _claim(lp);
        assertLe(vault.previewRedeem(vault.queued(lp)), 1, "paid in full right after");
    }

    // ─── and no more than that ────────────────────────────────────────────

    /// An LP may have lost its key. Its part stays where it is, and the vault goes on with the rest.
    function test_anLpWhoNeverClaims_holdsBackOnlyItsOwnPart() public {
        _queue(lp, vault.balanceOf(lp));
        uint256 cost = _cost(SEIZE);
        // the first gain vests while the second liquidation waits, and the queue has its share of that: far less than
        // the third liquidation costs
        _setIdle(_kept() + 2 * cost + cost / 100);

        for (uint256 i; i < 2; ++i) {
            _liquidateRisky(SEIZE);
            _relay();
            _sync();
        }
        assertGe(_idle(), _kept(), "what the queue is owed is still there");
        vm.expectRevert(ISeiz3Vault.ExceedsIdle.selector);
        _liquidateRisky(SEIZE);
    }

    /// Once the queue is paid nothing is held back for it any more.
    function test_liquidations_goOnOnceTheQueueIsPaid() public {
        _queue(lp, vault.balanceOf(lp));
        uint256 cost = _cost(SEIZE);
        _setIdle(_kept());
        vm.expectRevert(ISeiz3Vault.ExceedsIdle.selector);
        _liquidateRisky(SEIZE);

        _claim(lp);
        _setIdle(_kept() + cost);
        _liquidateRisky(SEIZE);
    }

    /// Someone who wants the vault out of a liquidation can't put money in and queue it: either the vault pays it back
    /// at once, or it sets aside just what came in. What the vault can spend on stock stays the same.
    function testFuzz_newcomer_cantQueueTheVaultOutOfALiquidation(uint256 shares, uint256 idle, uint256 amount) public {
        _queue(lp, bound(shares, 0, vault.balanceOf(lp)));
        _setIdle(bound(idle, risk.get().withdrawReserve, 2 * LP_DEPOSIT));
        int256 before = _room();

        address rival = makeAddr("rival");
        shares = _deposit(rival, bound(amount, 1e6, 10 * LP_DEPOSIT));
        vm.prank(rival);
        vault.requestWithdraw(shares);

        assertApproxEqAbs(_room(), before, ROUNDING);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Anywhere from half the starting price up to where `risky` is just under water.
    function _crashTo(uint256 px) internal returns (uint256) {
        px = bound(px, START_PX / 2, START_PX * 98 / 100);
        px -= px % 10 ** SZ_DEC; // HyperCore quotes no finer
        _setPrice(px);
        return px;
    }

    /// @dev Put `shares` in the queue, which takes a moment without free USDC. Too few to be worth anything are left out.
    function _queue(address who, uint256 shares) internal {
        if (vault.previewRedeem(shares) == 0) return;
        _setIdle(risk.get().withdrawReserve);
        vm.prank(who);
        vault.requestWithdraw(shares);
        assertEq(vault.queued(who), shares);
    }

    function _claim(address who) internal returns (uint256 paid) {
        uint256 before = usdc.balanceOf(who);
        vm.prank(who);
        vault.claimQueued();
        paid = usdc.balanceOf(who) - before;
    }

    /// @dev What the vault can spend on stock; below zero while the queue is owed more than there is.
    function _room() internal view returns (int256) {
        return int256(_idle()) - int256(_kept());
    }
}
