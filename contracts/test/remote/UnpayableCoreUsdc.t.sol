// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {Seiz3VaultRemote} from "../../src/remote/Seiz3VaultRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 4 (.solidity-auditor/runs/20261223-030250/full-report.md): the share price used to count all the
///         USDC on HyperCore, which nothing can bring back to this chain. It was paid out all the same, from the idle
///         USDC, so whoever left first was paid with the money of whoever left last: in the first test here the first LP
///         took 20,000 USDC more than it put in, and the last one got 20,000 less.
///         The operator's margin is now left out, however it moves, and the operator can pay the LPs what the hedge earns.
contract UnpayableCoreUsdcTest is RemoteBase {
    uint256 internal constant LOWER_PX = 185.65e6; // 5% under CRASH_PX
    uint256 internal constant HIGHER_PX = 205.2e6; // 5% over it
    uint64 internal constant TOP_UP = 50_000e6;

    address internal lp2 = makeAddr("lp2");

    function setUp() public override {
        super.setUp();
        _addLiquidity(_poolDepth(), 3000, "wide"); // the pool also trades at LOWER_PX
        usdc.mint(owner, 1_000_000e6);
        vm.prank(owner);
        usdc.approve(address(vault), type(uint256).max);
    }

    // ─── the operator's margin is not the LPs' ────────────────────────────

    function test_lastLpOut_getsItsWholeDeposit() public {
        assertEq(vault.totalAssets(), LP_DEPOSIT);
        _deposit(lp2, LP_DEPOSIT);

        assertApproxEqAbs(_leave(lp), LP_DEPOSIT, 1, "the first one out gets what it put in");
        assertApproxEqAbs(_leave(lp2), LP_DEPOSIT, 1, "and so does the last one");
        assertLe(vault.totalAssets(), 2, "nothing is owed to anyone");
        assertEq(vault.coreUsdc(), CORE_MARGIN, "the operator still has its margin");
    }

    /// Whatever the LPs bring, in whatever order they leave.
    function testFuzz_lpsLeave_withWhatTheyPutIn(uint256 deposit, uint64 margin, bool lpFirst) public {
        deposit = bound(deposit, 1e6, 100_000_000e6);
        _moveMargin(uint64(bound(margin, 0, 1_000_000_000e6)));
        _deposit(lp2, deposit);

        (address first, address last) = lpFirst ? (lp, lp2) : (lp2, lp);
        uint256 firstOut = _leave(first);
        uint256 lastOut = _leave(last);
        assertApproxEqAbs(lpFirst ? firstOut : lastOut, LP_DEPOSIT, 2);
        assertApproxEqAbs(lpFirst ? lastOut : firstOut, deposit, 2);
    }

    // ─── what the hedge earns is, and the operator can bring it here ──────

    function test_hedgeGain_isPaidOnceTheOperatorBringsIt() public {
        uint256 gain = _earnOnTheHedge();
        assertGt(gain, 385e6, "5% of 7,817 USDC of stock");
        assertEq(vault.hedgeGain(), gain);
        uint256 assets = vault.totalAssets();
        assertEq(assets, usdc.balanceOf(address(vault)) + gain, "it makes up for what the stock lost");

        uint256 out = _leave(lp); // all the USDC here
        uint256 left = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(left);

        uint256 before = vault.totalAssets();
        vm.expectEmit(address(vault));
        emit ISeiz3Vault.HedgeGainPaid(gain);
        vm.prank(owner);
        vault.payHedgeGain(type(uint256).max);
        assertEq(vault.totalAssets(), before, "paying it doesn't move the share price");
        assertEq(vault.hedgeGain(), 0);
        assertEq(vault.coreMargin(), core.accountValue(hedge), "all of HyperCore's USDC is the operator's again");

        vm.prank(lp);
        vault.claimQueued();
        assertApproxEqAbs(usdc.balanceOf(lp), assets, 2, "the LP has everything the share price promised");
        assertApproxEqAbs(usdc.balanceOf(lp) - out, gain, 2);
    }

    /// In parts, at any time, also with the short still open. Never more than is owed: there is no way back.
    function testFuzz_payHedgeGain_neverMovesTheSharePrice(uint256 px, uint256 first, uint256 second) public {
        _takeAndHedge();
        _setPrice(bound(px, 180e3, 195e3) * 1e3);
        uint256 owed = vault.hedgeGain();
        uint256 assets = vault.totalAssets();
        uint256 idle = usdc.balanceOf(address(vault));

        first = bound(first, 1, owed - 1);
        vm.startPrank(owner);
        vault.payHedgeGain(first);
        assertEq(vault.totalAssets(), assets);
        assertEq(vault.hedgeGain(), owed - first);
        vault.payHedgeGain(bound(second, owed - first, type(uint256).max));
        assertEq(vault.totalAssets(), assets);
        assertEq(usdc.balanceOf(address(vault)), idle + owed, "not a wei over what is owed");

        vm.expectRevert(ISeiz3Vault.ZeroAmount.selector);
        vault.payHedgeGain(1);
        vm.stopPrank();
    }

    /// The other way round: the stock rises, the short loses the operator's USDC, and the vault sells the stock for more.
    /// The share price stays, so the LPs don't walk off with what the operator lost for them.
    function test_hedgeLoss_isMadeUpForByTheStock() public {
        _takeAndHedge();
        _wait(vault.GAIN_VESTING());
        uint256 assets = vault.totalAssets();
        _setPrice(HIGHER_PX);
        assertApproxEqAbs(vault.totalAssets(), assets, 1);
        assertEq(vault.hedgeGain(), 0);

        _sellEverything(HIGHER_PX);
        _wait(vault.GAIN_VESTING());
        uint256 loss = CORE_MARGIN - core.accountValue(hedge);
        assertGt(loss, 385e6);
        assertEq(vault.totalAssets(), usdc.balanceOf(address(vault)) - loss, "out of the USDC here");
    }

    /// More lost on HyperCore than the LPs have: shares are worth nothing, and so would a newcomer's be.
    function test_deposit_isClosedWhileTheHedgeHasLostMoreThanTheLpsHave() public {
        uint256 shares = vault.balanceOf(lp) * 9 / 10;
        vm.prank(lp);
        vault.redeem(shares, lp, lp); // 10,000 USDC left
        core.forceDexBalance(hedge, 0);
        _post(0);

        assertEq(vault.totalAssets(), 0);
        assertEq(vault.maxDeposit(lp2), 0);
        assertEq(vault.maxMint(lp2), 0);
        assertEq(vault.maxWithdraw(lp), 0, "a share price of 0, not a revert");

        core.forceDexBalance(hedge, CORE_MARGIN);
        _post(0);
        assertEq(vault.maxDeposit(lp2), type(uint256).max);
    }

    // ─── activation (audit finding 15) ────────────────────────────────────

    /// A deposit just before `activateCore` used to take a part of the margin just after it.
    function test_activateCore_doesNotMoveTheSharePrice() public {
        Seiz3VaultRemote v = _freshVault();
        usdc.mint(lp2, LP_DEPOSIT);
        vm.startPrank(lp2);
        usdc.approve(address(v), LP_DEPOSIT);
        uint256 shares = v.deposit(LP_DEPOSIT, lp2);
        vm.stopPrank();

        vm.expectEmit(address(v));
        emit ISeiz3Vault.MarginMoved(CORE_MARGIN, true);
        vm.prank(owner);
        v.activateCore(CORE_MARGIN);
        assertEq(v.coreUsdc(), CORE_MARGIN);
        assertEq(v.totalAssets(), LP_DEPOSIT);
        assertEq(v.previewRedeem(shares), LP_DEPOSIT);
    }

    /// Run twice, it would hand the hedge's gain so far to the operator.
    function test_activateCore_booksTheMarginOnlyOnce() public {
        _takeAndHedge();
        _setPrice(LOWER_PX);
        uint256 gain = vault.hedgeGain();
        assertGt(gain, 385e6);
        vm.prank(owner);
        vault.activateCore(0);
        assertEq(vault.hedgeGain(), gain);
        assertEq(vault.coreMargin(), CORE_MARGIN);
    }

    /// Audit finding 20: a short taken before `activateCore` would be booked as margin, and until then not at all.
    function test_liquidate_waitsForActivation() public {
        Seiz3VaultRemote v = _freshVault();
        assertTrue(gateway.coreUserExists(address(v)), "the hedge account is there, but not counted");
        vm.prank(owner);
        v.setMarketAllowed(market, true);
        _setPrice(CRASH_PX);
        vm.expectRevert(ISeiz3Vault.CoreAccountMissing.selector);
        v.liquidate(market, borrower, SEIZE);
    }

    // ─── margin moves (audit finding 21) ──────────────────────────────────

    /// A deposit that sees a top-up coming, and a redemption right after it.
    function test_topUp_givesADepositorNothing() public {
        uint256 shares = _deposit(lp2, LP_DEPOSIT);
        _moveMargin(CORE_MARGIN + TOP_UP);

        assertEq(vault.coreMargin(), CORE_MARGIN + TOP_UP);
        vm.prank(lp2);
        assertLe(vault.redeem(shares, lp2, lp2), LP_DEPOSIT);
        assertApproxEqAbs(_worth(lp), LP_DEPOSIT, 1);
    }

    /// Up or down, at any price, with a short open: the share price is the same before, during and after.
    function testFuzz_marginMove_neverMovesTheSharePrice(uint256 px, uint64 margin) public {
        _takeAndHedge();
        _wait(vault.GAIN_VESTING()); // so that nothing else moves the share price
        _setPrice(bound(px, 180e3, 205e3) * 1e3);
        uint256 worth = _worth(lp);
        uint256 gain = vault.hedgeGain();
        uint64 was = uint64(core.dexBalance(hedge, DEX));
        margin = uint64(bound(margin, was - CORE_MARGIN, 1_000_000_000e6)); // the operator may take out all of its own

        vm.prank(owner);
        vault.startMarginMove();
        assertEq(_worth(lp), worth, "before it shows on the gateway");
        core.forceDexBalance(hedge, margin);
        _post(gateway.executedNonce());
        assertEq(_worth(lp), worth, "once it shows");
        vm.prank(owner);
        vault.unpause();
        assertEq(_worth(lp), worth, "once it is booked");
        assertEq(vault.hedgeGain(), gain);
        assertEq(vault.pauseFlags(), 0);
    }

    /// No trade either: what it costs or earns on HyperCore would be booked with the margin.
    function test_marginMove_pausesTheVaultButNotTheExits() public {
        _takeAndHedge();
        uint256 other = _deposit(lp2, LP_DEPOSIT);
        _wait(risk.cooldown());
        vm.expectEmit(address(vault));
        emit ISeiz3Vault.Paused(true);
        vm.prank(owner);
        vault.startMarginMove();

        assertEq(vault.maxDeposit(lp2), 0);
        vm.expectRevert(ISeiz3Vault.VaultPaused.selector);
        vault.liquidate(market, borrower, SEIZE);
        vm.expectRevert(ISeiz3Vault.VaultPaused.selector);
        vault.unwindStep();
        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, 0, "the hook sells nothing either");
        vm.prank(lp2);
        assertGe(vault.redeem(other, lp2, lp2), LP_DEPOSIT - 1);

        // a second start would take the margin that has arrived by now for the hedge's
        vm.prank(owner);
        vm.expectRevert(ISeiz3Vault.VaultPaused.selector);
        vault.startMarginMove();
    }

    /// The operator can't leave with the LPs' gain. It can once it has paid them.
    function test_marginMove_cantTakeTheHedgesGainAlong() public {
        uint256 gain = _earnOnTheHedge();
        uint256 worth = _worth(lp);
        vm.prank(owner);
        vault.startMarginMove();
        core.forceDexBalance(hedge, 0); // the operator took everything
        _post(gateway.executedNonce());
        vm.startPrank(owner);
        vm.expectRevert(ISeiz3Vault.ExceedsCore.selector);
        vault.unpause();
        assertEq(_worth(lp), worth, "the share price still counts it");

        vault.payHedgeGain(gain);
        vm.expectEmit(address(vault));
        emit ISeiz3Vault.MarginMoved(CORE_MARGIN + gain, false);
        vault.unpause();
        vm.stopPrank();
        assertEq(_worth(lp), worth);
        assertEq(vault.coreMargin(), 0);
        assertApproxEqAbs(_leave(lp), worth, 1, "all of it is here now");
    }

    /// With no fresh snapshot there is no telling what moved: the vault stays paused. Nor is there a share price: the one
    /// held during the move is no way around that.
    function test_marginMove_failsClosedOnAStaleSnapshot() public {
        vm.prank(owner);
        vault.startMarginMove();
        vm.warp(vm.getBlockTimestamp() + gateway.maxStateAge() + 1);
        bytes memory stale =
            abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, gateway.lastSnapshot().observedAt);
        vm.prank(owner);
        vm.expectRevert(stale);
        vault.unpause();
        vm.expectRevert(stale);
        vault.totalAssets();
    }

    function test_startMarginMove_needsAnActiveVault() public {
        Seiz3VaultRemote v = _freshVault();
        vm.prank(owner);
        vm.expectRevert(ISeiz3Vault.CoreAccountMissing.selector);
        v.startMarginMove();
    }

    function test_operatorCalls_areTheOwnersOnly() public {
        bytes memory notOwner = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, lp2);
        vm.startPrank(lp2);
        vm.expectRevert(notOwner);
        vault.startMarginMove();
        vm.expectRevert(notOwner);
        vault.payHedgeGain(1);
        vm.stopPrank();
    }

    /// `maxDeposit` can't price a deposit from a stale snapshot. It says 0 (ERC-4626: it must not revert).
    function test_deposit_isClosedOnAStaleSnapshot() public {
        vm.warp(vm.getBlockTimestamp() + gateway.maxStateAge() + 1);
        assertEq(vault.maxDeposit(lp2), 0);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Redeem all that the vault can pay right now.
    function _leave(address who) internal returns (uint256 out) {
        uint256 shares = vault.maxRedeem(who);
        vm.prank(who);
        out = vault.redeem(shares, who, who);
    }

    /// @dev The operator's whole move: the hedge account's balance on HyperCore becomes `balance`.
    function _moveMargin(uint64 balance) internal {
        vm.prank(owner);
        vault.startMarginMove();
        core.forceDexBalance(hedge, balance);
        _post(gateway.executedNonce());
        vm.prank(owner);
        vault.unpause();
    }

    /// @dev The stock falls while the vault holds it, and the vault sells all of it: flat, with a gain on HyperCore.
    function _earnOnTheHedge() internal returns (uint256 gain) {
        _takeAndHedge();
        _setPrice(LOWER_PX);
        _sellEverything(LOWER_PX);
        _wait(vault.GAIN_VESTING());
        gain = core.accountValue(hedge) - CORE_MARGIN;
    }

    /// @dev The keeper unwinds to flat, with the pool on the oracle.
    function _sellEverything(uint256 px) internal {
        _alignPool(px);
        while (vault.inventory() != 0) {
            _wait(risk.cooldown());
            vault.unwindStep();
            _relay();
            _sync();
        }
    }

    /// @dev Another vault on its own gateway, which has seen the hedge account; not activated yet.
    function _freshVault() internal returns (Seiz3VaultRemote v) {
        gateway = new HyperCoreGateway(owner, creForwarder, relayer, PERP_INDEX, DEX);
        v = _newVault();
        vm.startPrank(owner);
        gateway.setAccount(address(v));
        gateway.setHedgeAccount(hedge);
        vm.stopPrank();
        _post(0);
    }
}
