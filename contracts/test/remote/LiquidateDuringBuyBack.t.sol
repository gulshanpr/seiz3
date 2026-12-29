// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Units} from "../../src/libs/Units.sol";
import {Seiz3VaultRemote} from "../../src/remote/Seiz3VaultRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The attacker: a buyer who wants a buy-back in flight whenever the vault might liquidate.
contract RivalBuyer {
    Seiz3VaultRemote internal immutable vault;
    PoolSwapTest internal immutable router;
    bool internal immutable zeroForOne; // USDC → NVDAx
    PoolKey internal key;

    constructor(Seiz3VaultRemote vault_, PoolSwapTest router_, PoolKey memory key_) {
        vault = vault_;
        router = router_;
        key = key_;
        zeroForOne = !vault_.nvdaxIsCurrency0();
        vault_.usdc().approve(address(router_), type(uint256).max);
    }

    /// @notice Buy exactly `nvdaxOut` on the vault's pool.
    function buy(uint256 nvdaxOut) public {
        router.swap(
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

    /// @notice Confirm the last buy-back and start the next one in one transaction, so no block shows the vault Idle.
    function syncAndBuy(uint256 nvdaxOut) external {
        vault.syncHedge();
        buy(nvdaxOut);
    }
}

/// @notice Audit finding 02: a dust purchase from the hook puts a buy-back in flight, and the vault used to refuse every
///         liquidation until that was confirmed, so the buyer could take the position and its bonus on Morpho instead.
///         A buy-back no longer holds a liquidation back; a short in flight still does.
/// @dev Each test starts with the vault Idle, 40 NVDA of hedged stock on hand and a second borrower under water.
contract LiquidateDuringBuyBackTest is RemoteBase {
    uint256 internal constant DUST = 1e15; // one Core size unit: 0.001 NVDA, about $0.20

    address internal borrower2 = makeAddr("borrower2");
    RivalBuyer internal rival;

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        rival = new RivalBuyer(vault, swapRouter, key);
        usdc.mint(address(rival), 1_000_000e6);
        _takeAndHedge();
    }

    // ─── the attack no longer keeps the vault out ─────────────────────────

    function test_liquidate_rightAfterADustPurchase() public {
        rival.buy(DUST);
        assertEq(_pendingDelta(), 1, "a buy-back of one size unit is in flight");

        uint256 idle = usdc.balanceOf(address(vault));
        _liquidateSecond(SEIZE);
        uint256 repaid = idle - usdc.balanceOf(address(vault));

        assertGt(Units.value(SEIZE, CRASH_PX) - repaid, 500e6, "the vault earns the bonus, not the buyer");
        assertEq(vault.inventory(), SEIZE - DUST + SEIZE);
        assertEq(_pendingDelta(), -40_000, "the hedge in flight is now the short");
    }

    /// @dev `syncHedge` is open to anyone, so the buyer can keep the vault from ever being Idle. It liquidates anyway.
    function test_liquidate_whileABuyerAlwaysKeepsABuyBackInFlight() public {
        rival.buy(DUST);
        for (uint256 i; i < 10; ++i) {
            assertGt(_pendingDelta(), 0, "a buy-back is in flight");
            if (i % 2 == 1) _relay(); // every other round it is filled already, and only the sync is missing
            _liquidateSecond(1e18);
            _relay();
            rival.syncAndBuy(DUST);
        }
        assertEq(vault.inventory(), SEIZE + 10e18 - 11 * DUST);
    }

    function test_liquidate_rightAfterAnUnwindStep() public {
        _alignPool(CRASH_PX);
        vault.unwindStep(); // open to anyone, and starts a buy-back like a purchase does
        assertEq(_pendingDelta(), 2000);

        _liquidateSecond(SEIZE);
        assertEq(vault.inventory(), SEIZE - 2e18 + SEIZE);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _liquidateSecond(uint256 seized) internal {
        vm.prank(keeper);
        vault.liquidate(market, borrower2, seized);
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }
}
