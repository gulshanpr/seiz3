// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 26 (.solidity-auditor/runs/20261223-030250/full-report.md): the share price is as old as the
///         gateway's last snapshot, and HyperCore is public. An LP who saw a loss there could leave at the price from
///         before it: in the first two cases here with its whole deposit, while the other LP paid both halves.
///         While something is open, an exit now goes through the queue. It is paid on a snapshot from after the request
///         that also shows what became of the orders before it, and never at more than the share price of the request.
contract ExitBeforeLossTest is RemoteBase {
    uint256 internal constant LOWER_PX = CRASH_PX * 9 / 10 / 10 ** SZ_DEC * 10 ** SZ_DEC; // on HyperCore's price grid
    uint256 internal constant ROUNDING = 3; // in millionths of a USDC

    address internal watcher = makeAddr("watcher"); // an LP like the other one, but it reads HyperCore
    address internal borrower2 = makeAddr("borrower2");

    function setUp() public override {
        super.setUp();
        _deposit(watcher, LP_DEPOSIT);
        _openBorrower(borrower2, COLLATERAL, 7600);
    }

    // ─── the loss reaches the LP who saw it first ─────────────────────────

    /// The stock is bought and its short isn't on HyperCore yet when the price falls again.
    function test_priceFallsBeforeTheShort_bothPayTheirHalf() public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        uint256 locked = vault.lockedGain();
        core.setPx(_raw(LOWER_PX)); // on HyperCore, not yet in the gateway

        _askForAll(watcher);
        _expectNothingYet(watcher);
        _relay();
        uint256 out = _claim(watcher);

        uint256 loss = Units.value(SEIZE, CRASH_PX - LOWER_PX);
        uint256 vested = locked - vault.lockedGain(); // of the liquidation's gain, in these few seconds
        assertApproxEqAbs(out, LP_DEPOSIT - loss / 2, vested + ROUNDING, "the watcher pays its half");
        assertApproxEqAbs(_worth(lp), LP_DEPOSIT - loss / 2, vested + ROUNDING, "and the other LP no more than that");
    }

    /// What it costs to open the short is known before it shows: the order is public, and it pays a fee. A heartbeat of the
    /// relayer from before the order went out doesn't show it, however recent it is.
    function test_costOfTheShort_isPaidByTheLpWhoLeavesToo() public {
        core.setFeeBps(30);
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);

        _askForAll(watcher);
        _post(gateway.executedNonce());
        _expectNothingYet(watcher);
        _relay();
        uint256 cost = CORE_MARGIN - core.accountValue(hedge);
        assertGt(cost, 0);
        uint256 worth = _worth(lp);
        uint256 out = _claim(watcher);

        assertLt(worth, LP_DEPOSIT, "the few seconds of vesting are worth less than the cost");
        assertApproxEqAbs(out, worth, ROUNDING, "the same shares, the same price");
        assertApproxEqAbs(_worth(lp), worth, ROUNDING);
    }

    /// Any stock, any move of the price either way, any fee, and the short filled or not: an LP who asks because of what
    /// it sees on HyperCore gets what the shares are worth once that shows, and the exit costs the other LP nothing.
    function testFuzz_whoLeavesOnWhatItSees_gainsNothing(uint256 units, uint256 px, uint16 feeBps, bool hedged) public {
        _setPrice(CRASH_PX);
        core.setFeeBps(uint16(bound(feeBps, 0, 30)));
        units = bound(units, _minUnits(CRASH_PX), uint64(_coreUnits(SEIZE)));
        _liquidate(units * 10 ** (18 - SZ_DEC));
        if (hedged) {
            _relay();
            _sync();
        }
        uint256 asked = _worth(watcher);
        core.setPx(_raw(bound(px, CRASH_PX / 2, 2 * CRASH_PX)));

        _askForAll(watcher);
        _expectNothingYet(watcher);
        _relay();
        uint256 worth = _worth(lp);
        uint256 out = _claim(watcher);

        assertApproxEqAbs(out, Math.min(asked, worth), ROUNDING, "the lower of the two prices");
        assertApproxEqAbs(_worth(lp), worth, ROUNDING, "the share price doesn't move");
    }

    // ─── asking early is no way around it ─────────────────────────────────

    /// If a request only had to be older than the snapshot, an LP could ask as soon as the vault holds stock, go on
    /// earning, and claim the moment it sees a loss. It earns nothing from the request on: that goes to the others.
    function test_askingEarly_leavesTheGainsToTheOthers() public {
        _takeAndHedge();
        uint256 asked = _worth(watcher);
        uint256 total = vault.totalAssets() + vault.lockedGain();
        _askForAll(watcher);
        _wait(vault.GAIN_VESTING());
        assertGt(_worth(lp), asked + _bonus(SEIZE, CRASH_PX) / 3, "the gain is in the share price");

        core.forcePosition(hedge, 0, 0); // HyperCore closes the short,
        core.setPx(_raw(LOWER_PX)); // and the price falls
        assertApproxEqAbs(_claim(watcher), asked, ROUNDING, "the watcher is out in time, but without the gain");

        _wait(vault.GAIN_VESTING());
        uint256 loss = Units.value(SEIZE, CRASH_PX - LOWER_PX);
        assertApproxEqAbs(_worth(lp), total - asked - loss, 1e3, "the other LP has all of it, to set against the loss");
    }

    /// Whatever happens after the first snapshot, and however well the LP picks its moment, it gets no more than if it
    /// had claimed right then, and the LPs who stay have no less.
    function testFuzz_waitingInTheQueue_neverPays(uint256 px, uint256 wait, bool hedgeGone, bool seesIt) public {
        _takeAndHedge();
        _askForAll(watcher);
        _post(gateway.executedNonce());
        uint256 clean = vm.snapshotState();

        uint256 atOnce = _claim(watcher);
        _drift(px, wait, hedgeGone, true);
        _wait(vault.GAIN_VESTING());
        uint256 others = _worth(lp);
        vm.revertToState(clean);

        _drift(px, wait, hedgeGone, seesIt);
        uint256 later = _claim(watcher);
        _wait(vault.GAIN_VESTING());
        assertLe(later, atOnce + ROUNDING);
        assertGe(_worth(lp) + 1e3, others);
    }

    /// What the watcher leaves behind doesn't raise the share price at once either, or somebody would deposit for just the
    /// moment of a claim (audit finding 3).
    function test_whatTheLpLeavesBehind_vestsOverADay() public {
        _takeAndHedge();
        uint256 asked = _worth(watcher);
        _askForAll(watcher);
        _wait(vault.GAIN_VESTING());
        assertEq(vault.lockedGain(), 0);
        uint256 worth = _worth(lp);
        uint256 left = vault.previewRedeem(vault.queued(watcher)) - asked;
        assertGt(left, 0);

        _claim(watcher);
        assertApproxEqAbs(_worth(lp), worth, ROUNDING, "the claim doesn't move the share price");
        assertApproxEqAbs(vault.lockedGain(), left, ROUNDING);
        _wait(vault.GAIN_VESTING() / 2);
        assertApproxEqAbs(_worth(lp), worth + left / 2, ROUNDING);
        _wait(vault.GAIN_VESTING() / 2);
        assertApproxEqAbs(_worth(lp), worth + left, ROUNDING);
    }

    /// Each request has its own price: a later one, at a higher price, doesn't lift what the first is paid.
    function test_everyRequest_keepsItsOwnPrice() public {
        _takeAndHedge();
        uint256 half = vault.balanceOf(watcher) / 2;
        uint256 first = _ask(watcher, half);
        _wait(vault.GAIN_VESTING());
        uint256 second = _ask(watcher, half);
        assertGt(second, first);
        _post(gateway.executedNonce());

        assertApproxEqAbs(_claim(watcher), first + second, ROUNDING);
    }

    // ─── which snapshot counts ────────────────────────────────────────────

    /// The relayer looked at HyperCore before the request, or in the same second, and its snapshot lands after it: it may
    /// not show what the LP saw. One from a second later does.
    function testFuzz_snapshotFromBeforeTheRequest_doesntCount(uint64 age) public {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        _relay();
        _sync();
        _nextBlock(gateway.maxStateAge() / 2);
        age = uint64(bound(age, 0, gateway.maxStateAge() / 2 - 1));
        HyperCoreGateway.Snapshot memory s = _snapshot(gateway.executedNonce());
        s.observedAt -= age;

        core.forcePosition(hedge, 0, 0);
        core.setPx(_raw(LOWER_PX));
        _askForAll(watcher);
        vm.prank(relayer);
        gateway.relay(s);
        assertEq(gateway.lastSnapshot().observedAt, s.observedAt, "it is the latest");
        _expectNothingYet(watcher);

        _post(gateway.executedNonce());
        uint256 worth = _worth(lp);
        assertApproxEqAbs(_claim(watcher), worth, ROUNDING);
    }

    /// Only the orders from before the request matter. Otherwise anybody could hold an exit up with one small purchase
    /// from the hook after another.
    function test_laterOrders_dontHoldAnExitUp() public {
        _takeAndHedge();
        uint256 asked = _askForAll(watcher);
        _wait(risk.cooldown());

        _poolAt(CRASH_PX);
        vault.unwindStep();
        assertFalse(gateway.settled(), "an order is in flight again");
        assertApproxEqAbs(_claim(watcher), asked, ROUNDING);
    }

    /// An order HyperCore turned down is settled too: the exit doesn't wait for a fill.
    function test_rejectedOrder_doesntHoldAnExitUp() public {
        _setPrice(CRASH_PX);
        core.setDropNext(1);
        _liquidate(SEIZE);
        uint256 asked = _askForAll(watcher);
        _relay();
        assertEq(core.szi(hedge), 0, "no short");
        assertApproxEqAbs(_claim(watcher), asked, ROUNDING);
    }

    // ─── when an exit is instant ──────────────────────────────────────────

    /// While something is open the ERC-4626 limits are 0 and the calls revert, as the standard asks.
    function test_openPosition_closesTheInstantExits() public {
        _setPrice(CRASH_PX);
        uint256 shares = vault.balanceOf(watcher);
        assertEq(vault.maxRedeem(watcher), shares, "nothing open yet");

        _liquidate(SEIZE);
        for (uint256 i; i < 2; ++i) {
            assertEq(vault.instantLiquidity(), 0);
            assertEq(vault.maxRedeem(watcher), 0);
            assertEq(vault.maxWithdraw(watcher), 0);
            vm.startPrank(watcher);
            vm.expectRevert(
                abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxRedeem.selector, watcher, shares, uint256(0))
            );
            vault.redeem(shares, watcher, watcher);
            vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxWithdraw.selector, watcher, 1, uint256(0)));
            vault.withdraw(1, watcher, watcher);
            vm.stopPrank();
            _relay();
            _sync(); // hedged, but the stock is still there
        }
    }

    /// With everything sold and the short closed, no snapshot can show a loss any more. Exits are instant again, and a
    /// request from just before that needn't wait for one.
    function test_flatVault_paysAtOnce() public {
        _setPrice(CRASH_PX);
        _poolAt(CRASH_PX);
        _liquidate(Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC));
        _relay();
        _sync();
        vault.unwindStep();
        assertEq(vault.inventory(), 0, "all sold");
        assertEq(vault.instantLiquidity(), 0, "the buy-back is on its way");
        _relay();

        uint256 half = vault.balanceOf(watcher) / 2;
        uint256 worth = _ask(watcher, half);
        _expectNothingYet(watcher);
        _sync();
        assertApproxEqAbs(_claim(watcher), worth, ROUNDING, "on the same snapshot");
        assertApproxEqAbs(vault.instantLiquidity(), usdc.balanceOf(address(vault)), 0);
        vm.prank(watcher);
        assertApproxEqAbs(vault.redeem(half, watcher, watcher), worth, ROUNDING);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @return worth what the shares redeem for now
    function _ask(address who, uint256 shares) internal returns (uint256 worth) {
        worth = vault.previewRedeem(shares);
        uint256 before = vault.queued(who);
        vm.prank(who);
        vault.requestWithdraw(shares);
        assertEq(vault.queued(who) - before, shares, "queued, not paid");
    }

    function _askForAll(address who) internal returns (uint256 worth) {
        return _ask(who, vault.balanceOf(who));
    }

    function _claim(address who) internal returns (uint256 paid) {
        uint256 before = usdc.balanceOf(who);
        vm.prank(who);
        vault.claimQueued();
        paid = usdc.balanceOf(who) - before;
        assertEq(vault.queued(who), 0, "paid in full");
    }

    function _expectNothingYet(address who) internal {
        vm.prank(who);
        vm.expectRevert(ISeiz3Vault.NothingToClaim.selector);
        vault.claimQueued();
    }

    /// @dev The pool at `usd6`, and deep enough there for the vault to sell into it: the seeded range may end before.
    function _poolAt(uint256 usd6) internal {
        _alignPool(usd6);
        _addLiquidity(_poolDepth(), 1000, "around");
    }

    /// @dev Time passes, HyperCore may close the short, and the price moves; `shown` if the gateway has it already.
    function _drift(uint256 px, uint256 secs, bool hedgeGone, bool shown) internal {
        _wait(bound(secs, 1, 2 days));
        if (hedgeGone) core.forcePosition(hedge, 0, 0);
        core.setPx(_raw(bound(px, CRASH_PX / 2, CRASH_PX * 3 / 2)));
        if (shown) _post(gateway.executedNonce());
    }
}
