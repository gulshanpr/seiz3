// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 24 (.solidity-auditor/runs/20261223-030250/full-report.md): the hook sells at the oracle price
///         plus its spread (0.10% while the stock market is open), and the buy-back it queues may pay up to
///         `hedgeCapBps` (1%) over that price. A HyperCore order fills at the price of whoever it meets, so a seller who
///         held the cheapest ask there bought from the hook, sold to the buy-back, and kept the difference: 3.53 USDC on
///         2 NVDA here. Now the hook's ask is never under the buy-back's limit price.
/// @dev Each test starts with the vault Idle, SEIZE of stock hedged one to one, the stock market open (the small spread)
///      and the pool over the hook's ask. HyperCore's book is played by MockHyperCore's mark price: an order fills there
///      if its limit price allows it. The oracle price stays put, so all the vault could lose is the seller's.
///      Prices and limits come from the setup and from the order the vault sent, so the tests hold for any of them.
contract HookAskUnderBuyBackTest is RemoteBase {
    uint256 internal constant BPS = 10_000;

    address internal seller = makeAddr("seller"); // buys from the hook, and has the cheapest ask on HyperCore

    function setUp() public override {
        super.setUp();
        usdc.mint(seller, 1_000_000e6);
        vm.prank(seller);
        usdc.approve(address(swapRouter), type(uint256).max);
        vm.prank(owner);
        risk.setMarketOpen(true);
        _takeAndHedge();
        _post(gateway.executedNonce());
    }

    // ─── a HyperCore seller has nothing to take ───────────────────────────

    /// One purchase, one ask on HyperCore: the seller ends with no NVDA and no more USDC than before.
    function test_seller_gainsNothing() public {
        uint256 wanted = _capacity();
        assertGt(wanted, 0, "setup: the hook sells");
        uint256 worth = _vaultWorth();

        uint256 paid = _buy(wanted);
        uint256 got = _sellToTheBuyBack(wanted, _limitPx());

        assertLe(got, paid, "sold for no more than it cost");
        assertGe(_vaultWorth(), worth, "the vault lost nothing");
    }

    /// After the bell the spread and the buy-back's limit are both 1%, but the limit is rounded up to HyperCore's price
    /// grid. That last step isn't the seller's either.
    function test_seller_gainsNothingAfterTheBell() public {
        _setMarketOpen(false);
        uint256 wanted = _capacity();
        assertGt(wanted, 0, "setup: the hook sells");
        uint256 paid = _buy(wanted);
        assertLe(_sellToTheBuyBack(wanted, _limitPx()), paid);
    }

    /// Any price, spread, limit and market hours, any purchase, by amount of stock or of USDC: the vault gets at least
    /// what the buy-back may cost.
    function testFuzz_hookFill_paysForItsBuyBack(
        uint256 px,
        uint256 spreadBps,
        uint256 capBps,
        bool open,
        uint256 wanted,
        bool exactIn
    ) public {
        _anySetup(px, spreadBps, capBps, open);
        (uint256 capacity, uint256 ask,,) = hook.quote();
        assertGt(capacity, 0, "setup: the hook sells");
        wanted = bound(wanted, _smallestFill(_px()), 2 * capacity);
        uint256 stock = vault.inventory();
        uint256 idle = usdc.balanceOf(address(vault));

        if (exactIn) _swap(-int256(Math.mulDiv(wanted, ask, 1e18, Math.Rounding.Ceil)));
        else _swap(int256(wanted));
        uint256 sold = stock - vault.inventory();
        assertGt(sold, 0, "sold by the vault");
        uint256 cost = Math.mulDiv(sold, _limitUsdc(), 1e18, Math.Rounding.Ceil);
        assertGe(usdc.balanceOf(address(vault)) - idle, cost);
    }

    /// Purchase after purchase, with asks on HyperCore anywhere from the oracle price to past the limit, and any part of
    /// each buy-back filled: the vault never has less than it started with, and on top of that it still has what buying
    /// back the rest may cost.
    function testFuzz_rounds_neverCostTheVault(
        uint256[8] memory wanted,
        uint256[8] memory askBps,
        uint256[8] memory fillBps
    ) public {
        uint256 capBps = risk.get().hedgeCapBps;
        uint256 smallest = _smallestFill(_px());
        uint256 start = _vaultWorth();
        for (uint256 i; i < wanted.length; ++i) {
            uint256 stock = vault.inventory();
            uint256 offered = _capacity();
            _buy(bound(wanted[i], smallest, 2 * Math.max(offered, smallest)));
            assertEq(vault.inventory() < stock, offered != 0, "the vault sells whenever the hook offers");

            core.setFillBps(uint16(bound(fillBps[i], 0, BPS)));
            // under the limit, right at it (the worst for the vault), or over it
            uint256 over = bound(askBps[i], 0, 2 * capBps);
            (int64 delta,) = _pending();
            _relayInto(delta != 0 && over >= capBps && over % 4 != 0 ? _limitPx() : _raw(_px() * (BPS + over) / BPS));
            int64 overShort = -core.szi(hedge) - _coreUnits(vault.inventory());
            uint256 rest = Units.fromCoreSize(uint64(overShort), SZ_DEC);
            assertGe(_vaultWorth(), start + Units.value(rest, _limitUsdc() - _px()));
        }
        assertLt(vault.inventory(), SEIZE, "at least the first purchase");
    }

    // ─── what the ask is ──────────────────────────────────────────────────

    /// The higher of the two, to the unit: the owner's spread still counts once it is over the buy-back's limit, and the
    /// hook asks for no more than either of them needs.
    function testFuzz_ask_isTheSpreadOrTheBuyBacksLimit(uint256 px, uint256 spreadBps, uint256 capBps, bool open)
        public
    {
        _anySetup(px, spreadBps, capBps, open);
        Seiz3HookRemote.Settings memory s = hook.settings();
        (uint256 capacity, uint256 ask,, bool isOpen) = hook.quote();
        assertEq(isOpen, open);
        uint256 withSpread =
            Math.mulDiv(_px(), BPS + (open ? s.spreadOpenBps : s.spreadClosedBps), BPS, Math.Rounding.Ceil);

        _buy(capacity);
        assertEq(ask, Math.max(withSpread, _limitUsdc()));
    }

    /// The owner can still sell closer to the oracle price, by having the vault buy back closer to it too.
    function test_ask_isTheSpreadAgainWithALowerLimit() public {
        uint256 spreadBps = hook.settings().spreadOpenBps;
        (, uint256 askBefore,,) = hook.quote();
        _setCap(spreadBps / 2);

        (, uint256 ask,,) = hook.quote();
        assertLt(ask, askBefore);
        assertEq(ask, Math.mulDiv(_px(), BPS + spreadBps, BPS, Math.Rounding.Ceil));
        uint256 wanted = _capacity();
        uint256 paid = _buy(wanted);
        assertLe(_sellToTheBuyBack(wanted, _limitPx()), paid);
    }

    /// With the pool over the oracle price but under the buy-back's limit, where the hook used to sell, the curve serves
    /// the buyer, and the vault can still unwind there.
    function test_poolUnderTheBuyBacksLimit_leavesTheBuyerToTheCurve() public {
        uint256 capBps = risk.get().hedgeCapBps;
        _alignPool(_px() * (BPS + (hook.settings().spreadOpenBps + capBps) / 2) / BPS);
        _addLiquidity(_poolDepth(), 1000, "crash"); // the crash can end below the range the pool was seeded with
        uint256 stock = vault.inventory();
        uint64 orders = gateway.actionCount();

        assertEq(_capacity(), 0);
        uint256 wanted = Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
        _buy(wanted);
        assertEq(nvdax.balanceOf(seller), wanted, "the buyer gets all of it");
        assertEq(vault.inventory(), stock, "none of it from the vault");
        assertEq(gateway.actionCount(), orders, "nothing to buy back");

        _wait(risk.cooldown());
        vm.prank(keeper);
        vault.unwindStep();
        assertLt(vault.inventory(), stock);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Any oracle price under the pool's, and any spread and limit that leave the ask under it.
    function _anySetup(uint256 px, uint256 spreadBps, uint256 capBps, bool open) internal {
        px = bound(px, START_PX / 4, START_PX * (BPS - 10) / BPS);
        _setPrice(px / 10 ** SZ_DEC * 10 ** SZ_DEC);
        uint256 most = Math.min(START_PX * BPS / px - BPS - 2, BPS - 1); // HyperCore's last price step is at most a bp
        _setCap(bound(capBps, 0, most));
        _setMarketOpen(open);
        Seiz3HookRemote.Settings memory s = hook.settings();
        // the spread of the other market hours is far off, so a mix-up of the two shows
        uint16 spread = uint16(bound(spreadBps, 0, most));
        (s.spreadOpenBps, s.spreadClosedBps) = open ? (spread, uint16(BPS - 1)) : (uint16(BPS - 1), spread);
        _setSettings(s);
    }

    /// @dev The oracle price, USDC (6 dec) per NVDA.
    function _px() internal view returns (uint256) {
        return Units.pxToUsdc(core.oraclePx(), SZ_DEC);
    }

    /// @dev The highest price the vault's last order pays, raw perp px.
    function _limitPx() internal view returns (uint64) {
        return uint64(gateway.orders(gateway.actionCount()).limitPx / Units.pxToWire(1, SZ_DEC));
    }

    /// @dev The same in USDC (6 dec) per NVDA.
    function _limitUsdc() internal view returns (uint256) {
        assertTrue(gateway.orders(gateway.actionCount()).isBuy, "the last order is a buy-back");
        return Units.pxToUsdc(_limitPx(), SZ_DEC);
    }

    /// @dev The vault's buy-back of `sold` meets the seller's ask at `px`. Returns what the seller gets for it.
    function _sellToTheBuyBack(uint256 sold, uint64 px) internal returns (uint256 got) {
        int64 short = core.szi(hedge);
        _relayInto(px);
        assertEq(core.szi(hedge) - short, _coreUnits(sold), "HyperCore filled the buy-back");
        got = Units.value(sold, Units.pxToUsdc(px, SZ_DEC));
    }

    /// @dev The relayer places the order in flight, with the cheapest ask on HyperCore at `px`, and the keeper syncs.
    function _relayInto(uint64 px) internal {
        core.setMarkPx(px);
        _relay();
        core.setMarkPx(core.oraclePx()); // the rest of the book is still at the oracle price
        _post(gateway.executedNonce());
        _sync();
    }

    function _setSettings(Seiz3HookRemote.Settings memory s) internal {
        vm.prank(owner);
        hook.setSettings(s);
    }

    function _setCap(uint256 bps) internal {
        RiskParams.Params memory p = risk.params();
        p.hedgeCapBps = uint16(bps);
        _setRisk(p);
    }

    function _setMarketOpen(bool open) internal {
        vm.prank(owner);
        risk.setMarketOpen(open);
    }

    function _capacity() internal view returns (uint256 capacity) {
        (capacity,,,) = hook.quote();
    }

    /// @dev Everything the vault owns on both chains, at the oracle price.
    function _vaultWorth() internal view returns (uint256) {
        return usdc.balanceOf(address(vault)) + Units.value(vault.inventory(), _px()) + core.accountValue(hedge);
    }

    /// @dev Buy exactly `nvdaxOut` on the vault's pool. What the hook doesn't sell comes from the curve.
    function _buy(uint256 nvdaxOut) internal returns (uint256 paid) {
        uint256 before = usdc.balanceOf(seller);
        _swap(int256(nvdaxOut));
        paid = before - usdc.balanceOf(seller);
    }

    /// @dev Positive: NVDAx to get. Negative: USDC to spend.
    function _swap(int256 amountSpecified) internal {
        bool zeroForOne = !nvdax0;
        vm.prank(seller);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
