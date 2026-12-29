// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 19 (.solidity-auditor/runs/20261223-030250/full-report.md): the hook priced its ask from the
///         gateway's last snapshot, however old, up to `maxStateAge`. HyperCore's price is public, so a buyer who saw it
///         rise past the ask bought the vault's stock under its value before the next snapshot landed. Now the hook sells
///         only on a snapshot at most `maxFillAge` old, and the curve serves the buyer the rest of the time.
/// @dev Each test starts with the vault Idle, SEIZE of stock hedged one to one, the stock market open (the small spread)
///      and a snapshot from this very second. Prices and ages come from the setup and the contracts, so the tests hold
///      for any of them.
contract StaleHookPriceTest is RemoteBase {
    uint256 internal constant BPS = 10_000;

    address internal buyer = makeAddr("buyer");

    function setUp() public override {
        super.setUp();
        usdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        vm.prank(owner);
        risk.setMarketOpen(true);
        _takeAndHedge();
        _post(gateway.executedNonce());
    }

    // ─── a rise that no snapshot shows yet ────────────────────────────────

    function test_oldSnapshot_theBuyerPaysTheCurveAndTheVaultLosesNothing() public {
        uint256 wanted = _capacity();
        assertGt(wanted, 0, "setup: the hook sells");
        uint256 live = _coreRises(_riseTheBuyBackFollows());
        _nextBlock(hook.maxFillAge() + 1);
        uint256 worth = _vaultWorth(live);
        uint256 stock = vault.inventory();

        assertEq(_capacity(), 0, "the hook stopped selling");
        uint256 paid = _buy(wanted);
        assertGe(paid, Units.value(wanted, live), "no less than it is worth on HyperCore");
        assertEq(vault.inventory(), stock, "none of it from the vault");
        (int64 pending,) = _pending();
        assertEq(pending, 0, "nothing to buy back");
        assertEq(_vaultWorth(live), worth);
    }

    /// Whatever the limit, the age and the rise: a full fill up to the limit, and not a unit past it.
    function testFuzz_hookFill_sellsOnlyOnARecentSnapshot(uint32 limit, uint256 age, uint256 riseBps, uint256 wanted)
        public
    {
        (uint256 full, uint256 ask,,) = hook.quote();
        limit = uint32(bound(limit, 0, gateway.maxStateAge()));
        _setMaxFillAge(limit);
        _coreRises(bound(riseBps, _spreadBps() + 1, _maxRiseBps()));
        age = bound(age, 0, gateway.maxStateAge());
        if (age != 0) _nextBlock(age);

        (uint256 capacity, uint256 askNow,,) = hook.quote();
        assertEq(capacity, age <= limit ? full : 0);
        assertEq(askNow, ask, "the ask is still the last snapshot's");

        uint256 stock = vault.inventory();
        wanted = bound(wanted, 1, 2 * full);
        _buy(wanted);
        assertEq(nvdax.balanceOf(buyer), wanted, "the buyer gets all of it either way");
        uint256 sold = Units.fromCoreSize(Units.toCoreSize(Math.min(wanted, capacity), SZ_DEC), SZ_DEC);
        assertEq(stock - vault.inventory(), sold);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev HyperCore's price goes up by `bps`, and arbitrage takes the pool along. No snapshot shows it yet.
    function _coreRises(uint256 bps) internal returns (uint256 live) {
        live = CRASH_PX * (BPS + bps) / BPS;
        core.setPx(_raw(live));
        live = uint256(core.oraclePx()) * 10 ** SZ_DEC; // on HyperCore's price grid
        _alignPool(live);
    }

    /// @dev Over the hook's ask, and still under the limit price of the buy-back, so that one fills.
    function _riseTheBuyBackFollows() internal view returns (uint256) {
        return (_spreadBps() + risk.get().hedgeCapBps) / 2;
    }

    /// @dev Back to where the pool was seeded.
    function _maxRiseBps() internal pure returns (uint256) {
        return (START_PX - CRASH_PX) * BPS / CRASH_PX;
    }

    function _setMaxFillAge(uint32 age) internal {
        vm.prank(owner);
        hook.setMaxFillAge(age);
    }

    function _spreadBps() internal view returns (uint256) {
        return hook.settings().spreadOpenBps;
    }

    function _capacity() internal view returns (uint256 capacity) {
        (capacity,,,) = hook.quote();
    }

    /// @dev Everything the vault owns on both chains, at HyperCore's live price instead of the snapshot's.
    function _vaultWorth(uint256 live) internal view returns (uint256) {
        return usdc.balanceOf(address(vault)) + Units.value(vault.inventory(), live) + core.accountValue(hedge);
    }

    /// @dev Buy exactly `nvdaxOut` on the vault's pool. What the hook doesn't sell comes from the curve.
    function _buy(uint256 nvdaxOut) internal returns (uint256 paid) {
        bool zeroForOne = !nvdax0;
        uint256 before = usdc.balanceOf(buyer);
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
        paid = before - usdc.balanceOf(buyer);
    }
}
