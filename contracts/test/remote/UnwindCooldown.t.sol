// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 7 (.solidity-auditor/runs/20261223-030250/full-report.md): a hook purchase of any size used to
///         restart the cooldown between unwinds, so a buyer of 0.001 NVDA every five minutes kept the vault from selling
///         for as long as it liked. Now only `unwindStep` starts it.
///         A buy-back in flight still holds an unwind back until it is synced. SmallHookFill.t.sol (finding 12) shows
///         that starting one takes a real purchase.
/// @dev Each test starts after hours with SEIZE of hedged stock and no order in flight. Sizes and times come from the
///      setup and from RiskParams, so the tests hold for any price, stock, chunk and cooldown.
contract UnwindCooldownTest is RemoteBase {
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit

    address internal buyer = makeAddr("buyer");
    uint256 internal smallest; // the least the hook sells at CRASH_PX
    uint256 internal settleSecs; // what an order takes from the sale to its confirmation

    function setUp() public override {
        super.setUp();
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        uint256 sentAt = vm.getBlockTimestamp();
        _settle();
        settleSecs = vm.getBlockTimestamp() - sentAt;
        smallest = _smallestFill(CRASH_PX);

        _alignPool(CRASH_PX);
        _addLiquidity(_poolDepth(), 1000, "after the crash"); // the pool's first range may end above this price
        usdc.mint(buyer, type(uint128).max);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
    }

    // ─── purchases no longer hold the unwind back ─────────────────────────

    function test_unwindStep_rightAfterTheSmallestPurchaseSettles() public {
        _wait(risk.cooldown());
        _buy(smallest);
        _settle();
        uint256 left = vault.inventory();

        _unwind();
        assertLt(vault.inventory(), left);
        assertEq(vault.lastUnwindAt(), vm.getBlockTimestamp());
    }

    /// @dev The buyer that used to stop the unwind: the least it can buy, a second before every cooldown ends. The
    ///      vault sells its stock in no more pushes than it would alone, each held up at most by the buy-back it has to
    ///      wait for.
    function test_unwind_keepsItsPaceUnderSmallPurchases() public {
        uint256 start = vm.snapshotState();
        (uint256 pushesAlone, uint256 secsAlone) = _sellEverything(false);
        vm.revertToState(start);
        (uint256 pushes, uint256 secs) = _sellEverything(true);

        assertLe(pushes, pushesAlone, "no more pushes than alone");
        assertLe(secs, secsAlone + pushes * settleSecs, "late by the buy-backs at most");
        assertEq(core.szi(hedge), 0, "the short is closed");
    }

    // ─── the vault's own sells still wait for each other ──────────────────

    /// @dev Whatever cooldowns the owner sets, after hours and then with the market open.
    function testFuzz_unwindStep_waitsOutItsOwnCooldown(uint256 closedSecs, uint256 openSecs, uint256 chunk) public {
        RiskParams.Params memory p = _setPace(closedSecs, openSecs, chunk);
        _unwind();
        _settle();
        _assertNextUnwindAfter(p.cooldownClosedSec);
        _settle();
        vm.prank(owner);
        risk.setMarketOpen(true);
        _assertNextUnwindAfter(p.cooldownOpenSec);
    }

    /// @dev Any purchase at any time after a push. The cooldown ends when it would have ended without it, to the second.
    function testFuzz_purchase_leavesTheCooldownAlone(uint256 size, uint256 delay, uint256 cooldown, uint256 chunk)
        public
    {
        RiskParams.Params memory p = _setPace(cooldown, cooldown, chunk);
        _unwind();
        uint256 pushedAt = vault.lastUnwindAt();
        _settle();
        // late enough to matter, early enough to be settled a second before the cooldown ends
        uint256 lastChance = pushedAt + p.cooldownClosedSec - 1 - settleSecs;
        _waitUntil(bound(delay, vm.getBlockTimestamp(), lastChance));
        _buy(bound(size, smallest / UNIT, p.maxUnhedged) * UNIT);
        assertEq(vault.lastUnwindAt(), pushedAt);
        _settle();

        _assertNextUnwindAfter(p.cooldownClosedSec);
        assertEq(vault.lastUnwindAt(), pushedAt + p.cooldownClosedSec);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Any cooldowns with room for two orders to settle in, and any chunk a buyer can take that leaves stock for
    ///      four sales.
    function _setPace(uint256 closedSecs, uint256 openSecs, uint256 chunk)
        internal
        returns (RiskParams.Params memory p)
    {
        p = risk.params();
        p.cooldownClosedSec = uint32(bound(closedSecs, 2 * settleSecs + 1, 1 days));
        p.cooldownOpenSec = uint32(bound(openSecs, 2 * settleSecs + 1, 1 days));
        p.maxUnhedged = uint64(bound(chunk, smallest / UNIT, SEIZE / UNIT / 4));
        _setRisk(p);
    }

    /// @dev `unwindStep` reverts until `secs` after the last one, and runs at that second.
    function _assertNextUnwindAfter(uint256 secs) internal {
        uint256 ready = vault.lastUnwindAt() + secs;
        _waitUntil(ready - 1);
        vm.expectRevert(ISeiz3Vault.Cooldown.selector);
        vault.unwindStep();
        _waitUntil(ready);
        _unwind();
    }

    /// @dev Unwind as often as the cooldown allows until the stock is gone, with or without the small buyer.
    /// @return pushes how many unwinds it took
    /// @return secs from the first to the last of them
    function _sellEverything(bool harassed) internal returns (uint256 pushes, uint256 secs) {
        uint256 start = vm.getBlockTimestamp();
        while (vault.inventory() != 0) {
            _unwind();
            ++pushes;
            secs = vm.getBlockTimestamp() - start;
            _settle();
            uint256 ready = vault.lastUnwindAt() + risk.cooldown();
            if (harassed && vault.inventory() >= 2 * smallest) {
                _waitUntil(ready - 1);
                _buy(smallest);
                _settle();
            }
            _waitUntil(ready);
        }
    }

    /// @dev The pool bot has the pool on the oracle, and the keeper unwinds.
    function _unwind() internal {
        _alignPool(CRASH_PX);
        vm.prank(keeper);
        vault.unwindStep();
    }

    /// @dev The relayer fills the buy-back and the keeper confirms it.
    function _settle() internal {
        _relay();
        _sync();
    }

    function _waitUntil(uint256 time) internal {
        if (time > vm.getBlockTimestamp()) _wait(time - vm.getBlockTimestamp());
    }

    /// @dev USDC → exactly `nvdaxOut` NVDAx, through the public router. The pool is just over the hook's ask, where
    ///      anyone can push it, so the vault sells all of it.
    function _buy(uint256 nvdaxOut) internal {
        (, uint256 ask,,) = hook.quote();
        _alignPool(ask + ask / 1000);
        uint256 stock = vault.inventory();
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
        assertEq(vault.inventory(), stock - nvdaxOut, "filled by the vault, cooldown or not");
    }
}
