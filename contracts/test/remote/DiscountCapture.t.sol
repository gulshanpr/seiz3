// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorpho, MarketParams} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";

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

    function setUp() public override {
        super.setUp();
        _setPrice(CRASH_PX); // the borrower can be liquidated
    }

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
