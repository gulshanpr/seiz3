// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 19 (.solidity-auditor/runs/20261223-030250/full-report.md): the hook prices its ask from the
///         gateway's last snapshot, however old it is, up to `maxStateAge`. HyperCore's price is public, so a buyer who
///         sees it rise past the ask buys the vault's stock under its value before the next snapshot lands.
/// @dev Each test starts with the vault Idle, SEIZE of stock hedged one to one, the stock market open (the small spread)
///      and a snapshot from this very second.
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

    /// The vault buys the short back at HyperCore's live price, so what the buyer saves is the vault's loss, to the cent.
    function test_oldSnapshot_theBuyerTakesTheRiseFromTheVault() public {
        uint256 live = _coreRises(_riseTheBuyBackFollows());
        _nextBlock(gateway.maxStateAge());
        uint256 worth = _vaultWorth(live);
        uint256 stock = vault.inventory();
        uint256 wanted = _capacity();
        assertGt(wanted, 0, "the hook still sells");

        uint256 paid = _buy(wanted);
        assertEq(vault.inventory(), stock - wanted, "all of it from the vault");
        assertLt(paid, Units.value(wanted, live), "under what it is worth on HyperCore");
        _relay();
        _sync();
        assertEq(vault.pauseFlags(), 0);
        (int64 pending,) = _pending();
        assertEq(pending, 0, "bought back");
        assertApproxEqAbs(
            worth - _vaultWorth(live), Units.value(wanted, live) - paid, 2, "the vault lost what the buyer saved"
        );
    }

    /// Whatever the age and the rise, the ask stays where the last snapshot put it and the hook offers a full fill.
    function testFuzz_oldSnapshot_sellsAFullFillAtTheOldAsk(uint256 age, uint256 riseBps) public {
        (uint256 full, uint256 ask,,) = hook.quote();
        uint256 live = _coreRises(bound(riseBps, _spreadBps() + 1, _maxRiseBps()));
        _nextBlock(bound(age, 1, gateway.maxStateAge()));

        (uint256 capacity, uint256 askNow,,) = hook.quote();
        assertEq(capacity, full);
        assertEq(askNow, ask, "the ask doesn't know");
        assertLt(_buy(capacity), Units.value(capacity, live), "sold under its value");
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
