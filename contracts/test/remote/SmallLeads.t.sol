// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {UnwindLib} from "../../src/libs/UnwindLib.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The audit's small leads, one test each; every one fails before its fix. The fifth, a short HyperCore closed
///         that nobody notices, is the keeper's: packages/keeper/test/unit/bareStock.test.ts.
contract SmallLeadsTest is RemoteBase {
    uint256 internal constant BPS = 10_000;

    address internal eve = makeAddr("eve");

    /// @dev Lead "the hook fill skips the swap's price limit": whoever names a highest price pays no more than that.
    function test_lead_theHookKeepsToTheBuyersPriceLimit() public {
        _takeAndHedge();
        (, uint256 ask,,) = hook.quote();
        uint256 limit = ask * 97 / 100;

        (uint256 bought, uint256 paid) = _buy(1e18, limit);
        assertLe(paid, Units.value(bought, limit), "paid over the limit");
    }

    /// @dev Lead "a liquidation uses a HyperCore price up to two minutes old": in a crash of `START_PX` to `CRASH_PX` in
    ///      two minutes, the stock must be worth what the vault pays for it, at the oldest price the vault goes by.
    function test_lead_aLiquidationAtTheOldestPriceIsWorthWhatItCosts() public {
        _setPrice(CRASH_PX);
        uint256 age = gateway.maxStateAge();
        uint256 nowPx = CRASH_PX - CRASH_PX * (START_PX - CRASH_PX) / START_PX * age / 2 minutes;
        core.setPx(_raw(nowPx)); // and the relayer is silent
        _nextBlock(age);

        uint256 idle = usdc.balanceOf(address(vault));
        _liquidate(SEIZE);
        assertLe(idle - usdc.balanceOf(address(vault)), Units.value(SEIZE, nowPx), "paid more than it is worth");
    }

    /// @dev Lead "two vaults can share one hedge account": a new vault's LPs hold no stock against an old vault's short, so
    ///      its result mustn't reach them.
    function test_lead_anOldVaultsShortIsNotTheNewLpsToCarry() public {
        gateway = new HyperCoreGateway(owner, creForwarder, relayer, PERP_INDEX, DEX);
        vault = _newVault();
        vm.prank(owner);
        gateway.setAccount(address(vault));
        _deposit(lp, LP_DEPOSIT);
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

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev `eve` asks for `amount` NVDAx and names a highest price. Nothing is bought if the swap reverts.
    function _buy(uint256 amount, uint256 highest) internal returns (uint256 bought, uint256 paid) {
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
                amountSpecified: int256(amount),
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
