// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 09: `unwindStep` checked the hedge only as it stood before the sale. A short already
///         `maxUnhedged` over the stock passed, and the sale then added up to `maxUnhedged` more. Now a step sells only
///         what keeps the short within the limit, and at the limit it buys the short back instead of selling.
/// @dev Each test starts with the vault Idle, 40 NVDA of stock, a short of 40 and the pool on the oracle price.
contract UnwindDriftTest is RemoteBase {
    int64 internal constant MAX = 2000; // maxUnhedged in Core size units: 2 NVDA
    uint256 internal constant CHUNK = 2e18; // the same in NVDAx: the most one step sells
    uint256 internal constant UNIT = 1e15; // one Core size unit

    function setUp() public override {
        super.setUp();
        _takeAndHedge();
        _alignPool(CRASH_PX);
        assertEq(risk.get().maxUnhedged, uint64(MAX));
    }

    /// @dev Thin enough for the impact cap to stop a chunk part way, at an amount that is off the Core size grid.
    function _poolDepth() internal pure override returns (uint256) {
        return 20_000e6;
    }

    // ─── the short no longer ends up twice the limit over the stock ───────

    /// @dev HyperCore rejects one buy-back (an IOC order that finds no ask). The sync accepts the 2 NVDA that leaves,
    ///      since it is within the limit. The next step used to sell 2 more on top.
    function test_unwind_atTheLimitBuysTheShortBackInsteadOfSelling() public {
        _unwind();
        core.setDropNext(1);
        _settle();
        assertEq(_overShort(), MAX, "at the limit, and the vault calls that hedged");
        assertEq(_pendingDelta(), 0);

        uint256 usdcBefore = usdc.balanceOf(address(vault));
        uint256 assetsBefore = vault.totalAssets();
        _unwind();
        assertEq(vault.inventory(), SEIZE - CHUNK, "nothing sold");
        assertEq(usdc.balanceOf(address(vault)), usdcBefore);
        assertApproxEqAbs(vault.totalAssets(), assetsBefore, vault.lockedGain() / 100, "only vesting moves it");
        assertEq(_overShort(), MAX, "not a unit further");
        HyperCoreGateway.Order memory o = gateway.orders(gateway.actionCount());
        assertTrue(o.isBuy && o.reduceOnly);
        assertEq(_pendingDelta(), MAX, "the whole leftover is on its way back");

        _settle();
        assertEq(_overShort(), 0, "the short matches the stock again");
        _unwind();
        assertEq(vault.inventory(), SEIZE - 2 * CHUNK, "and the next step sells a full chunk");
    }

    /// @dev HyperCore fills half of a buy-back: the next step sells the half there is room for, and one order buys back
    ///      both.
    function test_unwind_sellsTheRoomThatIsLeft() public {
        _unwind();
        core.setFillBps(5000);
        _settle();
        assertEq(_overShort(), MAX / 2);

        _unwind();
        assertEq(vault.inventory(), SEIZE - CHUNK - CHUNK / 2);
        assertEq(_overShort(), MAX, "up to the limit, not past it");
        assertEq(_pendingDelta(), MAX);

        core.setFillBps(10_000);
        _settle();
        assertEq(_overShort(), 0);
    }

    // ─── where the limit is ───────────────────────────────────────────────

    /// @dev One Core size unit decides.
    function test_unwind_limitIsExact() public {
        uint256 clean = vm.snapshotState();

        _forceOverShort(MAX - 1);
        _unwind();
        assertEq(vault.inventory(), SEIZE - UNIT, "one unit of room, one unit sold");
        assertEq(_overShort(), MAX);
        vm.revertToState(clean);

        _forceOverShort(MAX);
        _unwind();
        assertEq(vault.inventory(), SEIZE, "no room, nothing sold");
        assertEq(_pendingDelta(), MAX);
        vm.revertToState(clean);

        _forceOverShort(MAX + 1);
        _expectUnwindRefused(ISeiz3Vault.HedgeDrift.selector);
        _sync(); // past the limit `syncHedge` buys it back itself
        assertEq(_pendingDelta(), MAX + 1);
    }

    /// @dev A sale brings a short that is too small closer to the stock, so nothing changes there.
    function test_unwind_sellsAFullChunkWhileTheShortIsTooSmall() public {
        _forceOverShort(-MAX);
        _unwind();
        assertEq(vault.inventory(), SEIZE - CHUNK);
        assertEq(_overShort(), 0);
        assertEq(_pendingDelta(), 0, "nothing to buy back");

        _forceOverShort(-MAX - 1);
        _expectUnwindRefused(ISeiz3Vault.HedgeDrift.selector);
    }

    // ─── the way out at the limit ─────────────────────────────────────────

    /// @dev Why a step at the limit can't just revert: `syncHedge` sees nothing to do there.
    function test_syncHedge_leavesAShortAtTheLimitAlone() public {
        _forceOverShort(MAX);
        uint64 orders = gateway.actionCount();
        _sync();
        _sync();
        assertEq(gateway.actionCount(), orders);
        assertEq(_overShort(), MAX);
    }

    /// @dev The buy-back trades on HyperCore, so a pool that is off the oracle price doesn't stand in its way.
    function test_unwind_atTheLimitDoesNotNeedThePool() public {
        _alignPool(START_PX); // 11% over the oracle, the band is 1.5%
        _expectUnwindRefused(ISeiz3Vault.OracleBand.selector);

        _forceOverShort(MAX);
        _unwind();
        _settle();
        assertEq(_overShort(), 0);
    }

    /// @dev However often HyperCore rejects it, the leftover stays where it is and the vault stays open.
    function test_unwind_atTheLimitCanBeRetriedForever() public {
        core.setFillBps(0);
        for (uint256 i; i < 10; ++i) {
            uint64 orders = gateway.actionCount();
            _unwind();
            assertEq(gateway.actionCount(), orders + 1, "one order per step");
            _settle();
            assertEq(_overShort(), MAX);
            assertEq(vault.inventory(), SEIZE - CHUNK, "only the first step sold");
            assertEq(vault.pauseFlags(), 0);
        }
        core.setFillBps(10_000);
        _unwind();
        _settle();
        assertEq(_overShort(), 0);
    }

    /// @dev It is a step like any other: it waits its turn and counts as one (the keeper reads `lastUnwindAt` to see
    ///      whether its step went through).
    function test_unwind_atTheLimitFollowsTheSameRules() public {
        _forceOverShort(MAX);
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
        vm.expectRevert(ISeiz3Vault.Cooldown.selector);
        vault.unwindStep();
    }

    // ─── any hedge, any pool, any fill ────────────────────────────────────

    /// @dev Whatever the short is and however far the pool lets a chunk go: a step that runs leaves the short within the
    ///      limit and sends one order for all of what is over.
    function testFuzz_unwind_staysInTheLimit(int256 overShort, uint256 impactBps, uint256 dust) public {
        _liquidate(1e18 + bound(dust, 0, UNIT - 1)); // stock that isn't a whole number of size units
        _settle();
        _setMaxImpact(bound(impactBps, 1, 50));
        int64 before = int64(bound(overShort, -MAX - 1, MAX + 1));
        _forceOverShort(before);
        uint256 stock = vault.inventory();

        if (_abs(before) > uint64(MAX)) {
            _expectUnwindRefused(ISeiz3Vault.HedgeDrift.selector);
            return;
        }
        _unwind();
        assertLe(_overShort(), MAX);
        assertEq(_pendingDelta(), _overShort() > 0 ? _overShort() : int64(0));
        assertEq(vault.inventory() == stock, before == MAX, "it sells whenever there is room");
    }

    /// @dev Step after step, with HyperCore filling any part of each buy-back and the pool taking any part of each
    ///      chunk: the leftovers never add up, and the vault still gets rid of all its stock.
    function testFuzz_unwind_leftoversNeverAddUp(uint256[12] memory fillBps, uint256[12] memory impactBps) public {
        for (uint256 i; i < fillBps.length; ++i) {
            _setMaxImpact(bound(impactBps[i], 1, 50));
            _alignPool(CRASH_PX);
            _unwind();
            assertLe(_overShort(), MAX);
            assertLe(_pendingDelta(), MAX, "no buy-back is larger than the limit");
            core.setFillBps(uint16(bound(fillBps[i], 0, 10_000)));
            _settle();
            assertLe(_overShort(), MAX);
        }
        assertEq(vault.pauseFlags(), 0);

        core.setFillBps(10_000);
        _setMaxImpact(50);
        for (uint256 i; vault.inventory() != 0; ++i) {
            assertLt(i, 30, "the unwind converges");
            _alignPool(CRASH_PX);
            _unwind();
            _settle();
        }
        assertEq(core.szi(hedge), 0, "flat");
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

    /// @dev HyperCore's short, `units` larger than the stock (smaller if negative), and a snapshot that shows it.
    function _forceOverShort(int64 units) internal {
        int64 size = _coreUnits(vault.inventory()) + units;
        core.forcePosition(hedge, -size, uint64(size) * _raw(CRASH_PX));
        _post(gateway.executedNonce());
    }

    /// @dev How far HyperCore's short is over the vault's stock, in Core size units.
    function _overShort() internal view returns (int64) {
        return -core.szi(hedge) - _coreUnits(vault.inventory());
    }
}
