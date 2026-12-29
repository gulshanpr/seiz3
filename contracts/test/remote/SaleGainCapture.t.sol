// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorpho} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Units} from "../../src/libs/Units.sol";
import {Seiz3VaultRemote} from "../../src/remote/Seiz3VaultRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The attack as one call: flash-borrow USDC from Morpho (no fee), deposit it into the vault, make the vault sell
///         stock over the oracle price, redeem, repay. It needs no role, and no money unless it buys the stock itself.
contract FlashLoanSale is IMorphoFlashLoanCallback {
    IMorpho internal immutable morpho;
    Seiz3VaultRemote internal immutable vault;
    IERC20 internal immutable usdc;
    PoolSwapTest internal immutable router;
    PoolKey internal key;

    constructor(IMorpho morpho_, Seiz3VaultRemote vault_, PoolSwapTest router_, PoolKey memory key_) {
        morpho = morpho_;
        vault = vault_;
        usdc = vault_.usdc();
        router = router_;
        key = key_;
    }

    /// @param nvdaxOut stock to buy through the hook, or 0 to have the vault sell a chunk into the pool (`unwindStep`)
    function run(uint256 nvdaxOut, uint256 loan) external {
        morpho.flashLoan(address(usdc), loan, abi.encode(nvdaxOut));
    }

    function onMorphoFlashLoan(uint256 loan, bytes calldata data) external {
        uint256 nvdaxOut = abi.decode(data, (uint256));
        usdc.approve(address(vault), loan);
        uint256 shares = vault.deposit(loan, address(this));
        if (nvdaxOut == 0) vault.unwindStep();
        else _buy(nvdaxOut);
        vault.redeem(shares, address(this), address(this));
        usdc.approve(address(morpho), loan);
    }

    function _buy(uint256 nvdaxOut) internal {
        bool zeroForOne = !vault.nvdaxIsCurrency0();
        usdc.approve(address(router), type(uint256).max);
        router.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: int256(nvdaxOut),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}

/// @notice Audit finding 3 again (.solidity-auditor/runs/20261223-030250/full-report.md), on the way out: what the vault
///         earned or lost against the oracle when it sold stock used to reach the share price at once, and anyone can
///         make it sell, by buying through the hook or by calling `unwindStep`. In the first three cases here a buyer got
///         3.49 of a 3.91 USDC premium back, a caller took 2.59 of the 2.90 USDC a chunk earned, and an LP left its part
///         of a loss to the others. Gains now vest like a liquidation's discount; losses come out of what still vests.
contract SaleGainCaptureTest is RemoteBase {
    uint256 internal constant CHUNK = 2e18; // the most one sale can move (maxUnhedged)
    uint256 internal constant PREMIUM = 3.9086e6; // the hook's 1% after hours on CHUNK at CRASH_PX
    uint256 internal constant PURSE = 500e6; // pays for the stock an attacker buys

    address internal whale = makeAddr("whale");
    FlashLoanSale internal attacker;

    function setUp() public override {
        super.setUp();
        _takeAndHedge(); // 40 NVDAx to sell, after hours, and 539 USDC of discount still locked
        attacker = new FlashLoanSale(morpho, vault, swapRouter, key);
        usdc.mint(address(attacker), PURSE);
    }

    // ─── nobody takes a gain, or dodges a loss, by timing a sale ──────────

    /// The hook's after-hours premium is there to pay for buying the short back.
    function test_buyer_paysTheWholePremium() public {
        uint256 lpBefore = _worth(lp);
        uint256 locked = vault.lockedGain();

        attacker.run(CHUNK, usdc.balanceOf(address(morpho)));

        uint256 paid = PURSE - usdc.balanceOf(address(attacker));
        assertEq(nvdax.balanceOf(address(attacker)), CHUNK);
        assertGe(paid, Units.value(CHUNK, CRASH_PX) + PREMIUM, "a flash loan gets the buyer nothing back");
        assertEq(vault.lockedGain(), locked + PREMIUM, "the premium is still in the vault");

        _wait(vault.GAIN_VESTING());
        assertApproxEqAbs(_worth(lp) - lpBefore, locked + PREMIUM, 2, "and goes to the LP who holds the stock");
    }

    /// The same without buying anything: just over the hook's ask, where the bots keep the pool, the vault's own sale
    /// earns 0.74%.
    function test_caller_takesNothingOfAnUnwindsGain() public {
        (, uint256 ask,,) = hook.quote();
        _alignPool(ask * 10_005 / 10_000);
        uint256 idle = usdc.balanceOf(address(vault));
        uint256 locked = vault.lockedGain();
        uint256 lpBefore = _worth(lp);

        attacker.run(0, usdc.balanceOf(address(morpho)));

        uint256 gain = usdc.balanceOf(address(vault)) - idle - Units.value(CHUNK, CRASH_PX);
        assertGt(gain, 2.9e6, "the vault sold 390.86 USDC of stock for 393.76");
        assertLe(usdc.balanceOf(address(attacker)), PURSE, "the caller gets none of it");
        assertApproxEqAbs(vault.lockedGain(), locked + gain, 1);
        assertApproxEqAbs(_worth(lp), lpBefore, 1, "it isn't in the share price yet");
    }

    /// The mirror image, with the pool under the oracle: an LP leaves, makes the vault sell at a loss, and comes back in
    /// the same transaction. The locked discount pays for the loss, so there is nothing to step around.
    function test_lp_cannotStepAroundAnUnwindsLoss() public {
        _alignPool(CRASH_PX * 9960 / 10_000);
        uint256 shares = _deposit(whale, vault.totalAssets()); // half of the vault
        uint256 idle = usdc.balanceOf(address(vault));
        uint256 locked = vault.lockedGain();
        uint256 lpBefore = _worth(lp);

        vm.startPrank(whale);
        uint256 out = vault.redeem(shares, whale, whale);
        vault.unwindStep();
        usdc.approve(address(vault), out);
        vault.deposit(out, whale);
        vm.stopPrank();

        uint256 loss = Units.value(CHUNK, CRASH_PX) - (usdc.balanceOf(address(vault)) - idle);
        assertGt(loss, 2.7e6, "0.4% under the oracle, and the 0.3% pool fee");
        assertApproxEqAbs(vault.lockedGain(), locked - loss, 1);
        assertApproxEqAbs(_worth(lp), lpBefore, 1, "the LP who stayed doesn't pay for the one who stepped out");
    }
}
