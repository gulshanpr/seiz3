// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {RiskParams} from "../../src/RiskParams.sol";
import {UnwindLib} from "../../src/libs/UnwindLib.sol";
import {Units} from "../../src/libs/Units.sol";
import {MockNVDAx} from "../../src/mocks/MockNVDAx.sol";
import {MockUSDC} from "../../src/mocks/MockUSDC.sol";
import {PoolSeeder} from "../../src/mocks/PoolSeeder.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {SeedPool} from "../../script/SeedPool.s.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 11 (.solidity-auditor/runs/20261223-030250/full-report.md): anyone can create the pool, or
///         move its price while it is empty, before SeedPool.s.sol adds liquidity. The script took whatever price it
///         found, so whoever set it bought the seed's tokens for a fraction of their value: 178,815 USDC of the 200,000
///         that go into the vault's pool. Now the script adds liquidity at HyperCore's price or not at all.
/// @dev The stack as DeployRemote.s.sol leaves it, with the pool not created yet: `forge script`'s default sender
///      deployed everything and runs SeedPool.s.sol. The cases run on both pools it seeds and in both token orders, at
///      any oracle price, seed and range (`_use`). What they expect comes from that setup, the vault's band and the
///      pool's fee, so none of them hangs on one set of numbers.
abstract contract SeedPoolPriceBase is RemoteBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal constant LOW = 0x1111111111111111111111111111111111111111;
    address internal constant HIGH = 0x2222222222222222222222222222222222222222;

    address internal attacker = makeAddr("attacker");
    SeedPool internal script;
    PoolKey internal pool; // the one this case seeds

    struct Position {
        PoolSeeder seeder;
        int24 lower;
        int24 upper;
        int256 liquidity;
        uint256 cost; // what went in, with NVDAx counted at the oracle price
    }

    Position internal left; // the attacker's own liquidity

    struct Setup {
        uint256 oraclePx;
        uint256 seedUsdc;
        uint256 rangeBps;
    }

    // what this case seeds with: `scripts/base-stack.sh up`'s numbers unless `_use` changes them
    uint256 internal oraclePx = START_PX;
    uint256 internal seedUsdc = _thin() ? 2000e6 : 200_000e6;
    uint256 internal rangeBps = _thin() ? 300 : 1000;
    uint256 internal checkedPx; // the pool's price when the simulated script added its liquidity

    function setUp() public virtual override {
        _chain();
        owner = DEFAULT_SENDER;
        usdc = MockUSDC(_nvdaxFirst() ? HIGH : LOW);
        nvdax = MockNVDAx(_nvdaxFirst() ? LOW : HIGH);
        deployCodeTo("MockUSDC.sol:MockUSDC", address(usdc));
        deployCodeTo("MockNVDAx.sol:MockNVDAx", abi.encode(owner), address(nvdax));
        _deployMorpho();
        pm = _poolManager();
        seeder = new PoolSeeder(owner, pm);
        swapRouter = new PoolSwapTest(pm);

        risk = new RiskParams(owner, creForwarder, DeployHelpers.defaultRisk());
        gateway = new HyperCoreGateway(owner, creForwarder, relayer, PERP_INDEX, DEX);
        hook = _deployHook(pm, owner);
        key = DeployHelpers.poolKey(address(usdc), address(nvdax), address(hook));
        nvdax0 = Currency.unwrap(key.currency0) == address(nvdax);
        assertEq(nvdax0, _nvdaxFirst());
        vault = _newVault();
        vm.startPrank(owner);
        hook.setVault(vault);
        // the attacker sells when it is cheapest: with the market open, at 0.3%
        Seiz3HookRemote.Settings memory s = hook.settings();
        s.feeClosed = s.feeOpen;
        hook.setSettings(s);
        vm.stopPrank();

        pool = _thin() ? DeployHelpers.thinPoolKey(address(usdc), address(nvdax)) : key;
        script = new SeedPool();
        usdc.mint(owner, 10_000_000e6); // RemoteInfra.s.sol's mint
    }

    // ─── the case ─────────────────────────────────────────────────────────

    /// @dev Market A's hookless pool, or the vault's.
    function _thin() internal pure virtual returns (bool);

    /// @dev NVDAx is currency0.
    function _nvdaxFirst() internal pure virtual returns (bool);

    /// @dev Any setup the script can be run with; one run in four keeps the usual one.
    function _use(Setup memory s) internal {
        if (s.oraclePx % 4 == 0) return;
        oraclePx = bound(s.oraclePx, 1e6, 10_000e6);
        seedUsdc = bound(s.seedUsdc, 100e6, 5_000_000e6);
        rangeBps = bound(s.rangeBps, 1, 9000);
        usdc.mint(owner, 3 * seedUsdc);
    }

    /// @dev How far off the oracle the script leaves a pool alone.
    function _bandBps() internal pure returns (uint256) {
        return DeployHelpers.defaultRisk().oracleBandBps;
    }

    /// @dev `bps` over (or under) the oracle.
    function _off(int256 bps) internal view returns (uint256) {
        return oraclePx * uint256(10_000 + bps) / 10_000;
    }

    function _config() internal view returns (SeedPool.Config memory) {
        return SeedPool.Config({
            seeder: seeder,
            key: pool,
            usdc: address(usdc),
            nvdax: address(nvdax),
            nvdax0: nvdax0,
            thin: _thin(),
            oraclePrice: oraclePx,
            usdcAmount: seedUsdc,
            rangeBps: rangeBps
        });
    }

    // ─── the attacker ─────────────────────────────────────────────────────

    /// @dev Creating market A's pool is open to everyone, and so is choosing its first price. Only the hook's owner
    ///      creates the vault's pool (audit finding 13), but until it is seeded a stranger moves its price for free
    ///      (`testFuzz_strangerMovesAnEmptyPoolForFree`), which leaves it the same as if they had created it there.
    function _createPoolAt(uint256 price) internal {
        _createPoolAtSqrt(UnwindLib.sqrtPriceAt(price, nvdax0));
    }

    function _createPoolAtSqrt(uint160 sqrtPriceX96) internal {
        vm.prank(_thin() ? attacker : owner);
        pm.initialize(pool, sqrtPriceX96);
    }

    /// @dev Trade the pool to `price` through the public router. Returns what the attacker gained, with NVDAx counted
    ///      at the oracle price.
    function _tradeTo(uint256 price) internal returns (int256 gain) {
        uint160 target = UnwindLib.sqrtPriceAt(price, nvdax0);
        uint160 current = _sqrtPrice();
        if (target == current) return 0;
        usdc.mint(attacker, 100 * seedUsdc); // more than any of these trades takes
        _mintNvdax(attacker, 100 * seedUsdc * 1e18 / oraclePx);
        vm.startPrank(attacker);
        usdc.approve(address(swapRouter), type(uint256).max);
        nvdax.approve(address(swapRouter), type(uint256).max);
        BalanceDelta d = swapRouter.swap(
            pool,
            IPoolManager.SwapParams({zeroForOne: target < current, amountSpecified: -1e30, sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
        (int256 inNvdax, int256 inUsdc) = nvdax0 ? (d.amount0(), d.amount1()) : (d.amount1(), d.amount0());
        gain = inUsdc + inNvdax * int256(oraclePx) / 1e18;
    }

    /// @dev What the attacker gains from the seeded pool: trade it to the oracle, less the pool's fee, beyond which a
    ///      trade loses money.
    function _arbitrage() internal returns (int256) {
        uint256 fee = _thin() ? pool.fee : hook.settings().feeOpen; // pips
        uint256 high = oraclePx * (1e6 + fee) / 1e6;
        uint256 low = oraclePx * (1e6 - fee) / 1e6;
        uint256 price = _price();
        if (price > high) return _tradeTo(high);
        if (price < low) return _tradeTo(low);
        return 0;
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _sqrtPrice() internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = pm.getSlot0(pool.toId());
    }

    /// @dev USDC (6 dec) per NVDAx in the pool.
    function _price() internal view returns (uint256) {
        return UnwindLib.usdcPerNvdaxAt(_sqrtPrice(), nvdax0);
    }

    /// @dev The most a stranger may gain: all of the seed traded at the far end of the vault's band.
    function _most() internal view returns (int256) {
        return int256(seedUsdc * _bandBps() / (10_000 - _bandBps()));
    }

    function _assertSeededAtTheOracle() internal {
        assertEq(_sqrtPrice(), UnwindLib.sqrtPriceAt(oraclePx, nvdax0), "seeded at the oracle");
        assertGt(pm.getLiquidity(pool.toId()), 0);
        uint256 snapshot = vm.snapshotState();
        assertLe(_tradeTo(_off(int256(_bandBps()))), 1, "buying from it doesn't pay"); // 1: the value's rounding
        vm.revertToState(snapshot);
        assertLe(_tradeTo(_off(-int256(_bandBps()))), 1, "nor does selling to it");
        vm.revertToState(snapshot);
    }

    /// @dev What a stranger gains when the script takes the pool's price for the right one, as it did before the fix.
    ///      Also returns what they were after: the seed's USDC at too high a price, its NVDAx at too low a one.
    function _gainIfThePoolsPriceIsTrusted() internal returns (int256 gain, uint256 atStake) {
        uint256 snapshot = vm.snapshotState();
        SeedPool.Config memory c = _config();
        c.oraclePrice = _price();
        uint160 sqrtPriceX96 = _sqrtPrice();
        script.seed(c);
        assertEq(_sqrtPrice(), sqrtPriceX96, "seeded at the stranger's price");
        atStake = c.oraclePrice > oraclePx
            ? usdc.balanceOf(address(pm))
            : Units.value(nvdax.balanceOf(address(pm)), oraclePx);
        gain = _arbitrage();
        vm.revertToState(snapshot);
    }

    /// @dev Liquidity of the attacker's own around the pool's current price, worth `usdcAmount` a side.
    function _leaveInTheWay(uint256 usdcAmount) internal {
        uint160 sqrtP = _sqrtPrice();
        uint256 nvdaxAmount = usdcAmount * 1e18 / _price();
        int24 tick = TickMath.getTickAtSqrtPrice(sqrtP) / pool.tickSpacing * pool.tickSpacing;
        left.lower = tick - 10 * pool.tickSpacing;
        left.upper = tick + 10 * pool.tickSpacing;
        (uint256 a0, uint256 a1) = nvdax0 ? (nvdaxAmount, usdcAmount) : (usdcAmount, nvdaxAmount);
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(left.lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(left.upper);
        left.liquidity = int256(uint256(LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtLower, sqrtUpper, a0, a1)));
        left.seeder = new PoolSeeder(attacker, pm);

        usdc.mint(attacker, usdcAmount);
        _mintNvdax(attacker, nvdaxAmount);
        uint256 held = _wealth(attacker);
        vm.startPrank(attacker);
        usdc.approve(address(left.seeder), type(uint256).max);
        nvdax.approve(address(left.seeder), type(uint256).max);
        left.seeder.modifyLiquidity(pool, left.lower, left.upper, left.liquidity, 0);
        vm.stopPrank();
        left.cost = held - _wealth(attacker);
    }

    /// @dev Remove it again. Returns what it brings back.
    function _takeBack() internal returns (uint256) {
        uint256 held = _wealth(attacker);
        vm.prank(attacker);
        left.seeder.modifyLiquidity(pool, left.lower, left.upper, -left.liquidity, 0);
        return _wealth(attacker) - held;
    }

    /// @dev What `who` holds, with NVDAx counted at the oracle price.
    function _wealth(address who) internal view returns (uint256) {
        return usdc.balanceOf(who) + Units.value(nvdax.balanceOf(who), oraclePx);
    }

    // ─── the attack, before and after the fix ─────────────────────────────

    /// @dev One call, no money: create the pool first at ten times the price, then sell NVDAx into the seed.
    function testFuzz_strangerCreatesThePoolAtTenTimesThePrice(Setup memory s) public {
        _use(s);
        _createPoolAt(10 * oraclePx);
        _takesMostOfTheSeedOnlyBeforeTheFix();
    }

    /// @dev The same the other way: a tenth of the price, for the minted NVDAx.
    function testFuzz_strangerCreatesThePoolAtATenthOfThePrice(Setup memory s) public {
        _use(s);
        _createPoolAt(oraclePx / 10);
        _takesMostOfTheSeedOnlyBeforeTheFix();
    }

    /// @dev Creating the pool at the right price doesn't help on its own: a swap through an empty pool costs nothing.
    function testFuzz_strangerMovesAnEmptyPoolForFree(Setup memory s) public {
        _use(s);
        uint160 oracleSqrtPriceX96 = UnwindLib.sqrtPriceAt(oraclePx, nvdax0);
        vm.prank(owner);
        pm.initialize(pool, oracleSqrtPriceX96);
        assertEq(_tradeTo(10 * oraclePx), 0, "no liquidity: the move is free");
        _takesMostOfTheSeedOnlyBeforeTheFix();
    }

    function _takesMostOfTheSeedOnlyBeforeTheFix() internal {
        (int256 gain, uint256 atStake) = _gainIfThePoolsPriceIsTrusted();
        assertGt(gain, int256(atStake / 2), "before: the stranger takes most of it");
        script.seed(_config());
        _assertSeededAtTheOracle();
    }

    /// @dev The report's check would let this price through (off by `rangeBps`), and it is worth taking: 7,619 USDC on
    ///      the vault's pool as `up` seeds it.
    function testFuzz_aPriceInsideTheSeedsRangeIsMovedBackToo(Setup memory s) public {
        _use(s);
        rangeBps = bound(rangeBps, 2 * _bandBps(), 9000);
        _createPoolAt(_off(int256(rangeBps)));
        (int256 gain,) = _gainIfThePoolsPriceIsTrusted();
        assertGt(gain, 0, "worth taking");
        script.seed(_config());
        _assertSeededAtTheOracle();
    }

    /// @dev Any first price at all, down to the ends of the pool's range.
    function testFuzz_noFirstPriceIsWorthSetting(Setup memory s, uint160 sqrtPriceX96) public {
        _use(s);
        _createPoolAtSqrt(uint160(bound(sqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1)));
        _seedsInsideTheBandOnly();
    }

    /// @dev The same where it pays best: just around the band the script leaves alone.
    function testFuzz_noPriceNearTheOracleIsWorthSetting(Setup memory s, int256 bps) public {
        _use(s);
        _createPoolAt(_off(bound(bps, -3 * int256(_bandBps()), 3 * int256(_bandBps()))));
        _seedsInsideTheBandOnly();
    }

    /// @dev Inside the vault's band the pool keeps its price; outside it goes to the oracle.
    function _seedsInsideTheBandOnly() internal {
        uint160 sqrtPriceX96 = _sqrtPrice();
        bool inside = Units.diffBps(_price(), oraclePx) <= _bandBps();
        script.seed(_config());
        if (inside) assertEq(_sqrtPrice(), sqrtPriceX96);
        else _assertSeededAtTheOracle();
        assertLe(_arbitrage(), _most());
    }

    // ─── a way out that costs next to nothing ─────────────────────────────

    /// @dev What the script may spend on moving the pool.
    function _moveBudget() internal view returns (uint256) {
        return seedUsdc * script.MOVE_BUDGET_BPS() / 10_000;
    }

    /// @dev Dust in the way doesn't block the seed, and whoever left it pays for it.
    function testFuzz_dustInTheWayIsBoughtOut(Setup memory s, bool above) public {
        _use(s);
        _createPoolAt(above ? oraclePx * 2 : oraclePx / 2);
        _leaveInTheWay(_moveBudget() / 2);
        script.seed(_config());
        _assertSeededAtTheOracle();
        assertLt(_takeBack(), left.cost, "it traded at worse prices than the oracle's");
    }

    /// @dev With real liquidity in the way the script stops, names both prices, and has spent nothing.
    function testFuzz_aPoolThatCostsTooMuchToMoveIsRefused(Setup memory s, bool above) public {
        _use(s);
        _createPoolAt(above ? oraclePx * 2 : oraclePx / 2);
        _leaveInTheWay(_moveBudget() * 10);
        uint256 poolPrice = _price();
        uint256 before = _wealth(owner);
        SeedPool.Config memory c = _config();
        vm.expectRevert(abi.encodeWithSelector(SeedPool.PoolOffOracle.selector, poolPrice, oraclePx));
        script.seed(c);
        assertEq(_wealth(owner), before);
        assertEq(_price(), poolPrice);
    }

    // ─── between the script's checks and its transactions ─────────────────

    /// @dev `forge script` runs the script first and sends what it recorded afterwards, one transaction at a time. A
    ///      stranger may set any price between two of them: the liquidity goes in at the price the script checked, or
    ///      not at all.
    function testFuzz_strangerMovesThePriceBetweenTwoTransactions(
        Setup memory s,
        bool exists,
        uint256 first,
        uint256 at,
        uint256 price
    ) public {
        _use(s);
        if (exists) _createPoolAt(bound(first, oraclePx / 10, oraclePx * 10));
        Transaction[] memory txs = _simulate();
        _sendWithAMoveBefore(txs, bound(at, 0, txs.length - 1), bound(price, oraclePx / 10, oraclePx * 10));
    }

    /// @dev The same where it could pay: a price the script leaves alone, then a move within the seed's own range just
    ///      before the liquidity. The wider the range, the less of one token the liquidity takes; approving that token
    ///      in full left room for a move worth 3.7% of the seed at ±50%, and 11.7% at ±80%.
    function testFuzz_strangerNudgesThePriceBeforeTheLiquidity(Setup memory s, int256 first, int256 nudge) public {
        _use(s);
        _createPoolAt(_off(bound(first, -int256(_bandBps()), int256(_bandBps()))));
        Transaction[] memory txs = _simulate();
        nudge = bound(nudge, -int256(rangeBps), int256(rangeBps));
        _sendWithAMoveBefore(txs, txs.length - 1, checkedPx * uint256(10_000 + nudge) / 10_000);
    }

    function _sendWithAMoveBefore(Transaction[] memory txs, uint256 at, uint256 price) internal {
        bool sent = true;
        for (uint256 i; i < txs.length && sent; ++i) {
            if (i == at) _setPriceForFree(price);
            vm.prank(owner);
            (sent,) = txs[i].to.call(txs[i].data); // `--slow` stops at the first one that fails
        }
        if (sent) {
            assertEq(Units.diffBps(_price(), checkedPx), 0, "at the price the script checked");
        } else {
            assertEq(usdc.balanceOf(address(pm)) + nvdax.balanceOf(address(pm)), 0, "or nothing goes in");
        }
        assertLe(_arbitrage(), _most());
    }

    /// @dev Left alone, the recorded transactions do what the script did.
    function testFuzz_theRecordedTransactionsSeedThePool(Setup memory s, uint256 first) public {
        _use(s);
        _createPoolAt(bound(first, oraclePx / 10, oraclePx * 10));
        Transaction[] memory txs = _simulate();
        for (uint256 i; i < txs.length; ++i) {
            vm.prank(owner);
            (bool ok,) = txs[i].to.call(txs[i].data);
            assertTrue(ok);
        }
        assertEq(_price(), checkedPx);
        assertGt(pm.getLiquidity(pool.toId()), 0);
    }

    struct Transaction {
        address to;
        bytes data;
    }

    /// @dev Run the script, keep the calls it broadcasts, and undo it.
    function _simulate() internal returns (Transaction[] memory txs) {
        uint256 snapshot = vm.snapshotState();
        vm.startStateDiffRecording();
        script.seed(_config());
        Vm.AccountAccess[] memory calls = vm.stopAndReturnStateDiff();
        uint256 price = _price();
        vm.revertToState(snapshot);
        checkedPx = price;

        uint256 n;
        for (uint256 i; i < calls.length; ++i) {
            if (_isBroadcast(calls[i])) n++;
        }
        txs = new Transaction[](n);
        n = 0;
        for (uint256 i; i < calls.length; ++i) {
            if (_isBroadcast(calls[i])) txs[n++] = Transaction(calls[i].account, calls[i].data);
        }
    }

    function _isBroadcast(Vm.AccountAccess memory a) internal view returns (bool) {
        return a.kind == VmSafe.AccountAccessKind.Call && a.accessor == owner;
    }

    /// @dev Create the pool at `price`, or swap an empty one there.
    function _setPriceForFree(uint256 price) internal {
        if (_sqrtPrice() == 0) _createPoolAt(price);
        else assertEq(_tradeTo(price), 0, "free");
    }

    // ─── what the script did before, it still does ────────────────────────

    function testFuzz_aNewPoolIsCreatedAtTheOracle(Setup memory s) public {
        _use(s);
        script.seed(_config());
        _assertSeededAtTheOracle();

        // the seed is as much of each token as it can be: one of them goes in whole
        uint256 nvdaxAmount = seedUsdc * 1e18 / _price();
        uint256 usdcIn = usdc.balanceOf(address(pm));
        uint256 nvdaxIn = nvdax.balanceOf(address(pm));
        assertLe(usdcIn, seedUsdc);
        assertLe(nvdaxIn, nvdaxAmount);
        uint256 usdcPart = usdcIn * 1e18 / seedUsdc;
        uint256 nvdaxPart = nvdaxIn * 1e18 / nvdaxAmount;
        assertApproxEqRel(usdcPart > nvdaxPart ? usdcPart : nvdaxPart, 1e18, 1e14, "one of the two goes in whole");

        // and it was approved to the unit
        assertEq(usdc.allowance(owner, address(seeder)), 0);
        assertEq(nvdax.allowance(owner, address(seeder)), 0);
    }

    /// @dev Topping up a pool that trades inside the vault's band doesn't move it.
    function testFuzz_aPoolInsideTheBandKeepsItsPrice(Setup memory s, int256 bps) public {
        _use(s);
        script.seed(_config());
        _tradeTo(_off(bound(bps, -int256(_bandBps()), int256(_bandBps()))));
        uint160 sqrtPriceX96 = _sqrtPrice();
        uint128 liquidity = pm.getLiquidity(pool.toId());
        script.seed(_config());
        assertEq(_sqrtPrice(), sqrtPriceX96);
        assertGt(pm.getLiquidity(pool.toId()), liquidity);
    }
}

contract SeedVaultPoolTest is SeedPoolPriceBase {
    function _thin() internal pure override returns (bool) {
        return false;
    }

    function _nvdaxFirst() internal pure virtual override returns (bool) {
        return false;
    }
}

contract SeedVaultPoolNvdaxFirstTest is SeedVaultPoolTest {
    function _nvdaxFirst() internal pure override returns (bool) {
        return true;
    }
}

contract SeedThinPoolTest is SeedPoolPriceBase {
    function _thin() internal pure override returns (bool) {
        return true;
    }

    function _nvdaxFirst() internal pure virtual override returns (bool) {
        return false;
    }
}

contract SeedThinPoolNvdaxFirstTest is SeedThinPoolTest {
    function _nvdaxFirst() internal pure override returns (bool) {
        return true;
    }
}
