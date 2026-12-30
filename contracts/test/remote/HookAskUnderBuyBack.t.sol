// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Units} from "../../src/libs/Units.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 24 (.solidity-auditor/runs/20261223-030250/full-report.md): the hook sells at the oracle price
///         plus its spread (0.10% while the stock market is open), and the buy-back it queues may pay up to
///         `hedgeCapBps` (1%) over that price. A HyperCore order fills at the price of whoever it meets, so a seller who
///         holds the cheapest ask there buys from the hook, sells to the buy-back, and keeps the difference.
/// @dev Each test starts with the vault Idle, SEIZE of stock hedged one to one, the stock market open (the small spread)
///      and the pool over the hook's ask. HyperCore's book is played by MockHyperCore's mark price: an order fills there
///      if its limit price allows it. The oracle price never moves, so all the vault loses is the seller's.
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

    /// One purchase, one ask on HyperCore: the seller ends with no NVDA and more USDC, all of it the vault's.
    function test_seller_takesTheGapFromTheVault() public {
        uint256 wanted = _capacity();
        assertGt(wanted, 0, "setup: the hook sells");
        uint256 worth = _vaultWorth();

        uint256 paid = _buy(wanted);
        uint256 got = _sellToTheBuyBack(wanted, _limitPx());

        assertGt(got, paid, "sold for more than it cost");
        assertApproxEqAbs(worth - _vaultWorth(), got - paid, 2, "out of the vault");
        assertEq(vault.pauseFlags(), 0, "and the vault sees nothing wrong with it");
    }

    /// Whatever the spread, as long as it is under the buy-back's limit.
    function testFuzz_seller_takesTheGapFromTheVault(uint256 spreadBps) public {
        _setSpread(bound(spreadBps, 0, risk.get().hedgeCapBps - 1));
        uint256 wanted = _capacity();
        uint256 paid = _buy(wanted);
        assertGt(_sellToTheBuyBack(wanted, _limitPx()), paid);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The highest price the vault's last order pays, raw perp px.
    function _limitPx() internal view returns (uint64) {
        return uint64(gateway.orders(gateway.actionCount()).limitPx / Units.pxToWire(1, SZ_DEC));
    }

    /// @dev The vault's buy-back of `sold` meets the seller's ask at `px`. Returns what the seller gets for it.
    function _sellToTheBuyBack(uint256 sold, uint64 px) internal returns (uint256 got) {
        int64 short = core.szi(hedge);
        core.setMarkPx(px);
        _relay();
        core.setMarkPx(core.oraclePx()); // the rest of the book is still at the oracle price
        _post(gateway.executedNonce());
        _sync();
        assertEq(core.szi(hedge) - short, _coreUnits(sold), "HyperCore filled the buy-back");
        got = Units.value(sold, Units.pxToUsdc(px, SZ_DEC));
    }

    function _setSpread(uint256 bps) internal {
        Seiz3HookRemote.Settings memory s = hook.settings();
        s.spreadOpenBps = uint16(bps);
        vm.prank(owner);
        hook.setSettings(s);
    }

    function _capacity() internal view returns (uint256 capacity) {
        (capacity,,,) = hook.quote();
    }

    /// @dev Everything the vault owns on both chains, at the oracle price.
    function _vaultWorth() internal view returns (uint256) {
        uint256 px = Units.pxToUsdc(core.oraclePx(), SZ_DEC);
        return usdc.balanceOf(address(vault)) + Units.value(vault.inventory(), px) + core.accountValue(hedge);
    }

    /// @dev Buy exactly `nvdaxOut` on the vault's pool. What the hook doesn't sell comes from the curve.
    function _buy(uint256 nvdaxOut) internal returns (uint256 paid) {
        bool zeroForOne = !nvdax0;
        uint256 before = usdc.balanceOf(seller);
        vm.prank(seller);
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
        paid = before - usdc.balanceOf(seller);
    }
}
