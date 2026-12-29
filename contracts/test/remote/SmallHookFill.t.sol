// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 12 (.solidity-auditor/runs/20261223-030250/full-report.md): the hook sold any amount down to
///         one Core size unit. HyperCore rejects orders under $10, so the buy-back of such a sale never filled, and
///         while it was in flight the vault couldn't unwind: a unit after every sync blocked it for good. A buyer could
///         also leave so little stock that the last buy-back was rejected every time, which pauses the vault.
///         Now the hook sells at least `MIN_FILL` and leaves nothing or at least that much. The curve serves the rest.
/// @dev HyperCore's minimum is played by `_settle`; MockHyperCore has none. It is applied to every order. Third-party
///      docs say an order that closes a position exactly is exempt, but Hyperliquid's own don't.
///      The pool stays at the price before the crash, over the hook's ask, so the vault sells all the hook lets it.
///      Sizes come from the setup, the hook and RiskParams, so the tests hold for any price, minimum and limit.
contract SmallHookFillTest is RemoteBase {
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    uint256 internal constant CORE_MINIMUM = 10e6; // USDC, 6 dec: HyperCore rejects an order worth less

    address internal buyer = makeAddr("buyer");
    uint256 internal px; // the Core oracle price
    uint256 internal smallest; // the least the hook sells at that price, NVDAx

    function setUp() public override {
        super.setUp();
        usdc.mint(buyer, type(uint128).max);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);
        _setPx(CRASH_PX);
    }

    // ─── a small purchase no longer reaches the vault ─────────────────────

    /// @dev From one wei to a unit under the minimum, for an exact amount of stock or of USDC.
    function testFuzz_smallPurchase_goesToTheCurve(uint256 wanted, bool exactIn) public {
        _hold(SEIZE);
        (, uint256 ask,,) = hook.quote();
        uint256 most = smallest - UNIT;
        wanted = exactIn ? bound(wanted, 1, Units.value(most, ask)) : bound(wanted, 1, most);
        uint64 orders = gateway.actionCount();

        if (exactIn) _spend(wanted);
        else _buy(wanted);
        if (!exactIn) assertEq(nvdax.balanceOf(buyer), wanted, "the buyer gets all of it");
        assertEq(vault.inventory(), SEIZE, "not from the vault");
        assertEq(gateway.actionCount(), orders, "no order");

        _poolOverTheAsk();
        vm.prank(keeper);
        vault.unwindStep();
        assertLt(vault.inventory(), SEIZE, "and the vault can sell right after it");
    }

    /// @dev The attack: a buyer who comes back before every unwind and after every sync. The vault sells on time.
    function test_smallPurchases_neverHoldAnUnwindBack() public {
        _hold(SEIZE);
        _poolOverTheAsk();
        for (uint256 i; i < 5; ++i) {
            _buy(smallest - UNIT);
            vm.prank(keeper);
            vault.unwindStep();
            assertEq(vault.lastUnwindAt(), vm.getBlockTimestamp(), "an unwind every cooldown");
            _settle();
            _buy(smallest - UNIT);
            _wait(risk.cooldown());
            _poolOverTheAsk();
        }
    }

    // ─── what still sells ─────────────────────────────────────────────────

    function test_smallestFill_isBoughtBack() public {
        _hold(SEIZE);
        _buy(smallest);
        assertEq(vault.inventory(), SEIZE - smallest, "sold by the vault");
        assertGe(_orderValue(gateway.actionCount()), CORE_MINIMUM);
        _settle();
        assertEq(core.szi(hedge), -_coreUnits(SEIZE - smallest), "HyperCore took the order");
    }

    /// @dev Whoever wants to hold the unwind back now has to buy the vault's stock at the ask, which is what an unwind
    ///      is for. It ends with the stock sold and the short closed.
    function test_holdingTheUnwindBack_takesTheWholeStock() public {
        uint256 rounds = 10;
        _hold(rounds * smallest);
        for (uint256 i; i < rounds; ++i) {
            uint256 idle = usdc.balanceOf(address(vault));
            _buy(smallest);
            assertGe(usdc.balanceOf(address(vault)) - idle, hook.MIN_FILL(), "paid at least the minimum");
            vm.expectRevert(ISeiz3Vault.HedgePending.selector);
            vault.unwindStep();
            _settle();
        }
        assertEq(vault.inventory(), 0);
        assertEq(core.szi(hedge), 0);
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── nothing too small is left behind ─────────────────────────────────

    /// @dev The buyer wants all but one unit. The hook keeps enough back for one more fill, which closes the short.
    function test_purchase_leavesEnoughForOneMoreFill() public {
        uint256 stock = _fullFill();
        _hold(stock);
        _buy(stock - UNIT);
        assertEq(nvdax.balanceOf(buyer), stock - UNIT, "the curve serves the rest");
        assertEq(vault.inventory(), smallest);
        _settle();

        assertEq(_capacity(), smallest);
        _buy(smallest);
        _settle();
        assertEq(vault.inventory(), 0);
        assertEq(core.szi(hedge), 0, "the short is closed");
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev HyperCore filled so little of the liquidation's short that closing it is too small an order. Selling all of
    ///      the stock would ask for just that, so the hook keeps a fill back. With no short there is nothing to close.
    function test_purchase_neverHasTheVaultCloseATinyShort() public {
        uint256 stock = _fullFill();
        _hold(stock);
        _forceShort(1);
        assertEq(_capacity(), stock - smallest);
        _buy(stock);
        assertEq(vault.inventory(), smallest);
        _settle();
        assertEq(vault.pauseFlags(), 0);

        _forceShort(0);
        assertEq(_capacity(), smallest, "all that is left");
    }

    /// @dev The hook pays out of the PoolManager's USDC. Too little there for the smallest fill is as good as none.
    function test_quote_offersNothingWhenThePoolManagerCantPayTheSmallestFill() public {
        _hold(SEIZE);
        (, uint256 ask,,) = hook.quote();
        uint256 cost = Math.mulDiv(smallest, ask, 1e18, Math.Rounding.Ceil);
        deal(address(usdc), address(pm), cost);
        assertEq(_capacity(), smallest);
        deal(address(usdc), address(pm), cost - 1);
        assertEq(_capacity(), 0);
    }

    // ─── any price, stock, short, limit and purchase ──────────────────────

    /// @dev One purchase. The hook sells nothing HyperCore wouldn't take a buy-back for, and no less than it could.
    function testFuzz_purchase_sellsWhatCanBeBoughtBack(
        uint256 px_,
        uint256 stock,
        uint256 short,
        uint256 limit,
        uint256 wanted
    ) public {
        (stock, short, limit) = _anySetup(px_, stock, short, limit);
        uint256 capacity = _capacity();
        wanted = bound(wanted, 1, 2 * stock);

        uint256 clean = vm.snapshotState();
        _buy(wanted);
        assertEq(nvdax.balanceOf(buyer), wanted, "the buyer gets all of it");
        uint256 left = vault.inventory();
        uint256 sold = stock - left;
        assertLe(sold, capacity);
        if (sold != 0) assertGe(Units.value(sold, px), hook.MIN_FILL(), "worth hedging");
        if (sold != 0 && left != 0) assertGe(Units.value(left, px), hook.MIN_FILL(), "so is the rest");
        if (sold != 0 && left == 0 && short != 0) {
            assertGe(_orderValue(gateway.actionCount()), CORE_MINIMUM, "the last buy-back closes the short");
        }
        // whole units, as many as asked for, unless that breaks one of the rules above
        uint256 asked = wanted / UNIT * UNIT;
        if (asked >= smallest && asked <= capacity && stock - asked >= smallest) assertEq(sold, asked, "all of it");

        _settle();
        (int64 delta,) = _pending();
        assertEq(delta, 0, "settled at once");
        assertEq(vault.pauseFlags(), 0);
        vm.revertToState(clean);

        if (capacity == 0) return;
        _buy(capacity);
        assertEq(vault.inventory(), stock - capacity, "the quote is what one purchase gets");
    }

    /// @dev Purchase after purchase until the hook has nothing left. HyperCore takes every buy-back, and with room for
    ///      two of the smallest fills under the limit the hook never gets stuck on a rest it can't sell.
    function testFuzz_purchases_emptyTheVaultAndCloseTheShort(
        uint256 px_,
        uint256 stock,
        uint256 limit,
        uint256[6] memory wanted
    ) public {
        _setPx(_anyPx(px_));
        stock = bound(stock, 1, 12) * smallest + bound(stock, 0, smallest / UNIT - 1) * UNIT;
        _setLimit(bound(limit, 2 * smallest / UNIT, 6 * smallest / UNIT));
        _hold(stock);

        for (uint256 i; i < wanted.length; ++i) {
            _buy(bound(wanted[i], 1, stock));
            _settle();
            assertEq(core.szi(hedge), -_coreUnits(vault.inventory()), "HyperCore took the order");
        }
        while (vault.inventory() != 0) {
            uint256 capacity = _capacity();
            assertGt(capacity, 0, "not stuck");
            _buy(capacity);
            _settle();
        }
        assertEq(core.szi(hedge), 0);
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── the minimum ──────────────────────────────────────────────────────

    /// @dev HyperCore's minimum is behind both, so they move together.
    function test_minFill_isTheVaultsSmallestLiquidation() public view {
        assertEq(hook.MIN_FILL(), vault.MIN_LIQUIDATION());
        assertGt(hook.MIN_FILL(), CORE_MINIMUM);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The vault Idle at any price, with any stock and limit a few times the smallest fill and any short that the
    ///      vault calls hedged.
    function _anySetup(uint256 px_, uint256 stock, uint256 short, uint256 limit)
        internal
        returns (uint256, uint256, uint256)
    {
        _setPx(_anyPx(px_));
        uint256 few = 5 * smallest / UNIT;
        stock = bound(stock, smallest / UNIT, few);
        limit = bound(limit, 1, few);
        _hold(stock * UNIT);
        _setLimit(limit);
        short = bound(short, stock > limit ? stock - limit : 0, stock + limit);
        _forceShort(short);
        return (stock * UNIT, short, limit);
    }

    /// @dev Any price on HyperCore's grid at which the borrower can be liquidated, down to half of that.
    function _anyPx(uint256 seed) internal pure returns (uint256) {
        uint256 highest = START_PX * 76 / 77; // borrowed at 76% LTV, liquidatable over 77%
        uint256 tick = 10 ** SZ_DEC;
        return bound(seed, highest / 2 / tick, highest / tick - 1) * tick;
    }

    function _setPx(uint256 px_) internal {
        _setPrice(px_);
        px = px_;
        smallest = _smallestFill(px_);
    }

    function _setLimit(uint256 units) internal {
        RiskParams.Params memory p = risk.params();
        p.maxUnhedged = uint64(units);
        _setRisk(p);
    }

    /// @dev The most the vault sells in one go, NVDAx.
    function _fullFill() internal view returns (uint256) {
        return Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
    }

    /// @dev HyperCore's short, in Core size units, and a snapshot that shows it.
    function _forceShort(uint256 units) internal {
        core.forcePosition(hedge, -int64(uint64(units)), uint64(units) * _raw(px));
        _post(gateway.executedNonce());
    }

    /// @dev Just over the hook's ask, where the bots keep the pool: the hook sells there, and so does an unwind.
    function _poolOverTheAsk() internal {
        (, uint256 ask,,) = hook.quote();
        _setFills(false); // so that moving the pool doesn't buy from the vault itself
        _alignPool(ask * 10_005 / 10_000);
        _setFills(true);
        _addLiquidity(_poolDepth(), 1000, bytes32(vm.getBlockTimestamp())); // the first range may end above this price
    }

    function _setFills(bool enabled) internal {
        Seiz3HookRemote.Settings memory s = hook.settings();
        s.fillsEnabled = enabled;
        vm.prank(owner);
        hook.setSettings(s);
    }

    /// @dev What the hook offers a buyer right now.
    function _capacity() internal view returns (uint256 capacity) {
        (capacity,,,) = hook.quote();
    }

    /// @dev The vault Idle, with `stock` NVDAx and a short of the same size.
    function _hold(uint256 stock) internal {
        _liquidate(stock);
        _settle();
        assertEq(core.szi(hedge), -_coreUnits(stock), "setup: hedged");
    }

    /// @dev The relayer places the order in flight, HyperCore takes it only if it is worth enough, the keeper syncs.
    function _settle() internal {
        uint64 n = gateway.actionCount();
        if (n != gateway.executedNonce() && _orderValue(n) < CORE_MINIMUM) core.setDropNext(1);
        _relay();
        _sync();
    }

    /// @dev What a gateway order is worth in USDC (6 dec) at the oracle price. A buy's limit price is higher.
    function _orderValue(uint64 nonce) internal view returns (uint256) {
        return uint256(gateway.orders(nonce).sz) * px / 1e8;
    }

    /// @dev Buy exactly `nvdaxOut` on the vault's pool. What the hook doesn't sell comes from the curve.
    function _buy(uint256 nvdaxOut) internal {
        _swap(int256(nvdaxOut));
    }

    /// @dev Buy for exactly `usdcIn`.
    function _spend(uint256 usdcIn) internal {
        _swap(-int256(usdcIn));
    }

    function _swap(int256 amountSpecified) internal {
        bool zeroForOne = !nvdax0;
        vm.prank(buyer);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
