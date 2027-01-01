// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 08: the vault and its hook checked the hedge only as it stood before a sale. A short already
///         `maxUnhedged` over the stock passed, and the sale then added up to `maxUnhedged` more. Now the hook sells only
///         what keeps the short within the limit, and the vault refuses anything beyond that.
/// @dev Each test starts with the vault Idle, SEIZE of stock and a short of the same size. The limit is read from the
///      setup, and the fuzz tests at the end set their own.
contract HookFillDriftTest is RemoteBase {
    int64 internal limit; // maxUnhedged in Core size units
    uint256 internal fullFill; // the same in NVDAx: the most one sale takes
    uint256 internal unit; // one Core size unit in NVDAx

    address internal buyer = makeAddr("buyer");
    address internal borrower2 = makeAddr("borrower2");

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        usdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        _takeAndHedge();

        unit = Units.fromCoreSize(1, SZ_DEC);
        limit = int64(risk.get().maxUnhedged);
        fullFill = _nvdax(limit);
        assertGt(limit, 1, "setup: half a fill has to be a whole size unit");
        assertGe(vault.inventory(), 3 * fullFill, "setup: the tests sell up to three full fills");
    }

    // ─── the short no longer ends up twice the limit over the stock ───────

    /// @dev HyperCore rejects one buy-back (an IOC order that finds no ask). The sync accepts the full fill that leaves,
    ///      since it is within the limit. The hook used to sell the next buyer as much again on top.
    function test_hookFill_sellsNothingWhileTheShortIsAtTheLimit() public {
        _buy(fullFill);
        assertEq(vault.inventory(), SEIZE - fullFill, "the vault sold a full fill");
        core.setDropNext(1);
        _relay();
        _sync();
        assertEq(_overShort(), limit, "at the limit, and the vault calls that hedged");
        (int64 delta,) = _pending();
        assertEq(delta, 0);

        assertEq(_capacity(), 0, "no room for a sale");
        _buy(fullFill);
        assertEq(nvdax.balanceOf(buyer), 2 * fullFill, "the buyer is served by the curve");
        assertEq(vault.inventory(), SEIZE - fullFill, "not by the vault");
        assertEq(_overShort(), limit);
    }

    /// @dev The vault doesn't rely on the hook for it.
    function test_onHookFill_refusesASaleWhileTheShortIsAtTheLimit() public {
        _forceOverShort(limit);
        _expectVaultRefuses(unit, ISeiz3Vault.HedgeDrift.selector);
        _expectVaultRefuses(fullFill, ISeiz3Vault.HedgeDrift.selector);
    }

    // ─── what still sells ─────────────────────────────────────────────────

    /// @dev HyperCore fills half of a buy-back: the hook sells the half there is room for, and one order then buys back
    ///      both rounds.
    function test_hookFill_sellsTheRoomThatIsLeft() public {
        _buy(fullFill);
        core.setFillBps(5000);
        _relay();
        _sync();
        int64 room = limit / 2; // what HyperCore filled, rounded down
        assertEq(_overShort(), limit - room);

        assertEq(_capacity(), _nvdax(room));
        _buy(fullFill);
        assertEq(vault.inventory(), SEIZE - fullFill - _nvdax(room), "the room from the vault, the rest from the curve");
        assertEq(nvdax.balanceOf(buyer), 2 * fullFill);
        assertEq(_overShort(), limit, "up to the limit, not past it");
        (int64 delta,) = _pending();
        assertEq(delta, limit, "one order buys back both rounds");

        core.setFillBps(10_000);
        _relay();
        _sync();
        assertEq(_overShort(), 0);
        assertEq(_capacity(), fullFill, "full fills again");
    }

    /// @dev Also with less than a size unit of stock left over from a liquidation, which no short covers: selling that on
    ///      top of the room is the most that keeps the limit, and one wei more is refused.
    function test_onHookFill_stopsExactlyAtTheLimit() public {
        vm.prank(keeper);
        vault.liquidate(market, borrower2, 1e18 + unit * 2 / 5);
        _relay();
        _sync();
        uint256 spare = vault.inventory() % unit;

        int64 room = limit / 2;
        _forceOverShort(limit - room);
        _expectVaultRefuses(_nvdax(room) + spare + 1, ISeiz3Vault.HedgeDrift.selector);
        _vaultSells(_nvdax(room));
        assertEq(_overShort(), limit);
    }

    /// @dev A sale brings a short that is too small closer to the stock, so nothing changes there, past the limit either
    ///      (audit finding 28, BareStockSale.t.sol).
    function test_hookFill_sellsAFullFillWhileTheShortIsTooSmall() public {
        _forceOverShort(-limit);
        assertEq(_capacity(), fullFill);
        _buy(fullFill);
        assertEq(vault.inventory(), SEIZE - fullFill);
        assertEq(_overShort(), 0);
        (int64 delta,) = _pending();
        assertEq(delta, 0, "nothing to buy back");

        _forceOverShort(-limit - 1);
        assertEq(_capacity(), fullFill);
        _buy(fullFill);
        assertEq(vault.inventory(), SEIZE - 2 * fullFill);
        assertEq(_overShort(), -1);
        (delta,) = _pending();
        assertEq(delta, 0);
    }

    /// @dev At the limit no hook sale can start a buy-back and `syncHedge` sees nothing to do, so the unwind has to
    ///      stay open: it is the only thing left that closes the short. Fixing `unwindStep`'s own check (finding 09)
    ///      must keep a way out of here.
    function test_unwindStep_bringsTheHookBackFromTheLimit() public {
        _buy(fullFill);
        core.setDropNext(1);
        _relay();
        _sync();
        _sync();
        (int64 delta,) = _pending();
        assertEq(delta, 0, "a sync alone leaves it");

        _alignPool(CRASH_PX);
        _addLiquidity(_poolDepth(), 1000, "crash"); // the crash can end below the range the pool was seeded with
        _wait(risk.cooldown());
        vm.prank(keeper);
        vault.unwindStep();
        _relay();
        _sync();
        assertEq(_overShort(), 0, "the short matches the stock again");
        _alignPool(START_PX);
        assertEq(_capacity(), fullFill, "and the hook sells again");
    }

    // ─── any limit, any size, any hedge ───────────────────────────────────

    /// @dev Whatever the limit, the short and the purchase: the swap goes through in full, the vault sells exactly what
    ///      there is room for, and the hook offers exactly what the vault accepts, less what is too small to buy back.
    function testFuzz_hookFill_staysInTheLimit(uint256 limit_, int256 overShort, uint256 wanted) public {
        int64 stock = _coreUnits(SEIZE);
        _setLimit(int64(uint64(bound(limit_, 1, 2 * uint64(stock)))));
        int64 before = int64(bound(overShort, -_min(stock, 2 * limit), 2 * limit));
        _forceOverShort(before);

        int64 room = limit;
        if (before > 0) room = limit - before;
        if (before > limit) room = 0;
        int64 most = _min(room, stock);
        int64 offered = _hedgeable(most, stock, stock + before);
        assertEq(_capacity(), _nvdax(offered), "all there is room for, and no more");

        uint256 clean = vm.snapshotState();
        wanted = bound(wanted, 1, 3 * _nvdax(_min(limit, stock)));
        int64 sold = _hedgeable(_min(_coreUnits(wanted), offered), stock, stock + before);
        _buy(wanted);
        assertEq(nvdax.balanceOf(buyer), wanted, "the buyer gets all of it");
        assertEq(vault.inventory(), SEIZE - _nvdax(sold));
        assertEq(_overShort(), before + sold);
        if (sold != 0) assertLe(_overShort(), limit, "never sold past the limit");
        vm.revertToState(clean);

        bool capped = most == limit || most == stock; // by the size of a fill or by the stock, not by the hedge
        _expectVaultRefuses(_nvdax(most + 1), capped ? ISeiz3Vault.OverCap.selector : ISeiz3Vault.HedgeDrift.selector);
        if (most != 0) _vaultSells(_nvdax(most));
    }

    /// @dev Purchase after purchase, with HyperCore filling any part of each buy-back: the leftovers don't add up.
    function testFuzz_hookFill_leftoversNeverAddUp(uint256 limit_, uint256[8] memory wanted, uint256[8] memory fillBps)
        public
    {
        uint256 smallest = _smallestFill(CRASH_PX) / unit;
        // 8 purchases can empty the vault
        _setLimit(int64(uint64(bound(limit_, smallest, uint64(_coreUnits(SEIZE)) / 4))));
        for (uint256 i; i < wanted.length; ++i) {
            _buy(bound(wanted[i], smallest * unit, smallest * unit + 3 * fullFill / 2));
            assertLe(_overShort(), limit);
            (int64 delta,) = _pending();
            assertLe(delta, limit, "no buy-back is larger than one fill");
            core.setFillBps(uint16(bound(fillBps[i], 0, 10_000)));
            _relay();
            _sync();
            assertLe(_overShort(), limit);
            // with no stock left `syncHedge` buys back every unit, and pauses if HyperCore keeps rejecting that
            if (_coreUnits(vault.inventory()) != 0) assertEq(vault.pauseFlags(), 0);
        }
    }

    // ─── helpers ──────────────────────────────────────────────────────────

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

    /// @dev What the hook offers a buyer right now.
    function _capacity() internal view returns (uint256 capacity) {
        (capacity,,,) = hook.quote();
    }

    /// @dev The hook's call to the vault, without the hook's own limit.
    function _vaultSells(uint256 sold) internal {
        vm.prank(address(hook));
        vault.onHookFill(sold, Units.value(sold, CRASH_PX));
    }

    function _expectVaultRefuses(uint256 sold, bytes4 why) internal {
        vm.prank(address(hook));
        vm.expectRevert(why);
        vault.onHookFill(sold, Units.value(sold, CRASH_PX));
    }

    /// @dev What the hook sells of `units` it has room for. HyperCore takes no order under its minimum, so neither the
    ///      sale nor what is left to buy back after it may be that small (finding 12, SmallHookFill.t.sol).
    function _hedgeable(int64 units, int64 stock, int64 short) internal view returns (int64) {
        int64 smallest = _coreUnits(_smallestFill(CRASH_PX));
        int64 last = units == stock ? short : stock - units;
        if (last != 0 && last < smallest) units = stock - smallest;
        return units < smallest ? int64(0) : units;
    }

    function _setLimit(int64 units) internal {
        RiskParams.Params memory p = risk.get();
        p.maxUnhedged = uint64(units);
        _setRisk(p);
        limit = units;
        fullFill = _nvdax(units);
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

    function _nvdax(int64 units) internal pure returns (uint256) {
        return Units.fromCoreSize(uint64(units), SZ_DEC);
    }

    function _min(int64 a, int64 b) internal pure returns (int64) {
        return a < b ? a : b;
    }
}
