// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMorpho} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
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
    uint256 internal constant PREMIUM = 3.92e6; // the hook's 1% after hours on CHUNK at CRASH_PX, up to HyperCore's next price step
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

    /// Any loan, any size and any premium the hook could charge, with the discount anywhere in its day or past it.
    function testFuzz_buyer_paysTheWholePremium(uint256 loan, uint256 size, uint256 spreadBps, uint256 age) public {
        _wait(bound(age, 1, 2 days));
        Seiz3HookRemote.Settings memory h = hook.settings();
        h.spreadClosedBps = uint16(bound(spreadBps, 0, 1100)); // the pool is 11.1% over the oracle
        vm.prank(owner);
        hook.setSettings(h);
        (, uint256 ask,,) = hook.quote();
        // whole Core units: all of it comes from the vault
        size = bound(size, _smallestFill(CRASH_PX) / 1e15, CHUNK / 1e15) * 1e15;
        uint256 assets = vault.totalAssets();
        uint256 locked = vault.lockedGain();

        attacker.run(size, bound(loan, 1e6, usdc.balanceOf(address(morpho))));

        assertEq(vault.inventory(), SEIZE - size);
        uint256 cost = Units.value(size, ask);
        assertGe(PURSE - usdc.balanceOf(address(attacker)), cost, "no discount on the ask");
        assertApproxEqAbs(vault.lockedGain(), locked + cost - Units.value(size, CRASH_PX), 1, "the premium is locked");
        assertApproxEqAbs(vault.totalAssets(), assets, 2, "and didn't move the share price");
    }

    /// Any loan and any pool price `unwindStep` accepts, over the oracle or under it.
    function testFuzz_caller_takesNothingOfAnUnwind(uint256 loan, uint256 poolBps, uint256 age) public {
        _wait(bound(age, 1, 2 days));
        _alignPool(CRASH_PX * bound(poolBps, 9940, 10_149) / 10_000);
        _addLiquidity(_poolDepth(), 1000, "around"); // the lowest of these prices are under the seeded range
        uint256 assets = vault.totalAssets();

        attacker.run(0, bound(loan, 1e6, usdc.balanceOf(address(morpho))));

        assertLt(vault.inventory(), SEIZE);
        assertLe(usdc.balanceOf(address(attacker)), PURSE);
        assertLe(vault.totalAssets(), assets + 2, "a gain doesn't raise the share price");
        if (vault.lockedGain() != 0) {
            assertGe(vault.totalAssets() + 2, assets, "nor a loss lower it while it is paid for");
        }
    }

    // ─── it still reaches the LPs ─────────────────────────────────────────

    function test_premium_entersTheSharePriceOverADay() public {
        uint256 period = vault.GAIN_VESTING();
        _wait(period); // the discount is out of the way
        uint256 before = vault.totalAssets();

        vm.expectEmit(address(vault));
        emit ISeiz3Vault.GainLocked(PREMIUM, PREMIUM, vm.getBlockTimestamp() + period);
        attacker.run(CHUNK, 1e6);
        assertApproxEqAbs(vault.totalAssets(), before, 1, "the stock leaves at what it was worth");

        for (uint256 quarter = 1; quarter <= 4; ++quarter) {
            _wait(period / 4);
            assertApproxEqAbs(vault.totalAssets(), before + PREMIUM * quarter / 4, 2);
        }
    }

    /// The whole position, every chunk bought with a flash loan: a day after the last one the LP has the discount and all
    /// twenty premiums. (HyperCore's book is at the oracle here; what a buy-back costs comes off this.)
    function test_wholePosition_allPremiumsGoToTheLp() public {
        uint256 lpBefore = _worth(lp);
        uint256 discount = vault.lockedGain();
        usdc.mint(address(attacker), 20 * PURSE);
        for (uint256 i; i < 20; ++i) {
            attacker.run(CHUNK, usdc.balanceOf(address(morpho)));
            _relay();
            _sync();
        }
        assertEq(vault.inventory(), 0);
        assertEq(core.szi(hedge), 0);

        _wait(vault.GAIN_VESTING());
        assertApproxEqAbs(_worth(lp) - lpBefore, discount + 20 * PREMIUM, 40);
    }

    /// Anyone can buy a little stock. It must not keep what is already vesting from the LPs.
    function test_smallPurchase_doesNotHoldTheGainsBack() public {
        uint256 end = vm.getBlockTimestamp() + vault.GAIN_VESTING(); // at the latest
        _wait(vault.GAIN_VESTING() / 2);
        uint256 locked = vault.lockedGain();
        attacker.run(_smallestFill(CRASH_PX), 1e6);
        uint256 premium = vault.lockedGain() - locked;
        assertGt(premium, 0);

        _wait(end - vm.getBlockTimestamp());
        uint256 perSecond = locked * 2 / vault.GAIN_VESTING();
        assertLe(vault.lockedGain(), premium + 2 * perSecond, "no more than it paid in, give or take a second or two");
    }

    // ─── a loss is paid for first, and only then felt ─────────────────────

    function test_loss_comesOutOfWhatIsLocked() public {
        _alignPool(CRASH_PX * 9960 / 10_000);
        uint256 locked = vault.lockedGain();
        uint256 loss = _lossOfAnUnwind();
        uint256 assets = vault.totalAssets();

        vm.expectEmit(address(vault));
        emit ISeiz3Vault.LossAbsorbed(loss, locked - loss);
        vault.unwindStep();
        assertApproxEqAbs(vault.totalAssets(), assets, 1);

        _wait(vault.GAIN_VESTING()); // what is left still vests, by the same end
        assertEq(vault.lockedGain(), 0);
        assertApproxEqAbs(vault.totalAssets(), assets + locked - loss, 1);
    }

    /// Two minutes before the last of the discount is released, it can't pay for a chunk sold 0.7% under the oracle.
    function test_loss_beyondWhatIsLockedLowersTheSharePrice() public {
        _wait(vault.GAIN_VESTING() - 120);
        _alignPool(CRASH_PX * 9960 / 10_000);
        uint256 locked = vault.lockedGain();
        uint256 loss = _lossOfAnUnwind();
        assertGt(locked, 0);
        assertGt(loss, locked);
        uint256 assets = vault.totalAssets();

        vm.expectEmit(address(vault));
        emit ISeiz3Vault.LossAbsorbed(loss, 0);
        vault.unwindStep();
        assertApproxEqAbs(vault.totalAssets(), assets - (loss - locked), 1, "by the part that wasn't covered");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev What the next `unwindStep` would lose against the oracle.
    function _lossOfAnUnwind() internal returns (uint256 loss) {
        uint256 snapshot = vm.snapshotState();
        uint256 idle = usdc.balanceOf(address(vault));
        vault.unwindStep();
        loss = Units.value(SEIZE - vault.inventory(), CRASH_PX) - (usdc.balanceOf(address(vault)) - idle);
        vm.revertToState(snapshot);
    }
}
