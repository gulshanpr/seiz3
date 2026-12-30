// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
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
        uint256 live = _coreRises(_riseOverTheAsk());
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
        _coreRises(bound(riseBps, _riseOverTheAsk(), _maxRiseBps()));
        age = bound(age, 0, gateway.maxStateAge());
        if (age != 0) _nextBlock(age);

        (uint256 capacity, uint256 askNow,,) = hook.quote();
        assertEq(capacity, age <= limit ? full : 0);
        assertEq(askNow, ask, "the ask is still the last snapshot's");

        uint256 stock = vault.inventory();
        wanted = bound(wanted, capacity == 0 ? 1 : full, 2 * full);
        _buy(wanted);
        assertEq(nvdax.balanceOf(buyer), wanted, "the buyer gets all of it either way");
        assertEq(stock - vault.inventory(), capacity, "all the hook offers, or none of it");
    }

    /// Prices move, snapshots come late or not at all, and the buyer picks the moment: whatever the hook sells goes for the
    /// ask of a price HyperCore had within the limit.
    function testFuzz_everySale_isAtARecentCorePrice(uint256 seed) public {
        uint256 limit = hook.maxFillAge();
        uint256 highest = START_PX * (BPS - 2 * _spreadBps()) / BPS; // the pool stays over the ask
        (uint256 seenPx, uint256 seenAt) = (_livePx(), vm.getBlockTimestamp());
        uint256 sales;
        for (uint256 i; i < 24; ++i) {
            seed = uint256(keccak256(abi.encode(seed)));
            core.setPx(_raw(bound(seed, CRASH_PX, highest)));
            _nextBlock(bound(seed >> 64, 1, limit));
            if (seed >> 128 & 3 == 0) {
                core.setMarkPx(_raw(CRASH_PX)); // HyperCore fills every buy-back, so the hook gets to sell again
                _relay(); // now and then the relayer gets a snapshot through, with any buy-back placed
                (seenPx, seenAt) = (_livePx(), vm.getBlockTimestamp());
                (int64 pending,) = _pending();
                if (pending != 0) _sync();
            }
            if (i != 0 && seed >> 192 & 1 == 0) continue; // the buyer waits

            uint256 stock = vault.inventory();
            uint256 offered = gateway.fresh() ? _capacity() : 0; // `quote` reverts then, a swap doesn't
            uint256 wanted = Math.max(offered, Units.fromCoreSize(1, SZ_DEC)); // all there is, or a size unit
            uint256 paid = _buy(wanted);
            if (vault.inventory() == stock) continue;
            ++sales;
            assertEq(stock - vault.inventory(), wanted);
            assertLe(vm.getBlockTimestamp() - seenAt, limit, "sold at an older price");
            assertGe(paid, Units.value(wanted, _leastAsk(seenPx)), "the price and the spread");
        }
        assertGt(sales, 0, "at least the first purchase is in time");
    }

    // ─── what still works ─────────────────────────────────────────────────

    /// A snapshot every `maxFillAge` seconds is enough: the hook never closes.
    function test_snapshotsInTime_keepTheHookOpen() public {
        uint256 full = _capacity();
        for (uint256 i; i < 5; ++i) {
            _nextBlock(hook.maxFillAge());
            assertEq(_capacity(), full, "open to the last second");
            _post(gateway.executedNonce());
        }
    }

    function test_nextSnapshot_opensTheHookAtItsPrice() public {
        uint256 full = _capacity();
        uint256 stock = vault.inventory();
        uint256 live = _coreRises(_riseOverTheAsk());
        _nextBlock(hook.maxFillAge() + 1);
        _alignPool(live * (BPS + 2 * _spreadBps() + 1) / BPS); // over the coming ask; the hook sells nothing on the way
        assertEq(vault.inventory(), stock);

        _post(gateway.executedNonce());
        (uint256 capacity, uint256 ask,,) = hook.quote();
        assertEq(capacity, full);
        assertGe(ask, _leastAsk(live));
        assertGe(_buy(full), Units.value(full, _leastAsk(live)));
        assertEq(vault.inventory(), stock - full, "from the vault");
    }

    /// Only the vault's sale stops: the pool keeps the fee of the market hours, and the vault can still unwind into it.
    function test_oldSnapshot_leavesTheFeeAndTheUnwindAlone() public {
        _alignPool(CRASH_PX);
        _addLiquidity(_poolDepth(), 1000, "crash"); // the crash can end below the range the pool was seeded with
        _post(gateway.executedNonce());
        _nextBlock(Math.max(hook.maxFillAge() + 1, risk.cooldown()));
        assertTrue(gateway.fresh(), "setup: too old for the hook, not for the vault");

        (uint256 capacity,, uint24 fee, bool open) = hook.quote();
        assertEq(capacity, 0);
        assertTrue(open);
        assertEq(fee, hook.settings().feeOpen);

        uint256 stock = vault.inventory();
        vm.prank(keeper);
        vault.unwindStep();
        assertLt(vault.inventory(), stock);
    }

    /// HyperCore's clock may run ahead of the block's: such a snapshot is as recent as they come.
    function testFuzz_snapshotAheadOfTheBlock_isRecent(uint256 ahead) public {
        uint256 full = _capacity();
        _setMaxFillAge(0);
        _nextBlock(1);
        assertEq(_capacity(), 0);

        HyperCoreGateway.Snapshot memory s = _snapshot(gateway.executedNonce());
        s.observedAt += uint64(bound(ahead, 0, 60)); // as far as the gateway allows
        vm.prank(relayer);
        gateway.relay(s);
        assertEq(_capacity(), full);
    }

    // ─── the setting ──────────────────────────────────────────────────────

    /// A limit over the gateway's own changes nothing: its reads revert first, and the swap falls back to the curve.
    function test_maxFillAge_cannotOutliveTheGateway() public {
        uint256 full = _capacity();
        _setMaxFillAge(type(uint32).max);
        _nextBlock(gateway.maxStateAge());
        assertEq(_capacity(), full);

        _nextBlock(1);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, gateway.lastSnapshot().observedAt));
        hook.quote();
        uint256 stock = vault.inventory();
        _buy(full);
        assertEq(vault.inventory(), stock);
    }

    /// The default leaves the relayer's heartbeat while there is stock (10 s) time to land, and is stricter than the vault's limit.
    function test_maxFillAge_default() public view {
        assertGt(hook.maxFillAge(), 10);
        assertLt(hook.maxFillAge(), gateway.maxStateAge());
    }

    function test_setMaxFillAge_onlyOwner() public {
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, buyer));
        hook.setMaxFillAge(1);

        vm.expectEmit(address(hook));
        emit Seiz3HookRemote.MaxFillAgeSet(1);
        _setMaxFillAge(1);
        assertEq(hook.maxFillAge(), 1);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev HyperCore's price goes up by `bps`, and arbitrage takes the pool along. No snapshot shows it yet.
    function _coreRises(uint256 bps) internal returns (uint256 live) {
        core.setPx(_raw(CRASH_PX * (BPS + bps) / BPS));
        live = _livePx();
        _alignPool(live);
    }

    /// @dev The least that takes HyperCore's price over the hook's ask, whose last price step is worth at most a bp.
    function _riseOverTheAsk() internal view returns (uint256) {
        return _spreadBps() + 2;
    }

    /// @dev Back to where the pool was seeded.
    function _maxRiseBps() internal pure returns (uint256) {
        return (START_PX - CRASH_PX) * BPS / CRASH_PX;
    }

    /// @dev HyperCore's price now, snapshot or not. USDC (6 dec) per NVDA.
    function _livePx() internal view returns (uint256) {
        return Units.pxToUsdc(core.oraclePx(), SZ_DEC);
    }

    function _setMaxFillAge(uint32 age) internal {
        vm.prank(owner);
        hook.setMaxFillAge(age);
    }

    /// @dev The least the hook's ask is over the oracle price: its spread, or the buy-back's limit if that is higher.
    function _spreadBps() internal view returns (uint256) {
        return Math.max(hook.settings().spreadOpenBps, risk.get().hedgeCapBps);
    }

    /// @dev The least the hook asks for a whole NVDAx at an oracle price of `px`, in whole steps of that price.
    function _leastAsk(uint256 px) internal view returns (uint256) {
        return Units.pxToUsdc(_raw(px * (BPS + _spreadBps()) / BPS), SZ_DEC);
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
