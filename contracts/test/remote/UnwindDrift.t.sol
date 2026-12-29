// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 09: `unwindStep` checked the hedge only as it stood before the sale. A short already
///         `maxUnhedged` over the stock passed, and the sale then added up to `maxUnhedged` more. Now a step sells only
///         what keeps the short within the limit, and at the limit it buys the short back instead of selling.
/// @dev Each test starts with the vault Idle, 40 NVDA of stock, a short of 40 and the pool on the oracle price.
contract UnwindDriftTest is RemoteBase {
    int64 internal constant MAX = 2000; // maxUnhedged in Core size units: 2 NVDA
    uint256 internal constant CHUNK = 2e18; // the same in NVDAx: the most one step sells

    function setUp() public override {
        super.setUp();
        _takeAndHedge();
        _alignPool(CRASH_PX);
        assertEq(risk.get().maxUnhedged, uint64(MAX));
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

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev One `unwindStep`, as soon as the cooldown allows it.
    function _unwind() internal {
        _wait(risk.cooldown());
        vm.prank(keeper);
        vault.unwindStep();
    }

    /// @dev HyperCore handles what the vault sent, and the vault looks at the result.
    function _settle() internal {
        _relay();
        _sync();
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }

    /// @dev How far HyperCore's short is over the vault's stock, in Core size units.
    function _overShort() internal view returns (int64) {
        return -core.szi(hedge) - _coreUnits(vault.inventory());
    }
}
