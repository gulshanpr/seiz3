// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IMorpho, MarketParams} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";
import {LIQUIDATION_CURSOR} from "@morpho-blue/libraries/ConstantsLib.sol";

import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {Seiz3VaultRemote} from "../../src/remote/Seiz3VaultRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The attack as one call: flash-borrow USDC from Morpho (no fee), deposit it into the vault, liquidate,
///         redeem, repay. It needs no role and no money.
contract FlashLoanLiquidator is IMorphoFlashLoanCallback {
    IMorpho internal immutable morpho;
    Seiz3VaultRemote internal immutable vault;
    IERC20 internal immutable usdc;

    constructor(IMorpho morpho_, Seiz3VaultRemote vault_) {
        morpho = morpho_;
        vault = vault_;
        usdc = vault_.usdc();
    }

    function run(MarketParams calldata market, address borrower, uint256 seized, uint256 loan) external {
        morpho.flashLoan(address(usdc), loan, abi.encode(market, borrower, seized));
    }

    function onMorphoFlashLoan(uint256 loan, bytes calldata data) external {
        (MarketParams memory market, address borrower, uint256 seized) =
            abi.decode(data, (MarketParams, address, uint256));
        usdc.approve(address(vault), loan);
        uint256 shares = vault.deposit(loan, address(this));
        vault.liquidate(market, borrower, seized);
        vault.redeem(shares, address(this), address(this));
        usdc.approve(address(morpho), loan);
    }
}

/// @notice Audit finding 3 (.solidity-auditor/runs/20261223-030250/full-report.md): `liquidate` used to put the whole
///         liquidation discount into the share price at once, so whoever held shares for that one moment took a part of
///         it from the LPs whose USDC paid for the stock: about 480 of 539 USDC in the first three cases here. The
///         discount now vests over `GAIN_VESTING`. Since finding 26 nobody can leave in the transaction of a liquidation
///         either, which stops a flash loan but not somebody with money of its own.
contract DiscountCaptureTest is RemoteBase {
    /// @dev Morpho's 7.4% bonus on SEIZE at CRASH_PX: 7,817.20 USDC of stock for 7,277.813201. Less one unit, because
    ///      Morpho rounds the repayment up.
    uint256 internal constant DISCOUNT = SEIZE * CRASH_PX / 1e18 * LIQUIDATION_CURSOR * (1 ether - LLTV) / 1e36 - 1;
    /// @dev For the wei a deposit and a redemption round away; without it the attacker can't repay its flash loan.
    uint256 internal constant PURSE = 1e6;

    address internal whale = makeAddr("whale");
    address internal borrower2 = makeAddr("borrower2");

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        _setPrice(CRASH_PX); // both borrowers can be liquidated
    }

    // ─── nobody takes it by timing a liquidation ──────────────────────────

    function test_flashLoan_cantLeaveInTimeToRepay() public {
        FlashLoanLiquidator attacker = new FlashLoanLiquidator(morpho, vault);
        usdc.mint(address(attacker), PURSE);
        uint256 loan = usdc.balanceOf(address(morpho)); // everything the lenders have there

        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxRedeem.selector);
        attacker.run(market, borrower, SEIZE, loan);
    }

    /// As much money, but the attacker's own, so it can wait for its exit.
    function test_richCaller_takesNothing() public {
        uint256 capital = usdc.balanceOf(address(morpho));
        uint256 lpBefore = _worth(lp);

        uint256 shares = _deposit(whale, capital);
        vm.prank(whale);
        vault.liquidate(market, borrower, SEIZE);
        assertEq(vault.lockedGain(), DISCOUNT, "all of it is still in the vault");
        assertLe(_exit(whale, shares), capital, "the caller gets none of the discount");
        assertEq(vault.inventory(), SEIZE, "the liquidation itself went through");
        assertGe(_worth(lp), lpBefore, "and takes nothing else from the LP");

        _wait(vault.GAIN_VESTING());
        assertApproxEqAbs(_worth(lp) - lpBefore, DISCOUNT, 1, "and goes to the LP who paid for the stock");
    }

    /// The same without a flash loan or a call to `liquidate`: a deposit just before the keeper's transaction and a
    /// redemption just after it. Closing `liquidate` to the public, or locking shares for a block, would not stop this.
    function test_sandwich_earnsOnlyTheSecondsItStays() public {
        uint256 capital = 1_000_000e6;
        uint256 shares = _deposit(whale, capital);
        _liquidate(SEIZE);
        _wait(2);
        uint256 out = _exit(whale, shares);

        assertLe(out - capital, DISCOUNT * 2 / vault.GAIN_VESTING(), "about a cent, not 480 USDC");
    }

    /// Any amount, any price and any size, with an earlier discount still vesting.
    function testFuzz_caller_takesNothing(uint256 capital, uint256 px, uint256 earlier, uint256 age, uint256 seized)
        public
    {
        px = bound(px, 180e3, 213e3) * 1e3; // on HyperCore's price grid; both borrowers stay liquidatable
        _setPrice(px);
        _liquidate(bound(earlier, _smallest(px), 80e18));
        _relay();
        _sync();
        _wait(bound(age, 1, 2 days));
        uint256 assets = vault.totalAssets();
        uint256 locked = vault.lockedGain();

        capital = bound(capital, 1e6, usdc.balanceOf(address(morpho)));
        uint256 shares = _deposit(whale, capital);
        vm.prank(whale);
        vault.liquidate(market, borrower2, bound(seized, _smallest(px), 80e18));

        assertGt(vault.lockedGain(), locked, "the liquidation earned a discount");
        assertApproxEqAbs(vault.totalAssets(), assets + capital, 2, "which didn't move the share price");
        uint256 out = _exit(whale, shares);
        assertLe(out, capital, "so there was nothing to take");
        assertGe(out, capital - 2, "and only rounding to lose");
    }

    /// What a depositor earns depends on how much it brings and how long it stays, not on when it comes.
    function testFuzz_deposit_earnsByAmountAndTime(uint256 capital, uint256 stay) public {
        capital = bound(capital, 1e6, 100_000_000e6);
        stay = bound(stay, 1, 2 days);
        uint256 others = vault.totalAssets();
        uint256 period = vault.GAIN_VESTING();

        uint256 shares = _deposit(whale, capital);
        _liquidate(SEIZE);
        _wait(stay);
        uint256 out = _exit(whale, shares);

        uint256 vested = DISCOUNT * Math.min(stay, period) / period;
        assertApproxEqAbs(out, capital + vested * capital / (capital + others), 2);
    }

    /// Nobody earns a whole discount without holding the position that earned it: vesting outlasts the unwind of the
    /// largest default liquidation, even one sold after hours.
    function test_vesting_outlastsTheLargestUnwind() public view {
        RiskParams.Params memory r = DeployHelpers.defaultRisk();
        uint256 chunk = Units.value(Units.fromCoreSize(r.maxUnhedged, SZ_DEC), CRASH_PX);
        uint256 unwind = Math.ceilDiv(r.maxLiquidation, chunk) * r.cooldownClosedSec;
        assertGt(vault.GAIN_VESTING(), unwind, "128 chunks, 5 minutes apart: 10.7 hours");
    }

    // ─── it still reaches the LPs ─────────────────────────────────────────

    function test_discount_entersTheSharePriceOverADay() public {
        uint256 before = vault.totalAssets();
        uint256 period = vault.GAIN_VESTING();
        vm.expectEmit(address(vault));
        emit ISeiz3Vault.GainLocked(DISCOUNT, DISCOUNT, vm.getBlockTimestamp() + period);
        _liquidate(SEIZE);
        assertEq(vault.totalAssets(), before, "the stock goes in at what it cost");

        for (uint256 quarter = 1; quarter <= 4; ++quarter) {
            _wait(period / 4);
            assertApproxEqAbs(vault.totalAssets(), before + DISCOUNT * quarter / 4, 1);
            assertApproxEqAbs(vault.lockedGain(), DISCOUNT * (4 - quarter) / 4, 1);
        }
    }

    /// Anyone can make the vault take a small liquidation. If that restarted the clock, a quarter of the first discount
    /// (135 USDC) would still be locked at the end of its day.
    function test_smallLiquidation_doesNotHoldTheDiscountBack() public {
        uint256 period = vault.GAIN_VESTING();
        uint256 end = vm.getBlockTimestamp() + period;
        _liquidate(SEIZE);
        _relay();
        _sync();
        _wait(end - period / 2 - vm.getBlockTimestamp());
        assertApproxEqAbs(vault.lockedGain(), DISCOUNT / 2, 1);

        vm.prank(whale);
        vault.liquidate(market, borrower2, _smallest(CRASH_PX));
        _wait(end - vm.getBlockTimestamp());
        assertLe(vault.lockedGain(), _bonus(_smallest(CRASH_PX), CRASH_PX), "no more than the small one earned");
    }

    /// The price of vesting: whoever leaves early leaves its part of the locked discount to the LPs who stay.
    function test_earlyExit_leavesItsPartToTheOthers() public {
        uint256 lpBefore = _worth(lp);
        uint256 shares = _deposit(whale, LP_DEPOSIT);
        _liquidate(SEIZE);
        uint256 out = _exit(whale, shares);
        assertApproxEqAbs(out, LP_DEPOSIT, 1, "out at the price it came in at");

        _wait(vault.GAIN_VESTING());
        assertApproxEqAbs(_worth(lp) - lpBefore, DISCOUNT, 2);
    }

    // ─── it never gets in the way ─────────────────────────────────────────

    /// A loss that leaves the vault with less than what is still vesting: the share price is 0, not a revert that would
    /// lock the LPs in.
    function test_totalAssets_isZeroWhenLessThanTheLockedDiscountIsLeft() public {
        uint256 left = _wreck(0.5e6);
        assertLt(left, vault.lockedGain());
        assertEq(vault.totalAssets(), 0);
        assertEq(vault.maxWithdraw(lp), 0);
    }

    // ─── nobody buys it from LPs who lost the rest ────────────────────────

    /// The share price is next to 0 while the LP still has 540 USDC, 539 of it locked. A 1,000 USDC deposit would get
    /// 99.9% of the shares, and those 539 USDC a day later.
    function test_deposit_isClosedWhileMostOfTheVaultIsLocked() public {
        uint256 left = _wreck(1.01e6);
        assertGt(vault.totalAssets(), 0, "not only at a share price of 0");
        assertEq(vault.maxDeposit(whale), 0);
        assertEq(vault.maxMint(whale), 0);

        usdc.mint(whale, 1000e6);
        vm.startPrank(whale);
        usdc.approve(address(vault), 1000e6);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxDeposit.selector, whale, 1000e6, 0));
        vault.deposit(1000e6, whale);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxMint.selector, whale, 1e6, 0));
        vault.mint(1e6, whale);
        vm.stopPrank();

        _wait(vault.GAIN_VESTING());
        uint256 shares = vault.balanceOf(lp) + vault.queued(lp); // the exit left a few in the queue
        assertApproxEqAbs(vault.previewRedeem(shares), left, 1, "all that was left is the LP's");
        assertEq(vault.maxDeposit(whale), type(uint256).max, "and deposits are open again");
    }

    /// Whatever the stock is worth after the loss (deposits close under about 14.50 USDC) and whatever a newcomer
    /// brings, the LP keeps at least half of what was left.
    function testFuzz_deposit_neverTakesMostOfWhatIsLeft(uint256 px, uint256 capital) public {
        uint256 left = _wreck(bound(px, 10, 30_000) * 1e3); // 1 cent to 30 USDC
        capital = bound(capital, 1e6, 100_000_000e6);
        if (vault.maxDeposit(whale) >= capital) _deposit(whale, capital);

        _wait(vault.GAIN_VESTING());
        assertGe(_worth(lp), left / 2 - 1);
    }

    /// A liquidation closes deposits until its short shows, not for as long as the discount vests. With a stale snapshot
    /// the vault can't compare the two, and says 0 instead of reverting (ERC-4626: `maxDeposit` must not revert).
    function test_deposit_opensOnceTheShortShowsUntilTheSnapshotIsStale() public {
        _liquidate(SEIZE);
        assertEq(vault.maxDeposit(whale), 0);
        _relay();
        _sync();
        assertGt(vault.lockedGain(), 0, "setup: still vesting");
        assertEq(vault.maxDeposit(whale), type(uint256).max);
        assertEq(vault.maxMint(whale), type(uint256).max);

        vm.warp(vm.getBlockTimestamp() + gateway.maxStateAge() + 1);
        assertEq(vault.maxDeposit(whale), 0);
        assertEq(vault.maxMint(whale), 0);
    }

    function test_deposit_isClosedUnderAPause() public {
        vm.prank(owner);
        vault.pause();
        assertEq(vault.maxDeposit(whale), 0);
        assertEq(vault.maxMint(whale), 0);

        vm.prank(owner);
        vault.unpause();
        assertEq(vault.maxDeposit(whale), type(uint256).max);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The worst case while a discount vests: the LP has withdrawn all it can, HyperCore closed the short before it
    ///      earned anything, and the stock fell to `px`. What is left is the 500 USDC reserve and 40 NVDAx.
    function _wreck(uint256 px) internal returns (uint256 left) {
        _liquidate(SEIZE);
        _relay();
        _sync();
        _exit(lp, vault.convertToShares(usdc.balanceOf(address(vault)) - risk.get().withdrawReserve));
        core.forcePosition(hedge, 0, 0);
        core.forceDexBalance(hedge, CORE_MARGIN);
        _setPrice(px);
        left = usdc.balanceOf(address(vault)) + Units.value(SEIZE, px);
    }
}
