// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 08: the vault and its hook checked the hedge only as it stood before a sale. A short already
///         `maxUnhedged` over the stock passed, and the sale then added up to `maxUnhedged` more. Now the hook sells only
///         what keeps the short within the limit, and the vault refuses anything beyond that.
/// @dev Each test starts with the vault Idle, 40 NVDA of stock and a short of 40.
contract HookFillDriftTest is RemoteBase {
    int64 internal constant MAX = 2000; // maxUnhedged in Core size units: 2 NVDA

    address internal buyer = makeAddr("buyer");

    function setUp() public override {
        super.setUp();
        usdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        _takeAndHedge();
        assertEq(risk.get().maxUnhedged, uint64(MAX));
    }

    // ─── the short no longer ends up twice the limit over the stock ───────

    /// @dev HyperCore rejects one buy-back (an IOC order that finds no ask). The sync accepts the 2 NVDA that leaves,
    ///      since it is within the limit. The hook used to sell the next buyer 2 more on top.
    function test_hookFill_sellsNothingWhileTheShortIsAtTheLimit() public {
        _buy(2e18);
        core.setDropNext(1);
        _relay();
        _sync();
        assertEq(_overShort(), MAX, "at the limit, and the vault calls that hedged");
        (int64 delta,) = _pending();
        assertEq(delta, 0);

        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, 0, "no room for a sale");
        _buy(2e18);
        assertEq(nvdax.balanceOf(buyer), 4e18, "the buyer is served by the curve");
        assertEq(vault.inventory(), SEIZE - 2e18, "not by the vault");
        assertEq(_overShort(), MAX);
    }

    /// @dev The vault doesn't rely on the hook for it.
    function test_onHookFill_refusesASaleWhileTheShortIsAtTheLimit() public {
        _forceOverShort(MAX);
        _expectVaultRefuses(1e15);
        _expectVaultRefuses(2e18);
    }

    // ─── what still sells ─────────────────────────────────────────────────

    /// @dev HyperCore fills half of a buy-back: there is room for 1 NVDA, and buying that is enough to close the rest.
    function test_hookFill_sellsTheRoomThatIsLeft() public {
        _buy(2e18);
        core.setFillBps(5000);
        _relay();
        _sync();
        assertEq(_overShort(), 1000);

        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, 1e18);
        _buy(2e18);
        assertEq(vault.inventory(), SEIZE - 3e18, "1 from the vault, 1 from the curve");
        assertEq(nvdax.balanceOf(buyer), 4e18);
        assertEq(_overShort(), MAX, "up to the limit, not past it");
        (int64 delta,) = _pending();
        assertEq(delta, MAX, "one order buys back both rounds");

        core.setFillBps(10_000);
        _relay();
        _sync();
        assertEq(_overShort(), 0);
        (capacity,,,) = hook.quote();
        assertEq(capacity, 2e18, "full fills again");
    }

    /// @dev One Core size unit decides, also with less than a unit of stock left over from a liquidation.
    function test_onHookFill_stopsExactlyAtTheLimit() public {
        _liquidate(1e18 + 0.4e15);
        _relay();
        _sync();
        _forceOverShort(500);

        _expectVaultRefuses(1.501e18);
        _vaultSells(1.5e18);
        assertEq(_overShort(), MAX);
    }

    /// @dev A sale brings a short that is too small closer to the stock, so nothing changes there.
    function test_hookFill_sellsAFullFillWhileTheShortIsTooSmall() public {
        _forceOverShort(-MAX);
        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, 2e18);
        _buy(2e18);
        assertEq(vault.inventory(), SEIZE - 2e18);
        assertEq(_overShort(), 0);
        (int64 delta,) = _pending();
        assertEq(delta, 0, "nothing to buy back");

        _forceOverShort(-MAX - 1);
        (capacity,,,) = hook.quote();
        assertEq(capacity, 0, "still never sells stock the short doesn't cover");
        _expectVaultRefuses(1e15);
    }

    /// @dev At the limit no hook sale can start a buy-back and `syncHedge` sees nothing to do, so the unwind has to
    ///      stay open: it is the only thing left that closes the short. Fixing `unwindStep`'s own check (finding 09)
    ///      must keep a way out of here.
    function test_unwindStep_bringsTheHookBackFromTheLimit() public {
        _buy(2e18);
        core.setDropNext(1);
        _relay();
        _sync();
        _sync();
        (int64 delta,) = _pending();
        assertEq(delta, 0, "a sync alone leaves it");

        _alignPool(CRASH_PX);
        _wait(risk.cooldown());
        vm.prank(keeper);
        vault.unwindStep();
        _relay();
        _sync();
        assertEq(_overShort(), 0, "the short matches the stock again");
        _alignPool(START_PX);
        (uint256 capacity,,,) = hook.quote();
        assertEq(capacity, 2e18, "and the hook sells again");
    }

    // ─── any size, any hedge ──────────────────────────────────────────────

    /// @dev Whatever the short is and whatever the buyer asks for: the swap goes through in full, the short stays in
    ///      the limit, and the hook offers exactly what the vault accepts.
    function testFuzz_hookFill_staysInTheLimit(int256 overShort, uint256 wanted) public {
        int64 before = int64(bound(overShort, -2 * MAX, 2 * MAX));
        wanted = bound(wanted, 1, 5e18);
        _forceOverShort(before);
        (uint256 capacity,,,) = hook.quote();

        uint256 clean = vm.snapshotState();
        _buy(wanted);
        assertEq(nvdax.balanceOf(buyer), wanted, "the buyer gets all of it");
        assertLe(SEIZE - vault.inventory(), capacity);
        assertLe(_overShort(), before > MAX ? before : MAX, "never pushed past the limit");
        vm.revertToState(clean);

        if (capacity < 2e18) _expectVaultRefuses(capacity + 1e15); // 2 NVDA is the most in any case
        if (capacity != 0) _vaultSells(capacity);
    }

    /// @dev Purchase after purchase, with HyperCore filling any part of each buy-back: the leftovers don't add up.
    function testFuzz_hookFill_leftoversNeverAddUp(uint256[8] memory wanted, uint256[8] memory fillBps) public {
        for (uint256 i; i < wanted.length; ++i) {
            _buy(bound(wanted[i], 1e15, 3e18));
            assertLe(_overShort(), MAX);
            (int64 delta,) = _pending();
            assertLe(delta, MAX, "no buy-back is larger than one fill");
            core.setFillBps(uint16(bound(fillBps[i], 0, 10_000)));
            _relay();
            _sync();
            assertLe(_overShort(), MAX);
        }
        assertEq(vault.pauseFlags(), 0);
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

    /// @dev The hook's call to the vault, without the hook's own limit.
    function _vaultSells(uint256 sold) internal {
        vm.prank(address(hook));
        vault.onHookFill(sold, Units.value(sold, CRASH_PX));
    }

    function _expectVaultRefuses(uint256 sold) internal {
        vm.prank(address(hook));
        vm.expectRevert(ISeiz3Vault.HedgeDrift.selector);
        vault.onHookFill(sold, Units.value(sold, CRASH_PX));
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
