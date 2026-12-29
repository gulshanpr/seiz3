// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {HedgeLib} from "../../src/libs/HedgeLib.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {Seiz3VaultRemote} from "../../src/remote/Seiz3VaultRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The attacker: a buyer who wants a buy-back in flight whenever the vault might liquidate.
contract RivalBuyer {
    Seiz3VaultRemote internal immutable vault;
    PoolSwapTest internal immutable router;
    bool internal immutable zeroForOne; // USDC → NVDAx
    PoolKey internal key;

    constructor(Seiz3VaultRemote vault_, PoolSwapTest router_, PoolKey memory key_) {
        vault = vault_;
        router = router_;
        key = key_;
        zeroForOne = !vault_.nvdaxIsCurrency0();
        vault_.usdc().approve(address(router_), type(uint256).max);
    }

    /// @notice Buy exactly `nvdaxOut` on the vault's pool.
    function buy(uint256 nvdaxOut) public {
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

    /// @notice Confirm the last buy-back and start the next one in one transaction, so no block shows the vault Idle.
    function syncAndBuy(uint256 nvdaxOut) external {
        vault.syncHedge();
        buy(nvdaxOut);
    }
}

/// @notice Audit finding 02: a dust purchase from the hook puts a buy-back in flight, and the vault used to refuse every
///         liquidation until that was confirmed, so the buyer could take the position and its bonus on Morpho instead.
///         A buy-back no longer holds a liquidation back; a bigger short in flight still does (SmallLiquidation.t.sol).
/// @dev Each test starts with the vault Idle, 40 NVDA of hedged stock on hand and a second borrower under water.
contract LiquidateDuringBuyBackTest is RemoteBase {
    uint256 internal constant DUST = 1e15; // one Core size unit: 0.001 NVDA, about $0.20
    uint256 internal constant MIN_UNITS = 62; // the smallest liquidation at CRASH_PX: 0.062 NVDA, $12.12

    address internal borrower2 = makeAddr("borrower2");
    RivalBuyer internal rival;

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        rival = new RivalBuyer(vault, swapRouter, key);
        usdc.mint(address(rival), 1_000_000e6);
        _takeAndHedge();
    }

    // ─── the attack no longer keeps the vault out ─────────────────────────

    function test_liquidate_rightAfterADustPurchase() public {
        rival.buy(DUST);
        assertEq(_pendingDelta(), 1, "a buy-back of one size unit is in flight");

        uint256 idle = usdc.balanceOf(address(vault));
        _liquidateSecond(SEIZE);
        uint256 repaid = idle - usdc.balanceOf(address(vault));

        assertGt(Units.value(SEIZE, CRASH_PX) - repaid, 500e6, "the vault earns the bonus, not the buyer");
        assertEq(vault.inventory(), SEIZE - DUST + SEIZE);
        assertEq(_pendingDelta(), -40_000, "the hedge in flight is now the short");
    }

    /// @dev `syncHedge` is open to anyone, so the buyer can keep the vault from ever being Idle. It liquidates anyway.
    function test_liquidate_whileABuyerAlwaysKeepsABuyBackInFlight() public {
        rival.buy(DUST);
        for (uint256 i; i < 10; ++i) {
            assertGt(_pendingDelta(), 0, "a buy-back is in flight");
            if (i % 2 == 1) _relay(); // every other round it is filled already, and only the sync is missing
            _liquidateSecond(1e18);
            _relay();
            rival.syncAndBuy(DUST);
        }
        assertEq(vault.inventory(), SEIZE + 10e18 - 11 * DUST);
    }

    function test_liquidate_rightAfterAnUnwindStep() public {
        _alignPool(CRASH_PX);
        vault.unwindStep(); // open to anyone, and starts a buy-back like a purchase does
        assertEq(_pendingDelta(), 2000);

        _liquidateSecond(SEIZE);
        assertEq(vault.inventory(), SEIZE - 2e18 + SEIZE);
    }

    // ─── what still waits ─────────────────────────────────────────────────

    function test_liquidate_waitsForABiggerShortInFlight() public {
        rival.buy(DUST);
        _liquidateSecond(1e18);

        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.HedgePending.selector);
        vault.liquidate(market, borrower2, 1e18 - DUST);

        _relay();
        _sync();
        _liquidateSecond(1e18 - DUST);
    }

    function test_sales_waitForABuyBackAndForAShort() public {
        rival.buy(DUST);
        _assertCannotSell();
        _liquidateSecond(SEIZE);
        _assertCannotSell();
    }

    // ─── both orders settle ───────────────────────────────────────────────

    function test_syncHedge_confirmsTheBuyBackAndTheShortTogether() public {
        rival.buy(1.5e18);
        uint128 buyBackCloid = HedgeLib.makeCloid(vault.hedgeId(), 1);
        _liquidateSecond(SEIZE);

        uint64 n = gateway.actionCount();
        HyperCoreGateway.Order memory buyBack = gateway.orders(n - 1);
        assertTrue(buyBack.isBuy && buyBack.reduceOnly);
        assertEq(buyBack.cloid, buyBackCloid, "the buy-back is still queued, ahead of the short");
        HyperCoreGateway.Order memory short_ = gateway.orders(n);
        assertFalse(short_.isBuy);
        assertEq(short_.cloid, HedgeLib.makeCloid(vault.hedgeId(), 1));
        assertNotEq(short_.cloid, buyBack.cloid, "HyperCore sees two orders");

        _relay();
        assertEq(core.szi(hedge), -78_500, "40 - 1.5 + 40 NVDA");
        vm.expectEmit(address(vault));
        emit ISeiz3Vault.HedgeConfirmed(-78_500, -78_500);
        _sync();
        assertEq(vault.confirmedShort(), -78_500);
        assertEq(uint8(vault.hedgeState()), uint8(ISeiz3Vault.HedgeState.Idle));
    }

    function test_syncHedge_waitsForBothOrders() public {
        rival.buy(1.5e18);
        _liquidateSecond(SEIZE);
        uint64 n = gateway.actionCount();
        _placeAndFill(n - 1, 10_000);
        _nextBlock(60); // long past orderDelaySec
        _post(n - 1); // the relayer has only got to the buy-back

        assertFalse(vault.canSync());
        vm.expectRevert(ISeiz3Vault.TooEarly.selector);
        vault.syncHedge();

        _relay();
        assertTrue(vault.canSync());
        _sync();
        assertEq(vault.confirmedShort(), -78_500);
    }

    /// @dev HyperCore may fill, part-fill or reject each order on its own. Nothing remembers the buy-back once the short
    ///      takes its place, and nothing has to: the sync aims at the stock, and one more order gets there.
    function testFuzz_syncHedge_healsWhateverTheTwoOrdersFilled(
        uint256 sold,
        uint256 seized,
        uint256 buyBackFillBps,
        uint256 shortFillBps
    ) public {
        sold = bound(sold, 1, 2000) * DUST; // one fill sells at most maxUnhedged
        seized = bound(seized, MIN_UNITS, 40_000) * DUST;
        rival.buy(sold);
        _liquidateSecond(seized);

        uint64 n = gateway.actionCount();
        _placeAndFill(n - 1, bound(buyBackFillBps, 0, 10_000));
        _placeAndFill(n, bound(shortFillBps, 0, 10_000));
        core.setFillBps(10_000);
        _nextBlock(5);
        _post(n);

        int64 target = -_coreUnits(vault.inventory());
        int64 gap = target - core.szi(hedge);
        assertGe(gap, -_coreUnits(seized), "never more stock unhedged than this liquidation bought");
        assertLe(gap, _coreUnits(sold), "never more short left over than this sale freed");

        _sync();
        if (_pendingDelta() != 0) {
            assertEq(_pendingDelta(), gap, "asks for exactly what is missing");
            _relay();
            _sync();
        }
        assertEq(_pendingDelta(), 0, "settled");
        assertEq(vault.confirmedShort(), core.szi(hedge));
        assertLe(_abs(target - core.szi(hedge)), risk.get().maxUnhedged);
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── margin ───────────────────────────────────────────────────────────

    /// @dev The buy-back may never fill, so the short it is closing needs margin next to the new one.
    function test_liquidate_needsMarginForTheShortBeingBoughtBack() public {
        RiskParams.Params memory r = risk.get();
        uint256 notional = Units.value(79e18, CRASH_PX);
        uint256 marginFor79 = notional * (10_000 + r.marginBufferBps) / (uint256(r.leverage) * 10_000);
        core.forceDexBalance(hedge, uint64(marginFor79));
        _post(gateway.executedNonce());
        rival.buy(2e18);

        // 38 + 40 NVDA would fit, but HyperCore still shows a short of 40
        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.LowMargin.selector);
        vault.liquidate(market, borrower2, SEIZE);

        _liquidateSecond(39e18);
        core.setDropNext(1); // HyperCore rejects the buy-back
        _relay();
        _sync();
        assertEq(core.szi(hedge), -79_000);
        assertEq(vault.pauseFlags(), 0, "the account carries both");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _liquidateSecond(uint256 seized) internal {
        vm.prank(keeper);
        vault.liquidate(market, borrower2, seized);
    }

    function _assertCannotSell() internal {
        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, 0, "the hook sends buyers to the curve");
        vm.prank(address(hook));
        vm.expectRevert(ISeiz3Vault.HedgePending.selector);
        vault.onHookFill(DUST, 1e6);
        vm.expectRevert(ISeiz3Vault.HedgePending.selector);
        vault.unwindStep();
    }

    function _placeAndFill(uint64 nonce, uint256 fillBps) internal {
        core.setFillBps(uint16(fillBps));
        _place(nonce);
        core.processBlock();
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }
}
