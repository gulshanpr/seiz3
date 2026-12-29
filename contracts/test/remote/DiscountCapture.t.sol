// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IMorpho, MarketParams} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";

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
///         it from the LPs whose USDC paid for the stock: about 480 of 539 USDC in the first two cases here. The
///         discount now vests over `DISCOUNT_VESTING`.
contract DiscountCaptureTest is RemoteBase {
    /// @dev Morpho's 7.4% bonus on SEIZE at CRASH_PX: 7,817.20 USDC of stock for 7,277.813201.
    uint256 internal constant DISCOUNT = 539.386799e6;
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

    function test_flashLoan_takesNothing() public {
        FlashLoanLiquidator attacker = new FlashLoanLiquidator(morpho, vault);
        usdc.mint(address(attacker), PURSE);
        uint256 loan = usdc.balanceOf(address(morpho)); // everything the lenders have there
        uint256 lpBefore = _worth(lp);

        attacker.run(market, borrower, SEIZE, loan);

        assertEq(vault.inventory(), SEIZE, "the liquidation itself went through");
        assertLe(usdc.balanceOf(address(attacker)), PURSE, "the caller gets none of the discount");
        assertGe(_worth(lp), lpBefore, "and takes nothing else from the LP");
        assertEq(vault.lockedDiscount(), DISCOUNT, "all of it is still in the vault");

        _wait(vault.DISCOUNT_VESTING());
        assertApproxEqAbs(_worth(lp) - lpBefore, DISCOUNT, 1, "and goes to the LP who paid for the stock");
    }

    /// The same without a flash loan or a call to `liquidate`: a deposit just before the keeper's transaction and a
    /// redemption just after it. Closing `liquidate` to the public, or locking shares for a block, would not stop this.
    function test_sandwich_earnsOnlyTheSecondsItStays() public {
        uint256 capital = 1_000_000e6;
        uint256 shares = _deposit(whale, capital);
        _liquidate(SEIZE);
        _wait(2);
        vm.prank(whale);
        uint256 out = vault.redeem(shares, whale, whale);

        assertLe(out - capital, DISCOUNT * 2 / vault.DISCOUNT_VESTING(), "about a cent, not 480 USDC");
    }

    /// Any loan, any price and any size, with an earlier discount still vesting.
    function testFuzz_flashLoan_takesNothing(uint256 loan, uint256 px, uint256 earlier, uint256 age, uint256 seized)
        public
    {
        _setPrice(bound(px, 180e3, 213e3) * 1e3); // on HyperCore's price grid; both borrowers stay liquidatable
        _liquidate(bound(earlier, 0.001e18, 80e18));
        _relay();
        _sync();
        _wait(bound(age, 1, 2 days));
        uint256 assets = vault.totalAssets();
        uint256 locked = vault.lockedDiscount();

        FlashLoanLiquidator attacker = new FlashLoanLiquidator(morpho, vault);
        usdc.mint(address(attacker), PURSE);
        loan = bound(loan, 1e6, usdc.balanceOf(address(morpho)));
        attacker.run(market, borrower2, bound(seized, 0.001e18, 80e18), loan);

        assertGt(vault.lockedDiscount(), locked, "the liquidation earned a discount");
        assertApproxEqAbs(vault.totalAssets(), assets, 2, "which didn't move the share price");
        assertLe(usdc.balanceOf(address(attacker)), PURSE, "so there was nothing to take");
        assertGe(usdc.balanceOf(address(attacker)), PURSE - 1, "and a wei of rounding to lose");
    }

    /// What a depositor earns depends on how much it brings and how long it stays, not on when it comes.
    function testFuzz_deposit_earnsByAmountAndTime(uint256 capital, uint256 stay) public {
        capital = bound(capital, 1e6, 100_000_000e6);
        stay = bound(stay, 1, 2 days);
        uint256 others = vault.totalAssets();
        uint256 period = vault.DISCOUNT_VESTING();

        uint256 shares = _deposit(whale, capital);
        _liquidate(SEIZE);
        _wait(stay);
        vm.prank(whale);
        uint256 out = vault.redeem(shares, whale, whale);

        uint256 vested = DISCOUNT * Math.min(stay, period) / period;
        assertApproxEqAbs(out, capital + vested * capital / (capital + others), 2);
    }

    /// Nobody earns a whole discount without holding the position that earned it: vesting outlasts the unwind of the
    /// largest default liquidation, even one sold after hours.
    function test_vesting_outlastsTheLargestUnwind() public view {
        RiskParams.Params memory r = DeployHelpers.defaultRisk();
        uint256 chunk = Units.value(Units.fromCoreSize(r.maxUnhedged, SZ_DEC), CRASH_PX);
        uint256 unwind = Math.ceilDiv(r.maxLiquidation, chunk) * r.cooldownClosedSec;
        assertGt(vault.DISCOUNT_VESTING(), unwind, "128 chunks, 5 minutes apart: 10.7 hours");
    }

    // ─── it still reaches the LPs ─────────────────────────────────────────

    function test_discount_entersTheSharePriceOverADay() public {
        uint256 before = vault.totalAssets();
        uint256 period = vault.DISCOUNT_VESTING();
        vm.expectEmit(address(vault));
        emit ISeiz3Vault.DiscountLocked(DISCOUNT, DISCOUNT, vm.getBlockTimestamp() + period);
        _liquidate(SEIZE);
        assertEq(vault.totalAssets(), before, "the stock goes in at what it cost");

        for (uint256 quarter = 1; quarter <= 4; ++quarter) {
            _wait(period / 4);
            assertApproxEqAbs(vault.totalAssets(), before + DISCOUNT * quarter / 4, 1);
            assertApproxEqAbs(vault.lockedDiscount(), DISCOUNT * (4 - quarter) / 4, 1);
        }
    }

    /// Anyone can make the vault take a tiny liquidation. If that restarted the clock, a quarter of the first discount
    /// (135 USDC) would still be locked at the end of its day.
    function test_dustLiquidation_doesNotHoldTheDiscountBack() public {
        uint256 period = vault.DISCOUNT_VESTING();
        uint256 end = vm.getBlockTimestamp() + period;
        _liquidate(SEIZE);
        _relay();
        _sync();
        _wait(end - period / 2 - vm.getBlockTimestamp());
        assertApproxEqAbs(vault.lockedDiscount(), DISCOUNT / 2, 1);

        vm.prank(whale);
        vault.liquidate(market, borrower2, 0.001e18);
        _wait(end - vm.getBlockTimestamp());
        assertLt(vault.lockedDiscount(), 0.02e6, "about a cent, for two more seconds");
    }

    /// The price of vesting: whoever leaves early leaves its part of the locked discount to the LPs who stay.
    function test_earlyExit_leavesItsPartToTheOthers() public {
        uint256 lpBefore = _worth(lp);
        uint256 shares = _deposit(whale, LP_DEPOSIT);
        _liquidate(SEIZE);
        vm.prank(whale);
        uint256 out = vault.redeem(shares, whale, whale);
        assertApproxEqAbs(out, LP_DEPOSIT, 1, "out at the price it came in at");

        _wait(vault.DISCOUNT_VESTING());
        assertApproxEqAbs(_worth(lp) - lpBefore, DISCOUNT, 2);
    }

    // ─── it never gets in the way ─────────────────────────────────────────

    /// A loss that leaves the vault with less than what is still vesting: the share price is 0, not a revert that would
    /// lock the LPs in.
    function test_totalAssets_isZeroWhenLessThanTheLockedDiscountIsLeft() public {
        _liquidate(SEIZE);
        _relay();
        _sync();
        uint256 shares = vault.maxRedeem(lp);
        vm.prank(lp);
        vault.redeem(shares, lp, lp); // leaves the 500 USDC reserve
        core.forcePosition(hedge, 0, 0); // HyperCore closed the short and took the margin
        core.forceDexBalance(hedge, 0);
        _setPrice(0.5e6); // and the stock is worth 20 USDC

        assertLt(usdc.balanceOf(address(vault)) + 20e6, vault.lockedDiscount());
        assertEq(vault.totalAssets(), 0);
        assertEq(vault.maxWithdraw(lp), 0);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev `secs` later, with a fresh snapshot: the vault reverts on one older than two minutes.
    function _wait(uint256 secs) internal {
        _nextBlock(secs - 1);
        _post(gateway.executedNonce()); // one second on its own
    }

    /// @dev What `who` would get for all its shares at the current share price.
    function _worth(address who) internal view returns (uint256) {
        return vault.previewRedeem(vault.balanceOf(who));
    }
}
