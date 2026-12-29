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
///      deployed everything and runs SeedPool.s.sol. The cases run on both pools it seeds and in both token orders.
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

    /// @dev What `scripts/base-stack.sh up` seeds each pool with.
    function _seedUsdc() internal pure returns (uint256) {
        return _thin() ? 2000e6 : 200_000e6;
    }

    function _config() internal view returns (SeedPool.Config memory) {
        return SeedPool.Config({
            seeder: seeder,
            key: pool,
            usdc: address(usdc),
            nvdax: address(nvdax),
            nvdax0: nvdax0,
            thin: _thin(),
            oraclePrice: START_PX,
            usdcAmount: _seedUsdc(),
            rangeBps: _thin() ? 300 : 1000
        });
    }

    // ─── the attacker ─────────────────────────────────────────────────────

    /// @dev Creating a pool is open to everyone, and so is choosing its first price.
    function _createPoolAt(uint256 price) internal {
        vm.prank(attacker);
        pm.initialize(pool, UnwindLib.sqrtPriceAt(price, nvdax0));
    }

    /// @dev Trade the pool to `price` through the public router. Returns what the attacker gained, with NVDAx counted
    ///      at the oracle price.
    function _tradeTo(uint256 price) internal returns (int256 gain) {
        uint160 target = UnwindLib.sqrtPriceAt(price, nvdax0);
        uint160 current = _sqrtPrice();
        if (target == current) return 0;
        usdc.mint(attacker, 10_000_000e6);
        _mintNvdax(attacker, 100_000e18);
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
        gain = inUsdc + inNvdax * int256(START_PX) / 1e18;
    }

    /// @dev What the attacker gains from the seeded pool: trade it to the oracle, less the pool's fee, beyond which a
    ///      trade loses money.
    function _arbitrage() internal returns (int256) {
        uint256 fee = _thin() ? 5 : 30; // bps
        uint256 price = _price();
        if (price > START_PX * (10_000 + fee) / 10_000) return _tradeTo(START_PX * (10_000 + fee) / 10_000);
        if (price < START_PX * (10_000 - fee) / 10_000) return _tradeTo(START_PX * (10_000 - fee) / 10_000);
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

    /// @dev The most a stranger may gain from the seed: half a percent, the pool being off by the vault's 1.5% band.
    function _dust() internal pure returns (int256) {
        return int256(_seedUsdc() / 200);
    }

    function _assertSeededAtTheOracle() internal {
        assertApproxEqRel(_price(), START_PX, 1e12, "seeded at the oracle");
        assertGt(pm.getLiquidity(pool.toId()), 0);
        assertEq(_arbitrage(), 0, "nothing to take");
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
        return usdc.balanceOf(who) + Units.value(nvdax.balanceOf(who), START_PX);
    }

    // ─── the attack, refused ──────────────────────────────────────────────

    /// @dev One call, no money: create the pool first at ten times the price. Before the fix the seed went in there.
    function test_strangerCreatesThePoolAtTenTimesThePrice() public {
        _createPoolAt(10 * START_PX);
        script.seed(_config());
        _assertSeededAtTheOracle();
    }

    /// @dev The same the other way: a tenth of the price, for the minted NVDAx.
    function test_strangerCreatesThePoolAtATenthOfThePrice() public {
        _createPoolAt(START_PX / 10);
        script.seed(_config());
        _assertSeededAtTheOracle();
    }

    /// @dev Creating the pool at the right price doesn't help on its own: a swap through an empty pool costs nothing.
    function test_strangerMovesAnEmptyPoolForFree() public {
        vm.prank(owner);
        seeder.initialize(pool, UnwindLib.sqrtPriceAt(START_PX, nvdax0));
        assertEq(_tradeTo(10 * START_PX), 0, "no liquidity: the move is free");
        script.seed(_config());
        _assertSeededAtTheOracle();
    }

    /// @dev The report's check would let this price through (off by `rangeBps`), and it was worth 7,619 USDC on the
    ///      vault's pool.
    function test_aPriceInsideTheSeedsRangeIsMovedBackToo() public {
        _createPoolAt(START_PX * (10_000 + _config().rangeBps) / 10_000);
        script.seed(_config());
        _assertSeededAtTheOracle();
    }

    /// @dev Any first price at all, down to the ends of the pool's range.
    function testFuzz_noFirstPriceIsWorthSetting(uint160 sqrtPriceX96) public {
        sqrtPriceX96 = uint160(bound(sqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        vm.prank(attacker);
        pm.initialize(pool, sqrtPriceX96);
        script.seed(_config());
        assertLe(Units.diffBps(_price(), START_PX), DeployHelpers.defaultRisk().oracleBandBps);
        assertLe(_arbitrage(), _dust());
    }

    /// @dev The same where it pays best: just around the band the script leaves alone.
    function testFuzz_noPriceNearTheOracleIsWorthSetting(uint256 price) public {
        _createPoolAt(bound(price, START_PX * 95 / 100, START_PX * 105 / 100));
        script.seed(_config());
        assertLe(_arbitrage(), _dust());
    }

    // ─── a way out that costs next to nothing ─────────────────────────────

    /// @dev Dust in the way doesn't block the seed, and whoever left it pays for it.
    function test_dustInTheWayIsBoughtOut() public {
        uint256[2] memory prices = [START_PX * 2, START_PX / 2];
        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < prices.length; ++i) {
            _createPoolAt(prices[i]);
            _leaveInTheWay(_seedUsdc() / 200);
            script.seed(_config());
            _assertSeededAtTheOracle();
            assertLt(_takeBack(), left.cost, "it traded at worse prices than the oracle's");
            vm.revertToState(snapshot);
        }
    }

    /// @dev With real liquidity in the way the script stops, names both prices, and has spent nothing.
    function test_aPoolThatCostsTooMuchToMoveIsRefused() public {
        _createPoolAt(START_PX * 2);
        _leaveInTheWay(_seedUsdc());
        uint256 poolPrice = _price();
        uint256 before = _wealth(owner);
        SeedPool.Config memory c = _config();
        vm.expectRevert(abi.encodeWithSelector(SeedPool.PoolOffOracle.selector, poolPrice, START_PX));
        script.seed(c);
        assertEq(_wealth(owner), before);
        assertEq(_price(), poolPrice);
    }

    // ─── between the script's checks and its transactions ─────────────────

    /// @dev `forge script` runs the script first and sends what it recorded afterwards, one transaction at a time. A
    ///      stranger who sets any price between two of them gets the seed refused, or gains next to nothing.
    function testFuzz_strangerMovesThePriceBetweenTwoTransactions(uint256 at, uint256 price, uint256 first) public {
        first = bound(first, 0, 2);
        if (first == 1) _createPoolAt(10 * START_PX); // the script has a pool to move back
        if (first == 2) _createPoolAt(START_PX / 10);
        Transaction[] memory txs = _simulate();
        at = bound(at, 0, txs.length - 1);
        price = bound(price, START_PX / 10, START_PX * 10);
        for (uint256 i; i < txs.length; ++i) {
            if (i == at) _setPriceForFree(price);
            vm.prank(owner);
            (bool ok,) = txs[i].to.call(txs[i].data);
            if (!ok) break; // `--slow` stops at the first one that fails
        }
        assertLe(_arbitrage(), _dust());
    }

    /// @dev The same where it could pay: a price the script leaves alone, then a nudge just before the liquidity.
    function testFuzz_strangerNudgesThePriceBeforeTheLiquidity(uint256 first, uint256 price) public {
        _createPoolAt(bound(first, START_PX * 985 / 1000, START_PX * 1015 / 1000));
        Transaction[] memory txs = _simulate();
        for (uint256 i; i < txs.length; ++i) {
            if (i == txs.length - 1) _setPriceForFree(bound(price, START_PX * 97 / 100, START_PX * 103 / 100));
            vm.prank(owner);
            (bool ok,) = txs[i].to.call(txs[i].data);
            if (!ok) break;
        }
        assertLe(_arbitrage(), _dust());
    }

    /// @dev Left alone, the recorded transactions do what the script did.
    function test_theRecordedTransactionsSeedThePool() public {
        _createPoolAt(10 * START_PX);
        Transaction[] memory txs = _simulate();
        for (uint256 i; i < txs.length; ++i) {
            vm.prank(owner);
            (bool ok,) = txs[i].to.call(txs[i].data);
            assertTrue(ok);
        }
        _assertSeededAtTheOracle();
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
        vm.revertToState(snapshot);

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

    function test_aNewPoolIsCreatedAtTheOracle() public {
        uint256 before = usdc.balanceOf(owner);
        script.seed(_config());
        _assertSeededAtTheOracle();
        assertApproxEqRel(before - usdc.balanceOf(owner), _seedUsdc(), 0.05e18, "all of it goes in");
    }

    /// @dev Topping up a pool that trades inside the vault's band doesn't move it.
    function testFuzz_aPoolInsideTheBandKeepsItsPrice(uint256 price) public {
        script.seed(_config());
        price = bound(price, START_PX * 9860 / 10_000, START_PX * 10_140 / 10_000);
        _tradeTo(price);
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
