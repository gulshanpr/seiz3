// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {UnwindLib} from "../../src/libs/UnwindLib.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The audit's small leads, first one test each that fails before its fix, then what the fixes promise. The fifth,
///         a short HyperCore closed that nobody notices, is the keeper's: packages/keeper/test/unit/bareStock.test.ts.
///           - The hook sells only to buyers whose price limit allows its ask.
///           - The vault goes by a price of at most `maxStateAge`, in which a crash can't take all of Morpho's bonus.
///           - It isn't activated over a position of an earlier vault.
///           - `maxSlippageBps` lets it sell wherever the pool may rest, and no lower.
contract SmallLeadsTest is RemoteBase {
    uint256 internal constant BPS = 10_000;

    address internal eve = makeAddr("eve");

    /// @dev Lead "the hook fill skips the swap's price limit": whoever names a highest price pays no more than that.
    function test_lead_theHookKeepsToTheBuyersPriceLimit() public {
        _takeAndHedge();
        (, uint256 ask,,) = hook.quote();
        uint256 limit = ask * 97 / 100;

        (uint256 bought, uint256 paid) = _buy(1e18, limit, false);
        assertLe(paid, Units.value(bought, limit), "paid over the limit");
    }

    /// @dev Lead "a liquidation uses a HyperCore price up to two minutes old": in a crash of `START_PX` to `CRASH_PX` in
    ///      two minutes, the stock must be worth what the vault pays for it, at the oldest price the vault goes by.
    function test_lead_aLiquidationAtTheOldestPriceIsWorthWhatItCosts() public {
        _setPrice(CRASH_PX);
        uint256 nowPx = _fallUnseenFor(gateway.maxStateAge());

        uint256 idle = usdc.balanceOf(address(vault));
        _liquidate(SEIZE);
        assertLe(idle - usdc.balanceOf(address(vault)), Units.value(SEIZE, nowPx), "paid more than it is worth");
    }

    /// @dev Lead "two vaults can share one hedge account": a new vault's LPs hold no stock against an old vault's short, so
    ///      its result mustn't reach them.
    function test_lead_anOldVaultsShortIsNotTheNewLpsToCarry() public {
        _secondVault();
        uint64 units = uint64(_coreUnits(SEIZE));
        core.forcePosition(hedge, -int64(units), units * core.markPx());
        _post(0);

        vm.prank(owner);
        try vault.activateCore(CORE_MARGIN) {} catch {}
        uint256 assets = vault.totalAssets();
        core.setPx(_raw(2 * START_PX - CRASH_PX));
        _post(0);
        assertEq(vault.totalAssets(), assets, "the LPs pay for a short that isn't theirs");
    }

    /// @dev Lead "the oracle band is wider than the slippage limit": after the bell the pool may rest as far from the oracle
    ///      as its fee, for nobody earns anything by correcting less. The vault has to be able to sell there.
    function test_lead_theVaultSellsWhereverArbitrageLeavesThePool() public {
        _takeAndHedge();
        _alignPool(CRASH_PX);
        _addLiquidity(POOL_DEPTH, 1000, "crash"); // the base's own ends here
        uint256 rest = hook.settings().feeClosed / 100; // pips to bps
        for (uint256 under; under <= rest; under += 10) {
            uint256 id = vm.snapshotState();
            _alignPool(CRASH_PX * (BPS - under) / BPS);
            _wait(risk.cooldown());
            vm.prank(keeper);
            try vault.unwindStep() {}
            catch {
                fail(string.concat("no sale with the pool under the oracle by bps: ", vm.toString(under)));
            }
            vm.revertToState(id);
        }
    }

    // ─── the buyer's price limit ──────────────────────────────────────────

    /// @dev Wherever the pool is, whatever is asked for and whichever side is fixed: what comes from the vault costs no more
    ///      than the limit, and the curve keeps to it as always (its fee comes on top). Under the ask nothing is bought.
    function testFuzz_priceLimit_isKept(uint256 amount, uint256 limit, uint256 poolPx, bool exactIn) public {
        _takeAndHedge();
        (, uint256 ask, uint24 fee,) = hook.quote();
        _alignPool(bound(poolPx, ask, START_PX));
        limit = bound(limit, ask * 9 / 10, START_PX * 21 / 20);
        uint256 stock = vault.inventory();
        // half the time no more than the hook sells, in whole Core size units: then nothing is left for the curve to refuse
        amount = bound(amount, 1, 2 * uint256(risk.get().maxUnhedged)) * 10 ** (18 - SZ_DEC);

        (uint256 bought, uint256 paid) = _buy(amount, limit, exactIn);
        uint256 fromVault = stock - vault.inventory();
        if (limit < ask) assertEq(bought, 0, "the swap reverts, as it does on the curve alone");
        uint256 curve = Units.value(bought - fromVault, limit) * 1e6 / (1e6 - fee);
        assertLe(paid, Units.value(fromVault, ask) + curve + 3);
    }

    /// @dev The ask itself is enough of a limit, and a higher one buys nothing more from the vault and for no more.
    function testFuzz_priceLimit_atTheAskOrOverIt_changesNothing(uint256 units, uint256 limit, bool exactIn) public {
        _takeAndHedge();
        (uint256 capacity, uint256 ask,,) = hook.quote();
        uint256 unit = 10 ** (18 - SZ_DEC);
        uint256 amount = bound(units, _smallestFill(CRASH_PX) / unit, capacity / unit) * unit;
        limit = bound(units ^ limit, 0, 1) == 0 ? ask : bound(limit, ask, 10 * ask);

        uint256 stock = vault.inventory();
        (uint256 bought, uint256 paid) = _buy(amount, limit, exactIn);
        assertEq(stock - vault.inventory(), amount);
        assertEq(bought, amount, "all of it from the vault");
        assertApproxEqAbs(paid, Units.value(amount, ask), 1);
    }

    // ─── the age of the price ─────────────────────────────────────────────

    /// @dev In such a crash, whenever a liquidation lands and whatever its size: the stock is worth what it cost, the short
    ///      is sent again at the new price if it missed the old one, and the LPs end up with no less.
    function testFuzz_oldPrice_aCrashCostsTheLpsNothing(uint256 units, uint256 age) public {
        _setPrice(CRASH_PX);
        uint256 seized = bound(units, _minUnits(CRASH_PX), uint64(_coreUnits(SEIZE))) * 10 ** (18 - SZ_DEC);
        uint256 nowPx = _fallUnseenFor(bound(age, 0, gateway.maxStateAge()));

        uint256 idle = usdc.balanceOf(address(vault));
        _liquidate(seized);
        assertLe(idle - usdc.balanceOf(address(vault)), Units.value(seized, nowPx));
        for (uint256 i; i < 2; ++i) {
            _relay();
            _sync();
        }
        uint256 missing = uint64(_coreUnits(seized) + core.szi(hedge));
        assertLe(missing, risk.get().maxUnhedged, "hedged, as the vault counts it");
        assertEq(vault.pauseFlags(), 0);
        assertGe(vault.totalAssets() + vault.lockedGain(), idle, "the LPs paid for the crash");
    }

    function testFuzz_oldPrice_isRefused(uint256 age) public {
        _setPrice(CRASH_PX);
        uint64 observedAt = gateway.lastSnapshot().observedAt;
        _nextBlock(bound(age, uint256(gateway.maxStateAge()) + 1, 1 days));

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, observedAt));
        vault.liquidate(market, borrower, SEIZE);
    }

    /// @dev With a heartbeat of a third of `maxStateAge`, as its comment asks for, the vault goes on working when one
    ///      snapshot doesn't come: it has the next one before the last is too old, with a third to spare for its way there.
    function test_oldPrice_oneMissedHeartbeatStopsNothing() public {
        _setPrice(CRASH_PX);
        uint256 heartbeat = gateway.maxStateAge() / 3;
        _nextBlock(2 * heartbeat + heartbeat / 2);

        assertEq(vault.maxDeposit(eve), type(uint256).max);
        _liquidate(SEIZE);
        _relay();
        _sync();
        _nextBlock(2 * heartbeat + heartbeat / 2);
        assertGt(vault.totalAssets(), 0);
        assertEq(vault.maxDeposit(eve), type(uint256).max);
    }

    // ─── activation ───────────────────────────────────────────────────────

    /// @dev Long or short, a position HyperCore takes an order for has to be closed first, and anyone can do that through the
    ///      new vault. Then the price moves nothing. A smaller one can't be closed, and moves next to nothing.
    function testFuzz_activation_waitsForThePositionToBeClosed(int64 szi, uint256 px) public {
        _secondVault();
        szi = int64(bound(szi, -2 * _coreUnits(SEIZE), 2 * _coreUnits(SEIZE)));
        core.forcePosition(hedge, szi, _abs(szi) * core.markPx());
        _post(0);
        uint256 value = Units.value(Units.fromCoreSize(_abs(szi), SZ_DEC), START_PX);
        bool open = value >= vault.MIN_LIQUIDATION();

        if (open) {
            vm.prank(owner);
            vm.expectRevert(ISeiz3Vault.HedgeDrift.selector);
            vault.activateCore(CORE_MARGIN);
            _sync();
            _relay();
            _sync();
            assertEq(core.szi(hedge), 0);
        }
        uint256 margin = core.accountValue(hedge);
        vm.prank(owner);
        vault.activateCore(margin);

        uint256 assets = vault.totalAssets();
        px = bound(px, CRASH_PX / 1e3, (2 * START_PX - CRASH_PX) / 1e3) * 1e3; // on HyperCore's price grid
        _setPrice(px);
        uint256 move = px > START_PX ? px - START_PX : START_PX - px;
        assertApproxEqAbs(vault.totalAssets(), assets, open ? 0 : value * move / START_PX + 2);
    }

    /// @dev Only the first call looks at the position: later ones do nothing, as before, with the vault's own short open.
    function test_activation_againWithItsOwnShort_doesNothing() public {
        _takeAndHedge();
        vm.prank(owner);
        vault.activateCore(0);
        assertEq(vault.coreMargin(), CORE_MARGIN);
    }

    // ─── the slippage limit ───────────────────────────────────────────────

    /// @dev Deep or thin, the pool takes some of the stock wherever arbitrage may leave it. Wherever else somebody moves it,
    ///      the vault sells for at most `maxSlippageBps` less than the oracle price or not at all.
    function testFuzz_slippage_sellsWhereThePoolMayRest_andNowhereForLess(uint256 depth, uint256 offBps, bool above)
        public
    {
        RiskParams.Params memory r = risk.get();
        uint256 px = _ownPool(bound(depth, 100e6, POOL_DEPTH));
        offBps = bound(offBps, 0, r.oracleBandBps);
        _alignPool(px * (above ? BPS + offBps : BPS - offBps) / BPS);
        _wait(risk.cooldown());

        uint256 idle = usdc.balanceOf(address(vault));
        uint256 stock = vault.inventory();
        vm.prank(keeper);
        try vault.unwindStep() {
            uint256 value = Units.value(stock - vault.inventory(), px);
            assertGt(value, 0);
            assertGe(usdc.balanceOf(address(vault)) - idle, value * (BPS - r.maxSlippageBps) / BPS);
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), ISeiz3Vault.Slippage.selector);
            assertFalse(above, "over the oracle it always sells");
            assertGt(offBps, hook.settings().feeClosed / 100, "it has to sell there");
        }
    }

    /// @dev Why it is what it is. Whoever controls the pool's liquidity can take up to this much per sale, so it is no higher
    ///      than a sale needs: change it with the hook's fees or `maxImpactBps`.
    function test_slippage_limitIsWhatASaleCanCost() public view {
        Seiz3HookRemote.Settings memory s = hook.settings();
        RiskParams.Params memory r = risk.get();
        assertEq(r.maxSlippageBps, s.feeOpen / 100 + r.maxImpactBps / 2 + s.feeClosed / 100);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev HyperCore falls as fast as from `START_PX` to `CRASH_PX` in two minutes, for `age` seconds since its last
    ///      snapshot, and the relayer is silent.
    function _fallUnseenFor(uint256 age) internal returns (uint256 nowPx) {
        core.setPx(_raw(CRASH_PX - CRASH_PX * (START_PX - CRASH_PX) / START_PX * age / 2 minutes));
        nowPx = Units.pxToUsdc(core.oraclePx(), SZ_DEC);
        if (age != 0) _nextBlock(age);
    }

    /// @dev Another vault and gateway on the same hedge account, with the LP's deposit but not activated.
    function _secondVault() internal {
        gateway = new HyperCoreGateway(owner, creForwarder, relayer, PERP_INDEX, DEX);
        vault = _newVault();
        vm.prank(owner);
        gateway.setAccount(address(vault));
        _deposit(lp, LP_DEPOSIT);
    }

    /// @dev The vault holds stock, at a price past the end of the base's liquidity: only `depth` is there.
    function _ownPool(uint256 depth) internal returns (uint256 px) {
        _takeAndHedge();
        px = CRASH_PX * 97 / 100 / 1e3 * 1e3; // on HyperCore's price grid
        _setPrice(px);
        _alignPool(px);
        _addLiquidity(depth, 1000, "own");
    }

    /// @dev `eve` buys `amount` NVDAx, or for what that costs at the ask, and names a highest price. Nothing is bought if the
    ///      swap reverts.
    function _buy(uint256 amount, uint256 highest, bool exactIn) internal returns (uint256 bought, uint256 paid) {
        (, uint256 ask,,) = hook.quote();
        uint256 money = 10 * Units.value(amount, START_PX);
        usdc.mint(eve, money);
        uint256 usdcBefore = usdc.balanceOf(eve);
        uint256 nvdaxBefore = nvdax.balanceOf(eve);
        vm.startPrank(eve);
        usdc.approve(address(swapRouter), money);
        try swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: !nvdax0,
                amountSpecified: exactIn ? -int256(Math.ceilDiv(amount * ask, 1e18)) : int256(amount),
                sqrtPriceLimitX96: UnwindLib.sqrtPriceAt(highest, nvdax0)
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {}
            catch {}
        vm.stopPrank();
        bought = nvdax.balanceOf(eve) - nvdaxBefore;
        paid = usdcBefore - usdc.balanceOf(eve);
    }
}

/// @notice The same with the pool's two tokens the other way round, which turns every price and price limit over.
contract SmallLeadsOtherOrderTest is SmallLeadsTest {
    function setUp() public override {
        uint64 n = vm.getNonce(address(this)); // RemoteBase deploys USDC first, then NVDAx
        bool usual = _usdcFirst(n);
        while (_usdcFirst(n) == usual) ++n;
        vm.setNonce(address(this), n);
        super.setUp();
        assertEq(nvdax0, usual, "the other order");
    }

    function _usdcFirst(uint64 n) internal view returns (bool) {
        return vm.computeCreateAddress(address(this), n) < vm.computeCreateAddress(address(this), n + 1);
    }
}
