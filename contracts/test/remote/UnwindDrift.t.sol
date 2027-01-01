// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 09: `unwindStep` checked the hedge only as it stood before the sale. A short already
///         `maxUnhedged` over the stock passed, and the sale then added up to `maxUnhedged` more. Now a step sells only
///         what keeps the short within the limit, and at the limit it buys the short back instead of selling.
/// @dev No test knows the numbers of one setup: the limit and the dust in the stock are fuzzed, and what to expect is
///      worked out from them, from RemoteBase's constants and from the risk parameters. See `_start`.
contract UnwindDriftTest is RemoteBase {
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant RANGE_BPS = 1000; // how far the pool's liquidity reaches on each side of the price

    int64 internal limit; // maxUnhedged, in Core size units
    uint256 internal chunk; // the same in NVDAx: the most one step sells
    uint256 internal stock; // what the vault holds at the start
    uint256 internal maxImpact; // maxImpactBps as deployed

    /// @dev Next to nothing: `_start` adds the liquidity a test needs, where it needs it.
    function _poolDepth() internal pure override returns (uint256) {
        return 1e6;
    }

    // ─── the short no longer ends up twice the limit over the stock ───────

    /// @dev HyperCore rejects one buy-back (an IOC order that finds no ask). The sync accepts the whole chunk that
    ///      leaves, since it is within the limit. The next step used to sell another chunk on top.
    function testFuzz_unwind_atTheLimitBuysTheShortBackInsteadOfSelling(uint256 limitSeed, uint256 dust) public {
        _start(_anyLimit(limitSeed), dust);
        _unwind();
        core.setDropNext(1);
        _settle();
        assertEq(_overShort(), limit, "at the limit, and the vault calls that hedged");
        assertEq(_pendingDelta(), 0);

        uint256 usdcBefore = usdc.balanceOf(address(vault));
        uint256 assetsBefore = vault.totalAssets() + vault.lockedGain();
        _unwind();
        assertEq(vault.inventory(), stock - chunk, "nothing sold");
        assertEq(usdc.balanceOf(address(vault)), usdcBefore);
        assertEq(vault.totalAssets() + vault.lockedGain(), assetsBefore, "only vesting moves the share price");
        assertEq(_overShort(), limit, "not a unit further");
        HyperCoreGateway.Order memory o = gateway.orders(gateway.actionCount());
        assertTrue(o.isBuy && o.reduceOnly);
        assertEq(_pendingDelta(), limit, "the whole leftover is on its way back");

        _settle();
        assertEq(_overShort(), 0, "the short matches the stock again");
        _unwind();
        assertEq(vault.inventory(), stock - 2 * chunk, "and the next step sells a full chunk");
    }

    /// @dev HyperCore fills part of a buy-back: the next step sells the part there is room for, and one order buys back
    ///      both.
    function testFuzz_unwind_sellsTheRoomThatIsLeft(uint256 limitSeed, uint256 dust, uint256 fillBps) public {
        _start(_anyLimit(limitSeed), dust);
        _unwind();
        // at least one unit of the buy-back fills, and at least one doesn't
        core.setFillBps(uint16(bound(fillBps, (10_000 + uint64(limit) - 1) / uint64(limit), 9999)));
        _settle();
        int64 leftover = _overShort();
        assertGt(leftover, 0);
        assertLt(leftover, limit);

        _unwind();
        assertEq(vault.inventory(), stock - chunk - _nvdax(limit - leftover), "it sells the room, no more, no less");
        assertEq(_overShort(), limit, "up to the limit, not past it");
        assertEq(_pendingDelta(), limit);

        core.setFillBps(10_000);
        _settle();
        assertEq(_overShort(), 0);
    }

    // ─── where the limit is ───────────────────────────────────────────────

    /// @dev One Core size unit decides.
    function testFuzz_unwind_limitIsExact(uint256 limitSeed, uint256 dust) public {
        _start(_anyLimit(limitSeed), dust);
        uint256 clean = vm.snapshotState();

        _forceOverShort(limit - 1);
        _unwind();
        assertEq(vault.inventory(), stock - UNIT, "one unit of room, one unit sold");
        assertEq(_overShort(), limit);
        vm.revertToState(clean);

        _forceOverShort(limit);
        _unwind();
        assertEq(vault.inventory(), stock, "no room, nothing sold");
        assertEq(_pendingDelta(), limit);
        vm.revertToState(clean);

        _forceOverShort(limit + 1);
        _expectUnwindRefused(ISeiz3Vault.HedgeDrift.selector);
        _sync(); // past the limit `syncHedge` buys it back itself
        assertEq(_pendingDelta(), limit + 1);
    }

    /// @dev A sale brings a short that is too small closer to the stock, so nothing changes there, past the limit either
    ///      (audit finding 28, BareStockSale.t.sol).
    function testFuzz_unwind_sellsAFullChunkWhileTheShortIsTooSmall(uint256 limitSeed, uint256 dust) public {
        _start(_anyLimit(limitSeed), dust);
        _forceOverShort(-limit);
        _unwind();
        assertEq(vault.inventory(), stock - chunk);
        assertEq(_overShort(), 0);
        assertEq(_pendingDelta(), 0, "nothing to buy back");

        _forceOverShort(-limit - 1);
        _unwind();
        assertEq(vault.inventory(), stock - 2 * chunk);
        assertEq(_overShort(), -1);
        assertEq(_pendingDelta(), 0);
    }

    // ─── the way out at the limit ─────────────────────────────────────────

    /// @dev Why a step at the limit can't just revert: `syncHedge` sees nothing to do there.
    function testFuzz_syncHedge_leavesAShortAtTheLimitAlone(uint256 limitSeed, uint256 dust) public {
        _start(_anyLimit(limitSeed), dust);
        _forceOverShort(limit);
        uint64 orders = gateway.actionCount();
        _sync();
        _sync();
        assertEq(gateway.actionCount(), orders);
        assertEq(_overShort(), limit);
    }

    /// @dev The buy-back trades on HyperCore, so a pool that is off the oracle price doesn't stand in its way.
    function testFuzz_unwind_atTheLimitDoesNotNeedThePool(uint256 limitSeed, uint256 dust) public {
        _start(_anyLimit(limitSeed), dust);
        _alignPool(CRASH_PX * (10_000 + 2 * uint256(risk.get().oracleBandBps)) / 10_000);
        _expectUnwindRefused(ISeiz3Vault.OracleBand.selector);

        _forceOverShort(limit);
        _unwind();
        _settle();
        assertEq(_overShort(), 0);
    }

    /// @dev However often HyperCore rejects it, the leftover stays where it is and the vault stays open.
    function testFuzz_unwind_atTheLimitCanBeRetriedForever(uint256 limitSeed, uint256 dust) public {
        _start(_anyLimit(limitSeed), dust);
        core.setFillBps(0);
        for (uint256 i; i < 3 * uint256(risk.get().maxTries); ++i) {
            uint64 orders = gateway.actionCount();
            _unwind();
            assertEq(gateway.actionCount(), orders + 1, "one order per step");
            _settle();
            assertEq(_overShort(), limit);
            assertEq(vault.inventory(), stock - chunk, "only the first step sold");
            assertEq(vault.pauseFlags(), 0);
        }
        core.setFillBps(10_000);
        _unwind();
        _settle();
        assertEq(_overShort(), 0);
    }

    /// @dev It is a step like any other: it waits its turn and counts as one (the keeper reads `lastUnwindAt` to see
    ///      whether its step went through).
    function testFuzz_unwind_atTheLimitFollowsTheSameRules(uint256 limitSeed, uint256 dust) public {
        _start(_anyLimit(limitSeed), dust);
        RiskParams.Params memory p = risk.get();
        (p.cooldownOpenSec, p.cooldownClosedSec) = (1 hours, 1 hours); // longer than an order takes to settle
        _setRisk(p);
        _forceOverShort(limit);
        vm.prank(owner);
        vault.pause();
        _expectUnwindRefused(ISeiz3Vault.VaultPaused.selector);
        vm.prank(owner);
        vault.unpause();

        _unwind();
        assertEq(vault.lastUnwindAt(), block.timestamp);
        assertEq(vault.confirmedShort(), core.szi(hedge));
        vm.expectRevert(ISeiz3Vault.HedgePending.selector);
        vault.unwindStep();

        core.setDropNext(1);
        _settle();
        vm.warp(vault.lastUnwindAt() + risk.cooldown() - 1);
        vm.expectRevert(ISeiz3Vault.Cooldown.selector);
        vault.unwindStep();
        _post(gateway.executedNonce()); // the last second of the cooldown
        vault.unwindStep();
        assertEq(_pendingDelta(), limit);
    }

    // ─── any hedge, any pool, any fill ────────────────────────────────────

    /// @dev Whatever the short is, none at all included, and however far the pool lets a chunk go: a step that runs leaves
    ///      the short at most the limit over the stock and sends one order for all of what is over.
    function testFuzz_unwind_staysInTheLimit(uint256 limitSeed, uint256 dust, int256 overShort, uint256 impactBps)
        public
    {
        _start(_anyLimit(limitSeed), dust);
        _setMaxImpact(bound(impactBps, 1, maxImpact));
        int64 before = int64(bound(overShort, -_stockUnits(), limit + 1));
        _forceOverShort(before);

        if (before > limit) {
            _expectUnwindRefused(ISeiz3Vault.HedgeDrift.selector);
            return;
        }
        _unwind();
        assertLe(_overShort(), limit);
        assertEq(_pendingDelta(), _overShort() > 0 ? _overShort() : int64(0));
        assertEq(vault.inventory() == stock, before == limit, "it sells whenever there is room");
    }

    /// @dev Step after step, with HyperCore filling any part of each buy-back and the pool taking any part of each
    ///      chunk: the leftovers never add up, and the vault still gets rid of all its stock.
    function testFuzz_unwind_leftoversNeverAddUp(
        uint256 limitSeed,
        uint256 dust,
        uint256[12] memory fillBps,
        uint256[12] memory impactBps
    ) public {
        int64 units = _coreUnits(SEIZE);
        // a limit that sells the stock in few enough steps to run them all
        _start(int64(uint64(bound(limitSeed, uint64(units / 10), uint64(units / 3)))), dust);
        for (uint256 i; i < fillBps.length && _stockUnits() != 0; ++i) {
            _setMaxImpact(bound(impactBps[i], 1, maxImpact));
            _alignPool(CRASH_PX);
            _unwind();
            assertLe(_overShort(), limit);
            assertLe(_pendingDelta(), limit, "no buy-back is larger than the limit");
            core.setFillBps(uint16(bound(fillBps[i], 0, 10_000)));
            _settle();
            assertLe(_overShort(), limit);
            // with no stock left the short has to be closed, so there a retry may pause the vault
            if (_stockUnits() != 0) assertEq(vault.pauseFlags(), 0);
        }

        core.setFillBps(10_000);
        _setMaxImpact(maxImpact);
        if (_pendingDelta() != 0) _settle(); // the last of the stock is gone, but not yet the last of the short
        // one step may only buy back; after it, every step sells a full chunk
        int64 steps = 1 + (_stockUnits() + limit - 1) / limit;
        for (; _stockUnits() != 0; --steps) {
            assertGt(steps, 0, "the unwind converges");
            _alignPool(CRASH_PX);
            _unwind();
            _settle();
        }
        // flat, unless HyperCore left so little of the last buy-back unfilled that no order can close it
        assertLt(Units.value(_nvdax(-core.szi(hedge)), CRASH_PX), vault.MIN_LIQUIDATION());
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── setup ────────────────────────────────────────────────────────────

    /// @dev From two Core size units, the smallest limit with a part way, to a third of the stock: the tests sell two
    ///      full chunks and need some stock left to hedge.
    function _anyLimit(uint256 seed) internal pure returns (int64) {
        return int64(uint64(bound(seed, 2, uint64(_coreUnits(SEIZE) / 3))));
    }

    /// @dev The vault Idle, with SEIZE of stock less a bit of dust (under one Core size unit, which no order can hedge)
    ///      and a short to match. The pool is on the oracle price, and a full chunk moves it by half of what the impact
    ///      cap allows: with the cap as deployed every chunk fits, with a tighter one the pool stops it part way, off
    ///      the Core size grid.
    function _start(int64 limit_, uint256 dust) internal {
        limit = limit_;
        chunk = _nvdax(limit_);
        stock = SEIZE - bound(dust, 0, UNIT - 1);
        RiskParams.Params memory p = risk.get();
        p.maxUnhedged = uint64(limit_);
        _setRisk(p);
        maxImpact = p.maxImpactBps;

        _setPrice(CRASH_PX);
        _liquidate(stock);
        _settle();
        assertEq(vault.inventory(), stock);

        _alignPool(CRASH_PX);
        // selling V into D of USDC spread over RANGE_BPS below the price moves the price by about V * RANGE_BPS / D
        _addLiquidity(Units.value(chunk, CRASH_PX) * RANGE_BPS * 2 / maxImpact, RANGE_BPS, "chunk");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev One `unwindStep`, as soon as the cooldown allows it.
    function _unwind() internal {
        _wait(risk.cooldown());
        vm.prank(keeper);
        vault.unwindStep();
    }

    function _expectUnwindRefused(bytes4 err) internal {
        _wait(risk.cooldown());
        vm.expectRevert(err);
        vault.unwindStep();
    }

    /// @dev HyperCore handles what the vault sent, and the vault looks at the result.
    function _settle() internal {
        _relay();
        _sync();
    }

    function _setMaxImpact(uint256 bps) internal {
        RiskParams.Params memory p = risk.get();
        p.maxImpactBps = uint16(bps);
        _setRisk(p);
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }

    function _nvdax(int64 units) internal pure returns (uint256) {
        return Units.fromCoreSize(uint64(units), SZ_DEC);
    }

    function _stockUnits() internal view returns (int64) {
        return _coreUnits(vault.inventory());
    }

    /// @dev HyperCore's short, `units` larger than the stock (smaller if negative), and a snapshot that shows it.
    function _forceOverShort(int64 units) internal {
        int64 size = _stockUnits() + units;
        core.forcePosition(hedge, -size, uint64(size) * _raw(CRASH_PX));
        _post(gateway.executedNonce());
    }

    /// @dev How far HyperCore's short is over the vault's stock, in Core size units.
    function _overShort() internal view returns (int64) {
        return -core.szi(hedge) - _stockUnits();
    }
}
