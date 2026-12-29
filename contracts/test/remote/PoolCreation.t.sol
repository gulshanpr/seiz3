// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {PoolSeeder} from "../../src/mocks/PoolSeeder.sol";
import {UnwindLib} from "../../src/libs/UnwindLib.sol";
import {Units} from "../../src/libs/Units.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {SeedPool} from "../../script/SeedPool.s.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 13 (.solidity-auditor/runs/20261223-030250/full-report.md): the hook let anyone create the
///         vault's pool, at any price. Liquidity added there traded at that price, and whoever picked it took that
///         liquidity for a fraction of its value. Now only the hook's owner creates the pool.
/// @dev The stack as DeployRemote.s.sol leaves it: everything is bound, and the pool isn't created yet. `forge script`'s
///      default sender owns it all and runs SeedPool.s.sol. Every case runs in both token orders.
abstract contract PoolCreationBase is RemoteBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal attacker = makeAddr("attacker");
    SeedPool internal script;
    uint256 internal oraclePx = START_PX; // HyperCore's price, which the pool is created at

    function setUp() public override {
        owner = DEFAULT_SENDER;
        // RemoteBase deploys USDC, then NVDAx: start from a nonce that puts them in the order this case is about
        uint64 n = vm.getNonce(address(this));
        while (
            (vm.computeCreateAddress(address(this), n + 1) < vm.computeCreateAddress(address(this), n)) != _nvdaxFirst()
        ) ++n;
        vm.setNonce(address(this), n);
        super.setUp();
        assertEq(nvdax0, _nvdaxFirst());

        seeder = new PoolSeeder(owner, pm);
        script = new SeedPool();
    }

    /// @dev NVDAx is currency0.
    function _nvdaxFirst() internal pure virtual returns (bool);

    /// @dev Not here: creating the pool is what these tests are about.
    function _seedPool() internal override {}

    // ─── the seed ─────────────────────────────────────────────────────────

    /// @dev Before the fix the attacker's price stood, and they took the liquidity added there: 178,664 of 200,000 USDC
    ///      in a pool created at ten times HyperCore's price.
    function testFuzz_seedIsSafeFromAStrangersPrice(uint160 sqrtPriceX96, uint256 px, uint256 seedUsdc, uint256 bps)
        public
    {
        oraclePx = bound(px, 1e6, 10_000e6);
        seedUsdc = bound(seedUsdc, 1000e6, 1_000_000e6);
        bps = bound(bps, 1, 2000); // to twice the seed's range
        vm.prank(attacker);
        vm.expectRevert(_refused(attacker));
        pm.initialize(key, _anyPrice(sqrtPriceX96));

        _runSeedPool(key, seedUsdc, false);
        assertEq(_sqrtPrice(key), UnwindLib.sqrtPriceAt(oraclePx, nvdax0), "created at HyperCore's price");
        assertGt(pm.getLiquidity(key.toId()), 0);

        uint256 snapshot = vm.snapshotState();
        assertLe(_tradeTo(oraclePx * (10_000 + bps) / 10_000), 1, "buying from it doesn't pay"); // 1: the value's rounding
        vm.revertToState(snapshot);
        assertLe(_tradeTo(oraclePx * (10_000 - bps) / 10_000), 1, "nor does selling to it");
    }

    /// @dev Market A's pool has no hook, and the script creates it the same way.
    function test_seedPoolCreatesBothPools() public {
        PoolKey memory thinPool = DeployHelpers.thinPoolKey(address(usdc), address(nvdax));
        _runSeedPool(thinPool, 2000e6, true);
        _runSeedPool(key, 200_000e6, false);

        uint160 atOracle = UnwindLib.sqrtPriceAt(oraclePx, nvdax0);
        assertEq(_sqrtPrice(thinPool), atOracle);
        assertEq(_sqrtPrice(key), atOracle);
        assertGt(pm.getLiquidity(thinPool.toId()), 0);
        assertGt(pm.getLiquidity(key.toId()), 0);
    }

    // ─── who creates the pool ─────────────────────────────────────────────

    /// @dev At any price: a stranger can't create the pool at the right one either.
    function testFuzz_onlyTheOwnerCreatesThePool(address stranger, uint160 sqrtPriceX96) public {
        // v4 doesn't ask a hook about its own calls; this one has no code that creates a pool
        vm.assume(stranger != owner && stranger != address(hook));
        sqrtPriceX96 = _anyPrice(sqrtPriceX96);

        vm.prank(stranger);
        vm.expectRevert(_refused(stranger));
        pm.initialize(key, sqrtPriceX96);
        assertEq(_sqrtPrice(key), 0, "not created");

        vm.prank(owner);
        pm.initialize(key, sqrtPriceX96);
        assertEq(_sqrtPrice(key), sqrtPriceX96, "the owner's price");
    }

    /// @dev The hook sees the PoolManager's caller, so a contract the owner calls, or owns, doesn't count as the owner:
    ///      nobody can have the owner create the pool by getting a transaction out of them.
    function test_contractBetweenTheOwnerAndThePoolManagerIsRefused() public {
        assertEq(seeder.owner(), owner);
        uint160 sqrtPriceX96 = UnwindLib.sqrtPriceAt(oraclePx, nvdax0);
        vm.prank(owner, owner);
        vm.expectRevert(_refused(address(seeder)));
        seeder.initialize(key, sqrtPriceX96);
    }

    /// @dev Naming the owner as `sender` takes the PoolManager.
    function testFuzz_onlyThePoolManagerSaysWhoIsAsking(address caller) public {
        vm.assume(caller != address(pm));
        vm.prank(caller);
        vm.expectRevert(Seiz3HookRemote.NotPoolManager.selector);
        hook.beforeInitialize(owner, key, 0);
    }

    function test_rightToCreateThePoolMovesWithTheHook() public {
        address successor = makeAddr("successor");
        vm.prank(owner);
        hook.transferOwnership(successor);

        uint160 sqrtPriceX96 = UnwindLib.sqrtPriceAt(oraclePx, nvdax0);
        vm.prank(owner);
        vm.expectRevert(_refused(owner));
        pm.initialize(key, sqrtPriceX96);

        vm.prank(successor);
        pm.initialize(key, sqrtPriceX96);
        assertEq(_sqrtPrice(key), sqrtPriceX96);
    }

    /// @dev What the hook refused before, it refuses the owner too: a pool that isn't the vault's, and any pool while
    ///      there is no vault.
    function test_ownerCreatesOnlyTheVaultsPool() public {
        uint160 sqrtPriceX96 = UnwindLib.sqrtPriceAt(oraclePx, nvdax0);
        PoolKey memory other = key;
        other.tickSpacing = key.tickSpacing + 1;
        vm.prank(owner);
        vm.expectRevert(_hookReverted(abi.encodeWithSelector(Seiz3HookRemote.WrongPool.selector)));
        pm.initialize(other, sqrtPriceX96);

        pm = _poolManager();
        hook = _deployHook(pm, owner); // no vault yet
        key.hooks = hook;
        vm.prank(owner);
        vm.expectRevert(_hookReverted(abi.encodeWithSelector(Seiz3HookRemote.VaultNotSet.selector)));
        pm.initialize(key, sqrtPriceX96);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Any price a pool can be created at.
    function _anyPrice(uint160 sqrtPriceX96) internal pure returns (uint160) {
        return uint160(bound(sqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
    }

    /// @dev What the PoolManager reverts with when the hook turns `who` away.
    function _refused(address who) internal view returns (bytes memory) {
        return _hookReverted(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who));
    }

    function _hookReverted(bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.beforeInitialize.selector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    /// @dev 0 while the pool isn't created.
    function _sqrtPrice(PoolKey memory pool) internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = pm.getSlot0(pool.toId());
    }

    /// @dev What `scripts/base-stack.sh` does with SeedPool.s.sol, at HyperCore's price.
    function _runSeedPool(PoolKey memory pool, uint256 seedUsdc, bool thin) internal {
        usdc.mint(owner, seedUsdc);
        script.seed(
            SeedPool.Config(
                seeder, pool, address(usdc), address(nvdax), nvdax0, thin, oraclePx, seedUsdc, thin ? 300 : 1000
            )
        );
    }

    /// @dev The attacker trades the vault's pool to `price` through the public router. Returns what they gained, with
    ///      NVDAx counted at HyperCore's price.
    function _tradeTo(uint256 price) internal returns (int256) {
        uint160 target = UnwindLib.sqrtPriceAt(price, nvdax0);
        uint256 funds = 2 * _wealth(address(pm)); // enough to buy everything in the pool, either way
        usdc.mint(attacker, funds);
        _mintNvdax(attacker, funds * 1e18 / oraclePx);
        uint256 held = _wealth(attacker);
        vm.startPrank(attacker);
        usdc.approve(address(swapRouter), type(uint256).max);
        nvdax.approve(address(swapRouter), type(uint256).max);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: target < _sqrtPrice(key), amountSpecified: -1e30, sqrtPriceLimitX96: target
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
        return int256(_wealth(attacker)) - int256(held);
    }

    /// @dev What `who` holds, with NVDAx counted at HyperCore's price.
    function _wealth(address who) internal view returns (uint256) {
        return usdc.balanceOf(who) + Units.value(nvdax.balanceOf(who), oraclePx);
    }
}

contract PoolCreationNvdaxFirstTest is PoolCreationBase {
    function _nvdaxFirst() internal pure override returns (bool) {
        return true;
    }
}

contract PoolCreationUsdcFirstTest is PoolCreationBase {
    function _nvdaxFirst() internal pure override returns (bool) {
        return false;
    }
}
