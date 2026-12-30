// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 28: before a sale the vault and its hook checked that the short is within `maxUnhedged` of the
///         stock, in both directions. When HyperCore closed the short for lack of margin, the stock was left without one,
///         and the check refused every sale. With no margin for a new short either, the stock had no exit. Now only a short
///         that is too big stops a sale.
///         Such a sale needs no buy-back, and waiting for one was what kept the hook to one fill per snapshot. The hook now
///         sees to that itself.
/// @dev No test knows the numbers of one setup: the limit, the dust in the stock and what HyperCore closes are fuzzed, and
///      what to expect is worked out from them. See `_start`.
contract BareStockSaleTest is RemoteBase {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    /// @dev HyperCore closes a position when the account is under half the initial margin at the asset's highest
    ///      leverage: 2.5% at 20x.
    uint256 internal constant MAINTENANCE_BPS = 250;

    address internal stranger = makeAddr("stranger");
    address internal buyer = makeAddr("buyer");

    uint64 internal limit; // maxUnhedged, in Core size units
    uint256 internal chunk; // the same in NVDAx: the most one sale takes
    uint256 internal stock; // what the vault holds at the start
    uint64 internal units; // the same in whole Core size units

    function setUp() public override {
        super.setUp();
        usdc.mint(buyer, 10_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
    }

    // ─── the reported finding ─────────────────────────────────────────────

    /// @dev The price rises until HyperCore closes the short. The account can't carry a new one, so the vault sells the
    ///      stock, and from then on the price is no longer the LPs' problem.
    function test_unwind_sellsTheStockAfterCoreClosedTheShort() public {
        _start(risk.get().maxUnhedged, 0);
        _priceRisesUntilCoreClosesTheShort();
        _syncAs(stranger);
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN() | vault.PAUSE_HEDGE());

        _sellAllByUnwinding();
        _syncAs(stranger);
        assertEq(vault.pauseFlags(), 0, "the vault is flat and opens by itself");

        uint256 before = vault.totalAssets() + vault.lockedGain();
        _setPrice(CRASH_PX);
        assertEq(vault.totalAssets() + vault.lockedGain(), before, "a fall costs the LPs nothing any more");
        assertEq(vault.maxRedeem(lp), vault.balanceOf(lp), "and all of them can leave");
    }

    /// @dev Whatever the limit: chunk by chunk, without an order to HyperCore, and under both pauses.
    function testFuzz_unwind_sellsAllOfTheStockWithoutAShort(uint256 limitSeed, uint256 dust) public {
        _start(bound(limitSeed, SEIZE / UNIT / 20, 2 * SEIZE / UNIT), dust);
        _coreHolds(0, 0);
        _syncAs(stranger);
        _sellAllByUnwinding();
        _syncAs(stranger);
        assertEq(vault.pauseFlags(), 0);
        assertEq(vault.maxRedeem(lp), vault.balanceOf(lp));
    }

    // ─── a short that is too small ────────────────────────────────────────

    /// @dev HyperCore closes any part of the short: a step sells a full chunk, and buys back only what is then over.
    function testFuzz_unwind_aMissingShortNeverStopsASale(uint256 limitSeed, uint256 closed, uint256 dust) public {
        _start(bound(limitSeed, 1, 2 * SEIZE / UNIT), dust);
        closed = bound(closed, 0, units);
        _coreHolds(units - uint64(closed), 0);

        _unwind();
        uint256 sold = limit < units ? limit : units;
        assertEq(vault.inventory(), limit < units ? stock - chunk : 0, "a full chunk, or all there is");
        assertEq(_pendingDelta(), sold > closed ? int64(uint64(sold - closed)) : int64(0));
        assertLe(_overShort(), int64(limit));
    }

    /// @dev Sales bring the stock down to what HyperCore left of the short, and from there both go down together.
    function testFuzz_unwind_endsFlatWhateverCoreClosed(uint256 limitSeed, uint256 closed, uint256 dust) public {
        _start(bound(limitSeed, SEIZE / UNIT / 20, SEIZE / UNIT), dust);
        _coreHolds(units - uint64(bound(closed, 0, units)), 0);
        for (uint256 steps = 1 + units / limit; vault.inventory() != 0; --steps) {
            assertGt(steps, 0, "the unwind converges");
            _unwind();
            assertLe(_overShort(), int64(limit));
            if (_pendingDelta() != 0) _settle();
        }
        _syncAs(stranger);
        assertEq(core.szi(hedge), 0);
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev Less stock needs less margin: once the account can carry a short for the rest, a sync sends it and the vault
    ///      opens, without a top-up.
    function testFuzz_unwind_bringsTheRestWithinReachOfTheMargin(uint256 limitSeed, uint256 value, uint256 dust)
        public
    {
        _start(bound(limitSeed, SEIZE / UNIT / 20, SEIZE / UNIT / 4), dust);
        value = bound(value, _required(2 * uint256(limit) + 1), _required(units) - 1);
        _coreHolds(0, value);
        while (_required(_stockUnits()) > value) _unwind();
        uint64 left = _stockUnits();
        assertGt(left, limit, "setup: enough of it left to need a short");

        _syncAs(stranger);
        assertEq(_pendingDelta(), -int64(left));
        _settle();
        assertEq(vault.confirmedShort(), -int64(left));
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── the hook ─────────────────────────────────────────────────────────

    /// @dev Buyers are the better way out: they pay the ask. The vault takes the hook's word for no part of it.
    function testFuzz_hook_sellsStockThatLostItsShort(uint256 limitSeed, uint256 closed, uint256 dust) public {
        _start(bound(limitSeed, _smallestFillUnits(), SEIZE / UNIT / 3), dust);
        closed = bound(closed, limit + 1, units);
        _coreHolds(units - uint64(closed), 0);
        uint64 orders = gateway.actionCount();

        (uint256 capacity, uint256 ask,,) = hook.quote();
        assertEq(capacity, chunk);
        uint256 cash = usdc.balanceOf(address(vault));
        _buy(chunk);
        assertEq(vault.inventory(), stock - chunk);
        assertGe(usdc.balanceOf(address(vault)) - cash, Units.value(chunk, ask), "at the ask");
        assertEq(gateway.actionCount(), orders, "nothing to buy back");
    }

    /// @dev HyperCore's price rises past the ask, and a buyer who sees it comes back again and again before the next
    ///      snapshot, in one transaction or over all the seconds the hook accepts. It gets one fill, as it does while the
    ///      stock has its short.
    function testFuzz_hook_sellsBareStockOncePerSnapshot(
        uint256 limitSeed,
        uint256 dust,
        uint256 riseBps,
        uint8[6] memory waits
    ) public {
        vm.prank(owner);
        risk.setMarketOpen(true); // the smaller spread
        _start(bound(limitSeed, _smallestFillUnits(), SEIZE / UNIT / uint256(waits.length)), dust);
        _coreHolds(0, 0);
        (, uint256 ask,,) = hook.quote();
        uint256 live = ask * (BPS + bound(riseBps, 1, BPS / 10)) / BPS;
        core.setPx(_raw(live)); // no snapshot of it yet

        uint256 seconds_ = hook.maxFillAge();
        for (uint256 i; i < waits.length; ++i) {
            _buy(chunk);
            uint256 wait = bound(waits[i], 0, seconds_);
            seconds_ -= wait;
            if (wait != 0) _nextBlock(wait);
        }
        assertEq(nvdax.balanceOf(buyer), waits.length * chunk, "the curve serves the rest");
        assertEq(vault.inventory(), stock - chunk, "one fill, not all of the stock");

        _post(gateway.executedNonce());
        _poolFollows();
        (uint256 capacity, uint256 askNow,,) = hook.quote();
        assertEq(capacity, chunk, "the next snapshot opens the hook again");
        assertGe(askNow, live / 10 ** SZ_DEC * 10 ** SZ_DEC, "at the new price");
    }

    /// @dev One fill per snapshot is enough to sell it all.
    function testFuzz_hook_sellsAllOfTheStockWithoutAShort(uint256 limitSeed, uint256 dust) public {
        uint256 smallest = _smallestFillUnits();
        _start(bound(limitSeed, SEIZE / UNIT / 20, 2 * SEIZE / UNIT), dust);
        _coreHolds(0, 0);
        for (uint256 fills = 2 + units / (limit - smallest); _stockUnits() != 0; --fills) {
            assertGt(fills, 0, "it converges");
            _buy(chunk);
            _wait(2);
        }
        assertLt(vault.inventory(), UNIT, "only the dust is left");
        assertEq(_pendingDelta(), 0);
        _syncAs(stranger);
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── what still stops a sale ──────────────────────────────────────────

    /// @dev Stock whose short is on its way is not stock without one: it waits for HyperCore's answer, whatever that is.
    function testFuzz_sale_waitsForTheShortInFlight(uint256 limitSeed, uint256 dust, bool rejected) public {
        _arm(bound(limitSeed, 1, 2 * SEIZE / UNIT), dust);
        _liquidate(stock);
        _poolFollows();
        _expectNoSale(ISeiz3Vault.HedgePending.selector);
        if (rejected) core.setDropNext(1);
        _relay();
        _expectNoSale(ISeiz3Vault.HedgePending.selector);
    }

    /// @dev An owner pause stops it too, also the one that starts a margin move: that margin may be for a new short.
    function testFuzz_sale_waitsForTheOwner(uint256 limitSeed, uint256 dust) public {
        _start(bound(limitSeed, 1, 2 * SEIZE / UNIT), dust);
        _coreHolds(0, 0);
        vm.prank(owner);
        vault.pause();
        _expectNoSale(ISeiz3Vault.VaultPaused.selector);
    }

    // ─── setup ────────────────────────────────────────────────────────────

    /// @dev The vault Idle, with SEIZE of stock less a bit of dust (under one Core size unit, which no order can hedge),
    ///      a short to match, and the pool at a price where the hook and `unwindStep` both sell.
    function _start(uint256 limit_, uint256 dust) internal {
        _arm(limit_, dust);
        _liquidate(stock);
        _settle();
        assertEq(vault.pauseFlags(), 0);
        _poolFollows();
    }

    function _arm(uint256 limit_, uint256 dust) internal {
        limit = uint64(limit_);
        chunk = limit_ * UNIT;
        stock = SEIZE - bound(dust, 0, UNIT - 1);
        units = uint64(stock / UNIT);
        RiskParams.Params memory p = risk.get();
        p.maxUnhedged = limit;
        _setRisk(p);
        _setPrice(CRASH_PX);
    }

    /// @dev The account has no more margin than its short was opened with, and the short loses until HyperCore closes it. A
    ///      sync on the way pauses the vault. The pool follows the price.
    function _priceRisesUntilCoreClosesTheShort() internal {
        uint256 margin = _notional(units) / risk.get().leverage;
        core.forceDexBalance(hedge, uint64(margin));
        uint256 px = (margin + core.entryNtl(hedge)) * BPS / (uint256(units) * (BPS + MAINTENANCE_BPS)) + 1;
        _setPrice(px * 10 ** SZ_DEC);
        _sync();
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN(), "paused while the short is still there");
        assertLt(core.accountValue(hedge), units * px * MAINTENANCE_BPS / BPS, "HyperCore closes it here");
        _coreHolds(0, core.accountValue(hedge));
        _poolFollows();
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Step by step, until there is nothing left. The hedge account is out of margin: no step may need HyperCore.
    function _sellAllByUnwinding() internal {
        uint64 orders = gateway.actionCount();
        uint8 flags = vault.pauseFlags();
        for (uint256 left = stock; left != 0;) {
            _unwind();
            left = left > chunk ? left - chunk : 0;
            assertEq(vault.inventory(), left, "a full chunk, or all there is");
            assertEq(gateway.actionCount(), orders, "nothing to buy back");
            assertEq(vault.pauseFlags(), flags);
        }
    }

    /// @dev One `unwindStep`, as soon as the cooldown allows it.
    function _unwind() internal {
        _wait(risk.cooldown());
        vm.prank(stranger);
        vault.unwindStep();
    }

    function _expectNoSale(bytes4 why) internal {
        _wait(risk.cooldown());
        assertEq(_capacity(), 0);
        vm.expectRevert(why);
        vault.unwindStep();
        vm.prank(address(hook));
        vm.expectRevert(why);
        vault.onHookFill(UNIT, Units.value(UNIT, 2 * CRASH_PX));
    }

    /// @dev Buy exactly `nvdaxOut` on the vault's pool. What the hook doesn't sell comes from the curve.
    function _buy(uint256 nvdaxOut) internal {
        bool zeroForOne = !nvdax0;
        vm.prank(buyer);
        swapRouter.swap(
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

    /// @dev HyperCore handles what the vault sent, and the vault looks at the result.
    function _settle() internal {
        _relay();
        _sync();
    }

    function _syncAs(address who) internal {
        vm.prank(who);
        vault.syncHedge();
    }

    /// @dev The account is short `size`, opened at the current price, and worth `value`; and a snapshot that shows it.
    function _coreHolds(uint64 size, uint256 value) internal {
        core.forcePosition(hedge, -int64(size), size * core.markPx());
        core.forceDexBalance(hedge, uint64(value));
        _post(gateway.executedNonce());
    }

    /// @dev Move the pool just over the hook's ask, which is within the vault's band, and add liquidity there. This swap
    ///      isn't a buyer: the hook sells it nothing.
    function _poolFollows() internal {
        (, uint256 ask,,) = hook.quote();
        _setFills(false);
        _alignPool(ask + 1e4);
        _setFills(true);
        _addLiquidity(_poolDepth(), 1000, "followed");
    }

    function _setFills(bool enabled) internal {
        Seiz3HookRemote.Settings memory s = hook.settings();
        s.fillsEnabled = enabled;
        vm.prank(owner);
        hook.setSettings(s);
    }

    /// @dev What the hook offers a buyer right now.
    function _capacity() internal view returns (uint256 capacity) {
        (capacity,,,) = hook.quote();
    }

    function _smallestFillUnits() internal view returns (uint256) {
        return _smallestFill(CRASH_PX) / UNIT;
    }

    function _stockUnits() internal view returns (uint64) {
        return uint64(vault.inventory() / UNIT);
    }

    /// @dev How far HyperCore's short is over the vault's stock, in Core size units.
    function _overShort() internal view returns (int64) {
        return -core.szi(hedge) - int64(_stockUnits());
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }

    /// @dev USDC value of `size` Core size units at the Core oracle price.
    function _notional(uint256 size) internal view returns (uint256) {
        return Units.value(size * UNIT, uint256(core.oraclePx()) * 10 ** SZ_DEC);
    }

    /// @dev The margin under which a short of `size` pauses the vault.
    function _required(uint256 size) internal view returns (uint256) {
        RiskParams.Params memory p = risk.get();
        return _notional(size) * (BPS + p.marginBufferBps) / (uint256(p.leverage) * BPS);
    }
}
