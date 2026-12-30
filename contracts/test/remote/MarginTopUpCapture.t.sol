// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 21 (.solidity-auditor/runs/20261223-030250/full-report.md): somebody who sees a margin top-up on
///         HyperCore deposits before the relayer posts it, and leaves with a part of it. Finding 4's fix has the operator
///         announce a move (`startMarginMove`), which closes deposits until `unpause`. But `unpause` booked whatever the
///         gateway showed, also from before the transfer: in the first test here a depositor then left with half of the
///         top-up, paid with the other LP's USDC. And the share price followed the stock during a move but not its short.
///         Now the operator says how much it moves, and `unpause` waits until the gateway shows just that. Only the
///         transfer is kept out of the share price meanwhile.
contract MarginTopUpCaptureTest is RemoteBase {
    uint64 internal constant MOVED = CORE_MARGIN / 2;

    address internal attacker = makeAddr("attacker");

    // ─── the attack ───────────────────────────────────────────────────────

    /// The operator is too early by a heartbeat of the relayer.
    function test_topUp_unpausedBeforeItShows_isRefused() public {
        _start(MOVED, true);
        core.forceDexBalance(hedge, CORE_MARGIN + MOVED);
        assertFalse(_tryToUnpause(), "on a snapshot from before the transfer");
        assertEq(vault.maxDeposit(attacker), 0, "nobody gets in ahead of it");

        _post(0);
        assertTrue(_tryToUnpause(), "the same call, one heartbeat later");
        assertEq(vault.coreMargin(), CORE_MARGIN + MOVED, "all of it is the operator's");
        assertEq(vault.hedgeGain(), 0);

        _deposit(attacker, LP_DEPOSIT);
        _post(0);
        assertLe(_leave(attacker), LP_DEPOSIT);
        assertApproxEqAbs(vault.maxWithdraw(lp), LP_DEPOSIT, 1);
    }

    /// The other way round, the LPs paid for margin that had left.
    function test_marginTakenOut_unpausedBeforeItShows_isRefused() public {
        _start(MOVED, false);
        core.forceDexBalance(hedge, CORE_MARGIN - MOVED);
        assertFalse(_tryToUnpause());

        _post(0);
        assertTrue(_tryToUnpause());
        _post(0);
        assertEq(vault.coreMargin(), CORE_MARGIN - MOVED);
        assertEq(_worth(lp), LP_DEPOSIT, "the LP doesn't pay for it");
    }

    /// Any amount either way, any deposit, and the attacker comes at any moment. The operator tries after every step.
    function testFuzz_marginMove_givesADepositorNothing(uint64 moved, bool toCore, uint256 deposit, uint8 when) public {
        moved = uint64(bound(moved, 1, toCore ? 1000 * CORE_MARGIN : CORE_MARGIN));
        deposit = bound(deposit, 1e6, 1000 * LP_DEPOSIT);
        when = uint8(bound(when, 0, 4));

        if (when == 0) _deposit(attacker, deposit);
        _start(moved, toCore);
        if (when == 1) _tryToDeposit(deposit);
        assertFalse(_tryToUnpause(), "before the transfer");
        core.forceDexBalance(hedge, toCore ? CORE_MARGIN + moved : CORE_MARGIN - moved);
        assertFalse(_tryToUnpause(), "before it shows");
        if (when == 2) _tryToDeposit(deposit);
        _post(0);
        if (when == 3) _tryToDeposit(deposit);
        assertApproxEqAbs(_worth(lp), LP_DEPOSIT, 1, "it shows, and doesn't count");
        assertTrue(_tryToUnpause(), "once it shows");
        if (when == 4) _deposit(attacker, deposit);
        _post(0);

        assertEq(vault.coreMargin(), toCore ? CORE_MARGIN + moved : CORE_MARGIN - moved);
        assertEq(vault.hedgeGain(), 0);
        if (when == 0 || when == 4) assertLe(_leave(attacker), deposit, "the attacker takes some of the margin");
        assertApproxEqAbs(vault.maxWithdraw(lp), LP_DEPOSIT, 1, "the LP can't leave with its whole deposit");
    }

    /// Somebody sends the hedge account USDC of its own so that a transfer still on its way seems to have arrived. It would
    /// have to send all of it.
    function testFuzz_unpause_isNotFooledByAStrangersTransfer(uint64 sent) public {
        sent = uint64(bound(sent, 0, 2 * MOVED));
        _start(MOVED, true);
        core.forceDexBalance(hedge, CORE_MARGIN + sent);
        _post(0);
        assertEq(_tryToUnpause(), sent == MOVED);
        assertEq(_worth(lp), LP_DEPOSIT);
    }

    /// The relayer reads the perp DEX and the spot balance one after the other. USDC moved between the two in that moment
    /// shows twice, or not at all.
    function test_unpause_isNotFooledByMarginThatShowsTwice() public {
        _start(MOVED, true);
        core.forceDexBalance(hedge, CORE_MARGIN + MOVED);
        _postWithSpot(MOVED);
        assertFalse(_tryToUnpause(), "in both");
        core.forceDexBalance(hedge, CORE_MARGIN);
        _post(0);
        assertFalse(_tryToUnpause(), "in neither");
        _postWithSpot(MOVED);
        assertTrue(_tryToUnpause(), "in the spot balance alone");
        assertEq(vault.coreMargin(), CORE_MARGIN + MOVED);
    }

    // ─── with stock and its short ─────────────────────────────────────────

    /// The price moves before the transfer, while it is on its way and after it shows. That changes what the account is
    /// worth, but not whether the transfer is there; the operator's margin changes by the transfer alone, and the LPs keep
    /// both the stock's result and the short's.
    function testFuzz_marginMove_leavesTheHedgesResultToTheLps(uint256[3] memory px, uint64 moved, bool toCore) public {
        _takeAndHedge();
        _wait(vault.GAIN_VESTING()); // so that nothing else moves the share price
        uint256 worth = _worth(lp);
        moved = uint64(bound(moved, 1, toCore ? 1000 * CORE_MARGIN : MOVED));

        _start(moved, toCore);
        _setPrice(_anyPx(px[0]));
        assertApproxEqAbs(_worth(lp), worth, 1, "before the transfer");
        assertFalse(_tryToUnpause(), "a price move is no transfer");
        uint64 was = core.dexBalance(hedge, DEX);
        core.forceDexBalance(hedge, toCore ? was + moved : was - moved);
        _setPrice(_anyPx(px[1]));
        assertApproxEqAbs(_worth(lp), worth, 1, "once it shows");
        _setPrice(_anyPx(px[2]));
        assertApproxEqAbs(_worth(lp), worth, 1, "and later on");

        uint256 gain = vault.hedgeGain();
        assertTrue(_tryToUnpause());
        assertApproxEqAbs(_worth(lp), worth, 1, "once it is booked");
        assertEq(vault.hedgeGain(), gain);
        assertEq(vault.coreMargin(), toCore ? CORE_MARGIN + moved : CORE_MARGIN - moved);
    }

    /// An LP who leaves during a move used to take the stock's price move along, and leave the short's to the others.
    function testFuzz_exitDuringAMarginMove_isAtTheSamePriceAsAfterIt(uint256 px) public {
        _deposit(attacker, LP_DEPOSIT);
        _takeAndHedge();
        _wait(vault.GAIN_VESTING());
        uint256 worth = _worth(lp);
        uint256 shares = vault.balanceOf(attacker) / 2; // the idle USDC pays for no more

        _start(MOVED, true);
        _setPrice(_anyPx(px));
        vm.prank(attacker);
        uint256 during = vault.redeem(shares, attacker, attacker);
        core.forceDexBalance(hedge, core.dexBalance(hedge, DEX) + MOVED);
        _post(gateway.executedNonce());
        assertTrue(_tryToUnpause());

        assertApproxEqAbs(during, vault.previewRedeem(shares), 2);
        assertApproxEqAbs(_worth(lp), worth, 2, "the others are no worse off");
    }

    // ─── what else changes the balance ────────────────────────────────────

    /// An order that was on its way when the move started fills during it: what it realises and its fee change the cash too.
    /// The vault can't tell that from a transfer, so it waits for the operator, who takes it over.
    function testFuzz_aFillDuringTheMove_isTheOperators(uint256 px, uint16 feeBps) public {
        _addLiquidity(_poolDepth(), 3000, "wide"); // the pool also trades at the crash price
        _takeAndHedge();
        _alignPool(CRASH_PX);
        _wait(vault.GAIN_VESTING());
        vault.unwindStep(); // its buy-back is on its way
        feeBps = uint16(bound(feeBps, 1, 30));
        core.setFeeBps(feeBps);

        _start(MOVED, true);
        uint256 before = vault.cashBefore();
        core.forceDexBalance(hedge, core.dexBalance(hedge, DEX) + MOVED);
        px = _anyPx(px);
        if (px > CRASH_PX) px = CRASH_PX; // the order is limited to 1% over it
        _setPrice(px);
        _relay();
        (, uint256 cash) = gateway.usdcHeld();
        assertNotEq(cash, before + MOVED, "the fill has changed it");
        assertFalse(_tryToUnpause());

        uint256 worth = _worth(lp);
        _start(_diff(cash, before), cash > before);
        assertEq(vault.cashBefore(), before, "a correction doesn't start over");
        assertEq(_worth(lp), worth);
        assertTrue(_tryToUnpause());
        assertEq(_worth(lp), worth, "no step for anyone to deposit or leave around");
        assertEq(vault.coreMargin(), CORE_MARGIN + cash - before);
    }

    /// The operator takes out all of its own, and a fee comes on top. That much is out of the hedge's gain, so the LPs get
    /// it here before the move can end.
    function testFuzz_aFeeOnTopOfAllTheMargin_isPaidToTheLps(uint64 fee) public {
        fee = uint64(bound(fee, 1, MOVED));
        core.forceDexBalance(hedge, CORE_MARGIN + MOVED); // the hedge has earned MOVED
        _post(0);
        uint256 worth = _worth(lp);
        _start(CORE_MARGIN, false);
        core.forceDexBalance(hedge, MOVED - fee);
        _post(0);
        assertFalse(_tryToUnpause());
        vm.prank(owner);
        vm.expectRevert(ISeiz3Vault.ExceedsCore.selector);
        vault.startMarginMove(CORE_MARGIN + fee, false);

        usdc.mint(owner, fee);
        vm.startPrank(owner);
        usdc.approve(address(vault), fee);
        vault.payHedgeGain(fee);
        vm.stopPrank();
        _start(CORE_MARGIN + fee, false);
        assertTrue(_tryToUnpause());
        assertEq(vault.coreMargin(), 0);
        assertEq(vault.hedgeGain(), MOVED - fee);
        assertEq(_worth(lp), worth);
    }

    /// The operator named the wrong amount, in either direction.
    function testFuzz_startMarginMove_againCorrectsTheAmount(uint64 said, uint64 moved, bool saidIn, bool toCore)
        public
    {
        said = uint64(bound(said, 0, CORE_MARGIN));
        moved = uint64(bound(moved, 1, CORE_MARGIN));
        _start(said, saidIn);
        core.forceDexBalance(hedge, toCore ? CORE_MARGIN + moved : CORE_MARGIN - moved);
        _post(0);
        assertEq(_tryToUnpause(), said == moved && saidIn == toCore);
        if (vault.paused()) {
            _start(moved, toCore); // the transfer shows already, and still isn't taken for the hedge's
            assertTrue(_tryToUnpause());
        }
        assertEq(vault.coreMargin(), toCore ? CORE_MARGIN + moved : CORE_MARGIN - moved);
        assertEq(_worth(lp), LP_DEPOSIT);
    }

    /// Nothing was moved in the end.
    function test_startMarginMove_withZeroCallsItOff() public {
        _start(MOVED, true);
        assertFalse(_tryToUnpause());
        _start(0, true);
        assertTrue(_tryToUnpause());
        assertEq(vault.coreMargin(), CORE_MARGIN);
        assertEq(vault.pauseFlags(), 0);
    }

    /// Not more than its own, first time or as a correction: the rest is the LPs'. Told before anything has moved.
    function testFuzz_startMarginMove_takesOutNoMoreThanTheOperators(uint256 amount) public {
        amount = bound(amount, CORE_MARGIN + 1, type(uint256).max);
        vm.startPrank(owner);
        vm.expectRevert(ISeiz3Vault.ExceedsCore.selector);
        vault.startMarginMove(amount, false);
        vault.startMarginMove(CORE_MARGIN, false);
        vm.expectRevert(ISeiz3Vault.ExceedsCore.selector);
        vault.startMarginMove(amount, false);
        vm.stopPrank();
    }

    /// `unpause` asks for nothing new when no margin is being moved.
    function test_unpause_afterAPlainPause() public {
        _start(MOVED, true);
        core.forceDexBalance(hedge, CORE_MARGIN + MOVED);
        _post(0);
        assertTrue(_tryToUnpause());

        vm.prank(owner);
        vault.pause();
        assertTrue(_tryToUnpause(), "what the last move waited for no longer matters");
        assertEq(vault.coreMargin(), CORE_MARGIN + MOVED);
    }

    // ─── what the contract can't see ──────────────────────────────────────

    /// Margin sent without a word is the hedge's gain to the vault, and the LPs keep it. The operator has to announce it.
    function test_topUp_withoutStartMarginMove_isTheLps() public {
        core.forceDexBalance(hedge, CORE_MARGIN + MOVED);
        _post(0);
        assertEq(vault.hedgeGain(), MOVED);
        assertEq(vault.totalAssets(), LP_DEPOSIT + MOVED);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _start(uint256 amount, bool toCore) internal {
        vm.prank(owner);
        vault.startMarginMove(amount, toCore);
    }

    /// @dev The operator's call. False if the vault refuses it because of the margin; any other revert fails the test.
    function _tryToUnpause() internal returns (bool) {
        vm.prank(owner);
        try vault.unpause() {
            return true;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), ISeiz3Vault.LowMargin.selector);
            assertTrue(vault.paused());
            return false;
        }
    }

    /// @dev Deposits are closed for as long as the move takes.
    function _tryToDeposit(uint256 amount) internal {
        assertEq(vault.maxDeposit(attacker), 0);
        usdc.mint(attacker, amount);
        vm.startPrank(attacker);
        usdc.approve(address(vault), amount);
        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxDeposit.selector);
        vault.deposit(amount, attacker);
        vm.stopPrank();
    }

    /// @dev Redeem all that the vault can pay right now.
    function _leave(address who) internal returns (uint256 out) {
        uint256 shares = vault.maxRedeem(who);
        vm.prank(who);
        out = vault.redeem(shares, who, who);
    }

    /// @dev A snapshot with `inSpot` USDC in the spot balance as well (8 decimals there).
    function _postWithSpot(uint64 inSpot) internal {
        _nextBlock(1);
        HyperCoreGateway.Snapshot memory s = _snapshot(gateway.executedNonce());
        s.spotUsdcWei = inSpot * 100;
        vm.prank(relayer);
        gateway.relay(s);
    }

    /// @dev On HyperCore's price grid, 10% around the crash price.
    function _anyPx(uint256 px) internal pure returns (uint256) {
        uint256 grid = 10 ** SZ_DEC;
        return bound(px, CRASH_PX * 90 / 100 / grid, CRASH_PX * 110 / 100 / grid) * grid;
    }

    function _diff(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : b - a;
    }
}
