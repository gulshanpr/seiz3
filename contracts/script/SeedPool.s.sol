// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {MockNVDAx} from "../src/mocks/MockNVDAx.sol";
import {PoolSeeder} from "../src/mocks/PoolSeeder.sol";
import {UnwindLib} from "../src/libs/UnwindLib.sol";
import {Units} from "../src/libs/Units.sol";
import {DeployHelpers} from "./DeployHelpers.sol";

/// @notice Initialises the NVDAx/USDC v4 pool (first run) and adds liquidity through PoolSeeder.
/// THIN=true seeds weekend conditions; THIN=false adds the "Monday" deep liquidity. With a `thinPoolKey` in the
/// deployment file (DeployRemote.s.sol writes one), THIN=true seeds market A's separate pool instead of the vault's.
/// The deployer must hold USDC_AMOUNT USDC; NVDAx is minted if the deployer owns MockNVDAx.
///
/// PRICE_USD6 is the price to trust, HyperCore's oracle. The pool's own price isn't one: moving it is free while the
/// pool is empty, and anyone can create market A's pool first (the vault's hook lets only its owner). A pool that is off
/// is moved back before it gets liquidity, or the script stops.
///
///   NETWORK=base-sepolia THIN=true PRICE_USD6=217000000 \
///     forge script script/SeedPool.s.sol --rpc-url $RPC --broadcast --slow
contract SeedPool is Script {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 constant BPS = 10_000;
    /// @dev What moving a pool back to the oracle may spend, as a part of what is being seeded. An empty pool moves for
    ///      free; this covers dust that someone left in the way.
    uint256 public constant MOVE_BUDGET_BPS = 100;

    struct Config {
        PoolSeeder seeder;
        PoolKey key;
        address usdc;
        address nvdax;
        bool nvdax0;
        bool thin;
        uint256 oraclePrice; // USDC (6 dec) per NVDAx
        uint256 usdcAmount;
        uint256 rangeBps;
    }

    /// @dev The pool trades too far from the oracle, and moving it back takes more than the budget.
    error PoolOffOracle(uint256 poolPrice, uint256 oraclePrice);

    function run() external {
        seed(_config());
    }

    /// @notice Everything `run` does once it has read the environment and the deployment file.
    function seed(Config memory c) public {
        vm.startBroadcast();
        uint160 sqrtPriceX96 = _poolAtOracle(c);
        uint256 price = UnwindLib.usdcPerNvdaxAt(sqrtPriceX96, c.nvdax0);
        uint256 nvdaxAmount = c.usdcAmount * 1e18 / price;
        (int24 tickLower, int24 tickUpper) = _range(price, c.rangeBps, c.nvdax0, c.key.tickSpacing);
        uint128 liquidity = _liquidity(c, sqrtPriceX96, tickLower, tickUpper, nvdaxAmount);

        _fundLiquidity(c, sqrtPriceX96, tickLower, tickUpper, liquidity);
        // separate salts so the thin and deep positions can be pulled independently
        c.seeder
            .modifyLiquidity(c.key, tickLower, tickUpper, int256(uint256(liquidity)), bytes32(uint256(c.thin ? 0 : 1)));
        vm.stopBroadcast();

        console.log(c.thin ? "thin liquidity added" : "deep liquidity added", liquidity);
        console.log("pool price (USDC 6 dec per NVDAx)", price);
    }

    function _config() internal view returns (Config memory c) {
        string memory network = vm.envOr("NETWORK", string("base-sepolia"));
        string memory dep = vm.readFile(DeployHelpers.deploymentPath(vm.projectRoot(), network));
        c.seeder = PoolSeeder(vm.parseJsonAddress(dep, ".poolSeeder"));
        c.usdc = vm.parseJsonAddress(dep, ".usdc");
        c.nvdax = vm.parseJsonAddress(dep, ".nvdax");
        c.thin = vm.envOr("THIN", true);
        // weekend depth lives on market A's own hookless pool; the vault's hooked pool gets the Monday depth.
        // Keys come from the deployment file: the vault's names the hook, so it can't be rebuilt from tokens alone.
        c.key = _key(dep, c.thin && vm.keyExistsJson(dep, ".thinPoolKey") ? ".thinPoolKey" : ".poolKey");
        c.nvdax0 = Currency.unwrap(c.key.currency0) == c.nvdax;
        c.oraclePrice = vm.envUint("PRICE_USD6"); // no default: a stale one would move the pool to the wrong price
        c.usdcAmount = vm.envOr("USDC_AMOUNT", c.thin ? uint256(2000e6) : uint256(200_000e6));
        c.rangeBps = vm.envOr("RANGE_BPS", c.thin ? uint256(300) : uint256(1000));
    }

    function _key(string memory dep, string memory at) internal pure returns (PoolKey memory key) {
        key.currency0 = Currency.wrap(vm.parseJsonAddress(dep, string.concat(at, ".currency0")));
        key.currency1 = Currency.wrap(vm.parseJsonAddress(dep, string.concat(at, ".currency1")));
        key.fee = uint24(vm.parseJsonUint(dep, string.concat(at, ".fee")));
        key.tickSpacing = int24(vm.parseJsonInt(dep, string.concat(at, ".tickSpacing")));
        key.hooks = IHooks(vm.parseJsonAddress(dep, string.concat(at, ".hooks")));
    }

    /// @dev Create the pool at the oracle price, or make sure an existing one trades there: within the band the vault
    ///      itself trades in, which the pool bot keeps a live pool to. A pool further off is moved to the oracle.
    function _poolAtOracle(Config memory c) internal returns (uint160 sqrtPriceX96) {
        IPoolManager poolManager = c.seeder.poolManager();
        uint160 oracleSqrtPriceX96 = UnwindLib.sqrtPriceAt(c.oraclePrice, c.nvdax0);
        (sqrtPriceX96,,,) = poolManager.getSlot0(c.key.toId());
        if (sqrtPriceX96 == 0) {
            // not through the seeder: the vault's hook lets only its owner, the deployer, create the pool
            poolManager.initialize(c.key, oracleSqrtPriceX96);
            return oracleSqrtPriceX96;
        }

        uint256 price = UnwindLib.usdcPerNvdaxAt(sqrtPriceX96, c.nvdax0);
        if (Units.diffBps(price, c.oraclePrice) <= DeployHelpers.defaultRisk().oracleBandBps) return sqrtPriceX96;

        uint256 usdcBudget = c.usdcAmount * MOVE_BUDGET_BPS / BPS;
        _fund(c, usdcBudget, usdcBudget * 1e18 / c.oraclePrice);
        try c.seeder.swapToPrice(c.key, oracleSqrtPriceX96) {}
        catch {
            revert PoolOffOracle(price, c.oraclePrice);
        }
        console.log("pool was off the oracle, moved back from (USDC 6 dec per NVDAx)", price);
        (sqrtPriceX96,,,) = poolManager.getSlot0(c.key.toId());
    }

    function _liquidity(Config memory c, uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint256 nvdaxAmount)
        internal
        pure
        returns (uint128)
    {
        (uint256 amount0, uint256 amount1) = c.nvdax0 ? (nvdaxAmount, c.usdcAmount) : (c.usdcAmount, nvdaxAmount);
        return LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            amount0,
            amount1
        );
    }

    /// @dev Approve what `liquidity` takes at the price it was worked out for, to the unit. The script's own checks run
    ///      before anything is sent, so on chain this is what guards against a price that moved in between: at a higher
    ///      one the liquidity takes more USDC, at a lower one more NVDAx, and adding it reverts (run the script again).
    ///      Approving all of the seed isn't enough: one token is never used up, and the wider the range, the more is left
    ///      over and the further the price can move.
    function _fundLiquidity(Config memory c, uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
    {
        // rounded up, as the PoolManager does
        uint256 amount0 =
            SqrtPriceMath.getAmount0Delta(sqrtPriceX96, TickMath.getSqrtPriceAtTick(tickUpper), liquidity, true);
        uint256 amount1 =
            SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(tickLower), sqrtPriceX96, liquidity, true);
        (uint256 usdcAmount, uint256 nvdaxAmount) = c.nvdax0 ? (amount1, amount0) : (amount0, amount1);
        _fund(c, usdcAmount, nvdaxAmount);
    }

    /// @dev Approve exactly what the next call may spend, and mint the NVDAx that is missing. Never approve more.
    function _fund(Config memory c, uint256 usdcAmount, uint256 nvdaxAmount) internal {
        (, address deployer,) = vm.readCallers();
        if (IERC20(c.nvdax).balanceOf(deployer) < nvdaxAmount) MockNVDAx(c.nvdax).mint(deployer, nvdaxAmount);
        IERC20(c.usdc).approve(address(c.seeder), usdcAmount);
        IERC20(c.nvdax).approve(address(c.seeder), nvdaxAmount);
    }

    /// @dev ±rangeBps around `price`, widened outwards to the tick spacing. Ticks run in currency1/currency0,
    ///      so when NVDAx is currency1 a higher USDC price is a lower tick.
    function _range(uint256 price, uint256 rangeBps, bool nvdax0, int24 spacing)
        internal
        pure
        returns (int24 lower, int24 upper)
    {
        int24 a = TickMath.getTickAtSqrtPrice(UnwindLib.sqrtPriceAt(price * (BPS - rangeBps) / BPS, nvdax0));
        int24 b = TickMath.getTickAtSqrtPrice(UnwindLib.sqrtPriceAt(price * (BPS + rangeBps) / BPS, nvdax0));
        (int24 lo, int24 hi) = a < b ? (a, b) : (b, a);
        lower = _floor(lo, spacing);
        upper = _floor(hi, spacing) + spacing;
    }

    function _floor(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 c = tick / spacing;
        if (tick < 0 && tick % spacing != 0) c--;
        return c * spacing;
    }
}
