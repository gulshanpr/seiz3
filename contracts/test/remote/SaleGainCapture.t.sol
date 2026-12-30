// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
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
///         Since finding 26 it can't redeem in the same transaction, so it also tries with money of its own.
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
        uint256 shares = _depositAndSell(nvdaxOut, loan);
        vault.redeem(shares, address(this), address(this));
        usdc.approve(address(morpho), loan);
    }

    /// @notice The same with `capital` of its own: everything but the payment, which `leave` collects.
    function runWithOwn(uint256 nvdaxOut, uint256 capital) external {
        vault.requestWithdraw(_depositAndSell(nvdaxOut, capital));
    }

    /// @notice Collect it, and hand `capital` back to where it came from.
    function leave(uint256 capital) external {
        vault.claimQueued();
        usdc.transfer(msg.sender, capital);
    }

    function _depositAndSell(uint256 nvdaxOut, uint256 assets) internal returns (uint256 shares) {
        usdc.approve(address(vault), assets);
        shares = vault.deposit(assets, address(this));
        if (nvdaxOut == 0) vault.unwindStep();
        else buy(nvdaxOut);
    }

    function buy(uint256 nvdaxOut) public {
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

    /// With stock left, or its buy-back on the way, nobody leaves in the transaction they came in.
    function test_flashLoan_cantLeaveInTimeToRepay() public {
        uint256 loan = usdc.balanceOf(address(morpho));
        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxRedeem.selector);
        attacker.run(CHUNK, loan);

        (, uint256 ask,,) = hook.quote();
        _alignPool(ask * 10_005 / 10_000);
        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxRedeem.selector);
        attacker.run(0, loan);
    }

    /// The hook's after-hours premium is there to pay for buying the short back.
    function test_buyer_paysTheWholePremium() public {
        uint256 lpBefore = _worth(lp);
        uint256 locked = vault.lockedGain();

        uint256 capital = usdc.balanceOf(address(morpho)); // as much as a flash loan would bring
        _sellAround(CHUNK, capital);
        assertEq(vault.lockedGain(), locked + PREMIUM, "the premium is still in the vault");
        _leave(capital);

        uint256 paid = PURSE - usdc.balanceOf(address(attacker));
        assertEq(nvdax.balanceOf(address(attacker)), CHUNK);
        assertGe(paid, Units.value(CHUNK, CRASH_PX) + PREMIUM, "a deposit gets the buyer nothing back");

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

        uint256 capital = usdc.balanceOf(address(morpho));
        _sellAround(0, capital);

        uint256 gain = usdc.balanceOf(address(vault)) - capital - idle - Units.value(CHUNK, CRASH_PX);
        assertGt(gain, 2.9e6, "the vault sold 390.86 USDC of stock for 393.76");
        assertApproxEqAbs(vault.lockedGain(), locked + gain, 1);
        assertApproxEqAbs(_worth(lp), lpBefore, 1, "it isn't in the share price yet");
        _leave(capital);
        assertLe(usdc.balanceOf(address(attacker)), PURSE, "the caller gets none of it");
    }

    /// The mirror image, with the pool under the oracle: an LP leaves, makes the vault sell at a loss, and comes back once
    /// the vault takes deposits again. The locked discount pays for the loss, so there is nothing to step around.
    function test_lp_cannotStepAroundAnUnwindsLoss() public {
        _alignPool(CRASH_PX * 9960 / 10_000);
        uint256 out = _exit(whale, _deposit(whale, vault.totalAssets())); // with half of the vault
        uint256 idle = usdc.balanceOf(address(vault));
        uint256 locked = vault.lockedGain();
        uint256 lpBefore = _worth(lp);

        vm.prank(whale);
        vault.unwindStep();
        assertEq(vault.maxDeposit(whale), 0, "not before the buy-back shows (finding 26)");

        uint256 loss = Units.value(CHUNK, CRASH_PX) - (usdc.balanceOf(address(vault)) - idle);
        assertGt(loss, 2.7e6, "0.4% under the oracle, and the 0.3% pool fee");
        assertApproxEqAbs(vault.lockedGain(), locked - loss, 1);
        assertApproxEqAbs(_worth(lp), lpBefore, 1, "the LP who stayed doesn't pay for the one who stepped out");

        _relay();
        _sync();
        lpBefore = _worth(lp);
        _deposit(whale, out);
        assertApproxEqAbs(_worth(lp), lpBefore, 1, "nor when it comes back");
    }

    /// Any amount, any size and any premium the hook could charge, with the discount anywhere in its day or past it.
    function testFuzz_buyer_paysTheWholePremium(uint256 capital, uint256 size, uint256 spreadBps, uint256 age) public {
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

        capital = bound(capital, 1e6, usdc.balanceOf(address(morpho)));
        _sellAround(size, capital);

        assertEq(vault.inventory(), SEIZE - size);
        uint256 cost = Units.value(size, ask);
        assertApproxEqAbs(vault.lockedGain(), locked + cost - Units.value(size, CRASH_PX), 1, "the premium is locked");
        assertApproxEqAbs(vault.totalAssets(), assets + capital, 2, "and didn't move the share price");
        _leave(capital);
        assertGe(PURSE - usdc.balanceOf(address(attacker)), cost, "no discount on the ask");
    }

    /// Any amount and any pool price `unwindStep` accepts, over the oracle or under it.
    function testFuzz_caller_takesNothingOfAnUnwind(uint256 capital, uint256 poolBps, uint256 age) public {
        _wait(bound(age, 1, 2 days));
        _alignPool(CRASH_PX * bound(poolBps, 9940, 10_149) / 10_000);
        _addLiquidity(_poolDepth(), 1000, "around"); // the lowest of these prices are under the seeded range
        uint256 assets = vault.totalAssets();

        capital = bound(capital, 1e6, usdc.balanceOf(address(morpho)));
        _sellAround(0, capital);

        assertLt(vault.inventory(), SEIZE);
        assertLe(vault.totalAssets(), assets + capital + 2, "a gain doesn't raise the share price");
        if (vault.lockedGain() != 0) {
            assertGe(vault.totalAssets() + 2, assets + capital, "nor a loss lower it while it is paid for");
        }
        _leave(capital);
        assertLe(usdc.balanceOf(address(attacker)), PURSE);
    }

    // ─── it still reaches the LPs ─────────────────────────────────────────

    function test_premium_entersTheSharePriceOverADay() public {
        uint256 period = vault.GAIN_VESTING();
        _wait(period); // the discount is out of the way
        uint256 before = vault.totalAssets();

        vm.expectEmit(address(vault));
        emit ISeiz3Vault.GainLocked(PREMIUM, PREMIUM, vm.getBlockTimestamp() + period);
        attacker.buy(CHUNK);
        assertApproxEqAbs(vault.totalAssets(), before, 1, "the stock leaves at what it was worth");

        for (uint256 quarter = 1; quarter <= 4; ++quarter) {
            _wait(period / 4);
            assertApproxEqAbs(vault.totalAssets(), before + PREMIUM * quarter / 4, 2);
        }
    }

    /// The whole position, every chunk bought with a deposit around it: a day after the last one the LP has the discount
    /// and all twenty premiums. (HyperCore's book is at the oracle here; what a buy-back costs comes off this.)
    function test_wholePosition_allPremiumsGoToTheLp() public {
        uint256 lpBefore = _worth(lp);
        uint256 discount = vault.lockedGain();
        usdc.mint(address(attacker), 20 * PURSE);
        for (uint256 i; i < 20; ++i) {
            _sellAround(CHUNK, 10 * LP_DEPOSIT);
            _leave(10 * LP_DEPOSIT);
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
        attacker.buy(_smallestFill(CRASH_PX));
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

    /// @dev The attacker puts in `capital`, has the vault sell, and asks for its money back, in one transaction.
    function _sellAround(uint256 nvdaxOut, uint256 capital) internal {
        usdc.mint(address(attacker), capital);
        attacker.runWithOwn(nvdaxOut, capital);
    }

    /// @dev It is paid once the relayer has reported. What it then has over its purse came from the other LPs.
    function _leave(uint256 capital) internal {
        _relay();
        attacker.leave(capital);
        assertEq(vault.queued(address(attacker)), 0);
    }

    /// @dev What the next `unwindStep` would lose against the oracle.
    function _lossOfAnUnwind() internal returns (uint256 loss) {
        uint256 snapshot = vm.snapshotState();
        uint256 idle = usdc.balanceOf(address(vault));
        vault.unwindStep();
        loss = Units.value(SEIZE - vault.inventory(), CRASH_PX) - (usdc.balanceOf(address(vault)) - idle);
        vm.revertToState(snapshot);
    }
}
