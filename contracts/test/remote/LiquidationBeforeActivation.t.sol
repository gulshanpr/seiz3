// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PrecompileLib} from "@hyper-evm-lib/src/PrecompileLib.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {Seiz3HookRemote} from "../../src/remote/Seiz3HookRemote.sol";
import {DeployHelpers} from "../../script/DeployHelpers.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @dev A second gateway, hook, pool and vault next to RemoteBase's, on the same Morpho market and hedge account, wired
///      as the deploy scripts leave them: `activateCore` is all that is missing, and the relayer hasn't posted yet.
abstract contract UnactivatedVault is RemoteBase {
    function setUp() public virtual override {
        super.setUp();
        address at = address(uint160(address(hook)) ^ (1 << 159)); // the same flags: those are the lowest bits
        deployCodeTo("Seiz3HookRemote.sol:Seiz3HookRemote", abi.encode(pm, owner), at);
        hook = Seiz3HookRemote(at);
        gateway = new HyperCoreGateway(owner, creForwarder, relayer, PERP_INDEX, DEX);
        key = DeployHelpers.poolKey(address(usdc), address(nvdax), at);
        vault = _newVault();

        vm.startPrank(owner);
        gateway.setAccount(address(vault));
        gateway.setHedgeAccount(hedge);
        hook.setVault(vault);
        vault.setMarketAllowed(market, true);
        vm.stopPrank();
        _seedPool();
    }

    /// @dev With all that the hedge account holds.
    function _activate() internal {
        uint256 margin = core.accountValue(hedge);
        vm.prank(owner);
        vault.activateCore(margin);
    }

    /// @dev On HyperCore's price grid, and low enough that RemoteBase's borrower, at 76% on START_PX, can be liquidated.
    function _boundPx(uint256 px) internal pure returns (uint256) {
        uint256 grid = 10 ** SZ_DEC;
        return bound(px, CRASH_PX * 85 / 100 / grid, START_PX * 0.76 ether / LLTV / grid - 1) * grid;
    }
}

/// @notice Audit finding 20 (.solidity-auditor/runs/20261223-030250/full-report.md): anyone could liquidate before
///         `activateCore`. Until then the share price doesn't look at HyperCore, so it counted the stock without the
///         short, and an LP who left early took a price move the vault was hedged against from the LPs who stayed.
///         Finding 4's fix closed it: `liquidate` waits for `activateCore`. The first test here takes that check away to
///         show what it is for; the others show that it is all that stands in the way, and that it is enough.
contract LiquidationBeforeActivationTest is UnactivatedVault {
    using stdStorage for StdStorage;

    address internal early = makeAddr("early"); // leaves right after the price move
    address internal late = makeAddr("late");

    function setUp() public override {
        super.setUp();
        _post(0); // the relayer runs, and the gateway shows the hedge account with its margin
        _deposit(early, LP_DEPOSIT);
        _deposit(late, LP_DEPOSIT);
    }

    // ─── the issue ────────────────────────────────────────────────────────

    /// With the check, this can't happen any more. Without it, the share price has neither the stock nor its short before
    /// activation, and only the stock's price move after: `activateCore` books what the short earned or lost as the
    /// operator's.
    function testFuzz_withoutTheCheck_theSharePriceMissesTheShort(uint256 px) public {
        _setPrice(CRASH_PX);
        _setCoreFunded(true);
        _liquidate(SEIZE);
        _setCoreFunded(false);
        _hedgeAndVest();
        assertEq(vault.totalAssets(), usdc.balanceOf(address(vault)), "the share price shows neither");
        int256 assets = int256(vault.totalAssets() + Units.value(SEIZE, CRASH_PX));
        int256 onCore = int256(core.accountValue(hedge));

        px = _boundPx(px);
        _setPrice(px);
        int256 move = int256(Units.value(SEIZE, px)) - int256(Units.value(SEIZE, CRASH_PX));
        assertEq(int256(core.accountValue(hedge)) - onCore, -move, "the vault is hedged");

        _activateOverTheShort();
        assertEq(int256(vault.totalAssets()) - assets, move, "but the LPs get only the stock's move");
        assertEq(vault.coreMargin(), core.accountValue(hedge), "that went to the operator");
    }

    // ─── the check ────────────────────────────────────────────────────────

    /// Whoever calls it, at any size and price: refused before activation, taken right after it. Nothing else changes in
    /// between, so nothing else was in the way.
    function testFuzz_liquidate_waitsOnlyForActivation(address caller, uint256 units, uint256 px) public {
        vm.assume(caller != address(0));
        px = _boundPx(px);
        _setPrice(px);
        uint256 seized = bound(units, _minUnits(px), uint64(_coreUnits(SEIZE))) * 10 ** (18 - SZ_DEC);

        vm.prank(caller);
        vm.expectRevert(ISeiz3Vault.CoreAccountMissing.selector);
        vault.liquidate(market, borrower, seized);

        _activate();
        vm.prank(caller);
        vault.liquidate(market, borrower, seized);
        assertEq(vault.inventory(), seized);
        assertEq(gateway.actionCount(), 1, "with its short on the way");
    }

    /// The first liquidation of a vault, now: the LPs are hedged from the start, and it doesn't matter who leaves first.
    function testFuzz_firstLiquidation_leavesNoPriceMoveToTake(uint256 px) public {
        _activate();
        _setPrice(CRASH_PX);
        _liquidate(SEIZE);
        _hedgeAndVest();
        uint256 worth = _worth(early);

        _setPrice(_boundPx(px));
        assertApproxEqAbs(_exit(early, vault.balanceOf(early)), worth, 1, "the early LP takes nothing along");
        assertApproxEqAbs(_worth(late), worth, 1, "and leaves nothing behind");
    }

    // ─── a short from before this vault ───────────────────────────────────

    /// Every deploy uses the same hedge account, so an earlier vault may have left a short there. Activated with it, the
    /// LPs would carry what it earns or loses, so `base-stack.sh activate` refuses. This is the way out it names: anyone
    /// can close the short through the new vault, whose LPs don't pay for it as long as it isn't activated.
    function testFuzz_leftoverShort_canBeClosedBeforeActivation(address caller, uint256 units, uint256 px) public {
        vm.assume(caller != address(0));
        _setPrice(CRASH_PX);
        units = bound(units, _minUnits(CRASH_PX), uint64(_coreUnits(SEIZE)));
        uint256 value = Units.value(units * 10 ** (18 - SZ_DEC), CRASH_PX);
        core.forcePosition(hedge, -int64(uint64(units)), uint64(value));
        _post(0);
        uint256 worth = _worth(early);

        vm.prank(caller);
        vault.syncHedge();
        _relay();
        vm.prank(caller);
        vault.syncHedge();
        assertEq(core.szi(hedge), 0, "closed");
        (int64 pending,) = _pending();
        assertEq(pending, 0, "and confirmed");

        _activate();
        _setPrice(_boundPx(px));
        assertEq(_worth(early), worth, "no price moves the share price");
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The relayer places the short, it is confirmed, and the discount reaches the share price: from here on only
    ///      the stock's price can move that.
    function _hedgeAndVest() internal {
        _relay();
        _sync();
        assertEq(vault.confirmedShort(), -_coreUnits(vault.inventory()));
        _wait(vault.GAIN_VESTING());
    }

    /// @dev `activateCore` refuses while a short is open (test/remote/SmallLeads.t.sol), so it is shown none for the call.
    function _activateOverTheShort() internal {
        PrecompileLib.Position memory none;
        vm.mockCall(address(gateway), abi.encodeCall(gateway.position, (address(vault), PERP_INDEX)), abi.encode(none));
        _activate();
        vm.clearMockedCalls();
    }

    /// @dev What `activateCore` sets, on its own.
    function _setCoreFunded(bool funded) internal {
        stdstore.enable_packed_slots().target(address(vault)).sig("coreFunded()").checked_write(funded);
    }
}

/// @notice The same as a rule: whatever anyone does, and whatever the price does, a vault that isn't activated holds no
///         stock and has no short, so there is nothing the share price could miss.
/// @dev The test is its own handler: the fuzzer calls the `do…` functions. Runs start before the relayer's first snapshot.
contract BeforeActivationInvariantsTest is UnactivatedVault {
    address internal whale = makeAddr("whale"); // an LP who comes and goes
    address internal buyer = makeAddr("buyer");

    function setUp() public override {
        super.setUp();
        usdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        usdc.approve(address(swapRouter), type(uint256).max);

        bytes4[] memory actions = new bytes4[](10);
        actions[0] = this.doDeposit.selector;
        actions[1] = this.doRequestWithdraw.selector;
        actions[2] = this.doLiquidate.selector;
        actions[3] = this.doBuy.selector;
        actions[4] = this.doUnwind.selector;
        actions[5] = this.doSync.selector;
        actions[6] = this.doRelay.selector;
        actions[7] = this.doMovePrice.selector;
        actions[8] = this.doSendStock.selector;
        actions[9] = this.doOwnerCalls.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── what anyone can call ─────────────────────────────────────────────

    function doDeposit(uint256 assets) external {
        if (vault.maxDeposit(whale) == 0) return; // the owner paused it
        _deposit(whale, bound(assets, 1e6, LP_DEPOSIT));
    }

    function doRequestWithdraw(uint256 shares) external {
        uint256 held = vault.balanceOf(whale);
        if (held == 0) return;
        shares = bound(shares, 1, held);
        vm.prank(whale);
        vault.requestWithdraw(shares);
    }

    function doLiquidate(address caller, uint256 seized) external {
        vm.prank(caller);
        vault.liquidate(market, borrower, bound(seized, 0, COLLATERAL));
    }

    /// @dev Through the hook, with the pool over its ask: a vault with stock would sell some.
    function doBuy(uint256 amount) external {
        (, uint256 ask,,) = hook.quote();
        _alignPool(ask * 10_005 / 10_000);
        bool zeroForOne = !nvdax0;
        vm.prank(buyer);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: int256(bound(amount, 1, SEIZE)),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function doUnwind() external {
        vault.unwindStep();
    }

    function doSync() external {
        vault.syncHedge();
    }

    // ─── what the relayer, the price and the owner do ─────────────────────

    function doRelay(uint256 secs) external {
        _nextBlock(bound(secs, 1, 1 hours));
        _relay();
    }

    function doMovePrice(uint256 px) external {
        _setPrice(_boundPx(px));
    }

    /// @dev Stock sent to the vault isn't bought: nobody hedges it, and the share price leaves it out.
    function doSendStock(uint256 amount) external {
        _mintNvdax(address(vault), bound(amount, 1, SEIZE));
    }

    /// @dev All the owner can do to the hedge account and the pause, except activate.
    function doOwnerCalls(uint256 which) external {
        which = bound(which, 0, 3);
        vm.prank(owner);
        if (which == 0) vault.pause();
        else if (which == 1) vault.unpause();
        else if (which == 2) vault.startMarginMove(CORE_MARGIN, true);
        else vault.payHedgeGain(type(uint256).max);
    }

    // ─── what always holds ────────────────────────────────────────────────

    function invariant_nothingToHedgeBeforeActivation() public view {
        assertFalse(vault.coreFunded());
        assertEq(vault.inventory(), 0, "no stock");
        assertEq(gateway.actionCount(), 0, "no order");
        assertEq(core.szi(hedge), 0, "no short");
    }

    /// @dev So no price can move it either.
    function invariant_theSharePriceIsTheUsdcHere() public view {
        assertEq(vault.totalAssets(), usdc.balanceOf(address(vault)));
    }

    /// @dev However a run ends, the vault can start: activation leaves the share price alone, and the next liquidation is
    ///      taken with its short.
    function afterInvariant() public {
        vm.prank(owner);
        vault.unpause();
        _deposit(lp, LP_DEPOSIT);
        _setPrice(CRASH_PX);
        uint256 assets = vault.totalAssets();
        _activate();
        assertEq(vault.totalAssets(), assets);

        _liquidate(SEIZE);
        _relay();
        _sync();
        assertEq(core.szi(hedge), -_coreUnits(SEIZE));
        assertEq(vault.confirmedShort(), core.szi(hedge));
    }
}
