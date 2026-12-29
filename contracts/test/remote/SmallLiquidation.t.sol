// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MarketParams} from "@morpho-blue/interfaces/IMorpho.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {Seiz3VaultRemote} from "../../src/remote/Seiz3VaultRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice The attacker: a liquidator who wants a short in flight whenever the vault might liquidate.
contract RivalLiquidator {
    Seiz3VaultRemote internal immutable vault;

    constructor(Seiz3VaultRemote vault_) {
        vault = vault_;
    }

    /// @notice Confirm the last short and have the vault start the next one, so no block shows the vault Idle.
    function syncAndLiquidate(MarketParams calldata market, address borrower, uint256 seized) external {
        vault.syncHedge();
        vault.liquidate(market, borrower, seized);
    }
}

/// @notice Audit finding 05 (.solidity-auditor/runs/20261223-030250/full-report.md): anyone could make the vault take a
///         tiny liquidation. Its short filled the one hedge slot, the vault refused every other liquidation until that
///         was confirmed, and the caller took the position and its bonus on Morpho.
///         A liquidation now waits only for shorts bigger than its own, and one that HyperCore would not hedge is
///         refused. A minimum size alone is not enough: the vault pays for the stock, so any size is free to the caller.
contract SmallLiquidationTest is RemoteBase {
    uint256 internal constant DUST = 1e15; // one Core size unit: 0.001 NVDA, about $0.20

    uint256 internal smallest; // the smallest liquidation the vault takes at CRASH_PX
    address internal borrower2 = makeAddr("borrower2");
    RivalLiquidator internal rival;

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        rival = new RivalLiquidator(vault);
        _setPrice(CRASH_PX); // both borrowers can be liquidated
        smallest = _smallest(CRASH_PX);
    }

    // ─── the attack no longer keeps the vault out ─────────────────────────

    function test_liquidate_refusesDust() public {
        vm.expectRevert(ISeiz3Vault.TooSmall.selector);
        rival.syncAndLiquidate(market, borrower, DUST);
        vm.expectRevert(ISeiz3Vault.TooSmall.selector);
        rival.syncAndLiquidate(market, borrower, smallest - DUST);
        assertEq(_pendingDelta(), 0, "the hedge slot is still free");
    }

    function test_liquidate_rightAfterTheSmallestLiquidation() public {
        rival.syncAndLiquidate(market, borrower, smallest);
        assertEq(_pendingDelta(), -_coreUnits(smallest), "a short is in flight");

        uint256 idle = usdc.balanceOf(address(vault));
        _liquidate(SEIZE);
        uint256 repaid = idle - usdc.balanceOf(address(vault));

        uint256 earned = Units.value(SEIZE, CRASH_PX) - repaid;
        assertApproxEqAbs(earned, _bonus(SEIZE, CRASH_PX), 2, "the vault earns the whole bonus, not the caller");
        assertEq(vault.inventory(), smallest + SEIZE);
        assertEq(_pendingDelta(), -_coreUnits(smallest + SEIZE), "both shorts are in flight");
    }

    /// @dev `syncHedge` is open to anyone, so the rival can keep the vault from ever being Idle. It liquidates anyway.
    function test_liquidate_whileARivalAlwaysKeepsAShortInFlight() public {
        rival.syncAndLiquidate(market, borrower, smallest);
        for (uint256 i; i < 10; ++i) {
            assertLt(_pendingDelta(), 0, "a short is in flight");
            if (i % 2 == 1) _relay(); // every other round it is filled already, and only the sync is missing
            _liquidateSecond(1e18);
            _relay();
            rival.syncAndLiquidate(market, borrower, smallest);
        }
        assertEq(vault.inventory(), 10e18 + 11 * smallest);
    }

    /// @dev Whatever a rival puts in flight, the vault takes the next position unless that is smaller, or the two go over
    ///      the cap: holding it back takes handing it a bigger one, or half the cap.
    function testFuzz_liquidate_waitsOnlyForABiggerOneOrTheCap(uint256 first, uint256 second, uint256 cap) public {
        first = bound(first, _minUnits(CRASH_PX), 80_000);
        second = bound(second, _minUnits(CRASH_PX), 80_000);
        cap = bound(cap, 80_000, 160_000);
        _setCap(Units.value(cap * DUST, CRASH_PX));
        rival.syncAndLiquidate(market, borrower, first * DUST);

        if (second < first) vm.expectRevert(ISeiz3Vault.HedgePending.selector);
        else if (first + second > cap) vm.expectRevert(ISeiz3Vault.OverCap.selector);
        _liquidateSecond(second * DUST);
    }

    // ─── a run of liquidations is as safe as one ──────────────────────────

    function test_liquidate_aRunSharesOneCap() public {
        _setCap(Units.value(60e18, CRASH_PX));
        _liquidate(20e18);
        _liquidateSecond(20e18);

        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.OverCap.selector);
        vault.liquidate(market, borrower2, 40e18);

        _relay();
        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.OverCap.selector);
        vault.liquidate(market, borrower2, 40e18); // the shorts filled, but only a sync tells the vault

        _sync();
        _liquidateSecond(40e18);
    }

    /// @dev HyperCore may still show no short at all, so the ones on their way need margin next to the new one.
    function test_liquidate_needsMarginForTheShortsInFlight() public {
        _setCap(Units.value(60e18, CRASH_PX));
        core.forceDexBalance(hedge, uint64(vault.marginTarget()));
        _setCap(Units.value(80e18, CRASH_PX)); // only the margin is in the way
        _post(gateway.executedNonce());
        _liquidate(20e18);

        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.LowMargin.selector);
        vault.liquidate(market, borrower2, 40e18 + DUST);

        _liquidateSecond(40e18);
        _relay();
        _sync();
        assertEq(vault.confirmedShort(), -60_000);
        assertEq(vault.pauseFlags(), 0, "the account carries both");
    }

    /// @dev The relayer places orders one by one and the sync waits for all of them, so a rival must not be able to queue
    ///      many. Every one that joins at least doubles what is in flight, so a run is as long as the number of doublings
    ///      from the smallest liquidation to the cap: 12, for 12 and 50,000 USDC.
    function test_liquidate_aRunIsShort() public {
        address whale = makeAddr("whale");
        _setPrice(START_PX); // healthy while it borrows
        _openBorrower(whale, 1000e18, 7600);
        core.forceDexBalance(hedge, uint64(vault.marginTarget())); // enough for the whole cap
        _setPrice(CRASH_PX);
        usdc.mint(address(vault), 100_000e6);

        uint64 before = gateway.actionCount();
        uint256 first = _minUnits(CRASH_PX);
        uint256 units = first;
        while (true) {
            try vault.liquidate(market, whale, units * DUST) {
                units = _abs(_pendingDelta()); // the least that may still join
            } catch (bytes memory err) {
                assertEq(bytes4(err), ISeiz3Vault.OverCap.selector);
                break;
            }
        }
        uint256 cap = risk.get().maxLiquidation;
        uint256 capUnits = cap * 10 ** SZ_DEC / CRASH_PX;
        assertEq(gateway.actionCount() - before, 1 + Math.log2(capUnits / first));
        assertGt(Units.value(vault.inventory(), CRASH_PX), cap / 2, "all of it bought at a bonus");

        _relay();
        _sync();
        assertEq(_pendingDelta(), 0, "one sync settles the run");
    }

    /// @dev HyperCore didn't fill the last short. Buying more would also restart the count of `tries` that pauses the vault.
    function test_liquidate_waitsForAShortBeingRetried() public {
        _liquidate(20e18);
        core.setDropNext(1);
        _relay();
        _sync();
        (int64 delta, uint8 tries) = _pending();
        assertEq(delta, -20_000);
        assertEq(tries, 2);

        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.HedgePending.selector);
        vault.liquidate(market, borrower2, SEIZE);

        _relay();
        _sync();
        _liquidateSecond(SEIZE);
    }

    /// @dev HyperCore may fill, part-fill or reject each order on its own. The sync aims at the stock, and one more order
    ///      gets there.
    function testFuzz_syncHedge_healsWhateverARunFilled(
        uint256 first,
        uint256 second,
        uint256 firstFillBps,
        uint256 secondFillBps
    ) public {
        first = bound(first, _minUnits(CRASH_PX), 40_000);
        second = bound(second, first, 80_000);
        rival.syncAndLiquidate(market, borrower, first * DUST);
        _liquidateSecond(second * DUST);
        int64 target = -int64(uint64(first + second));
        assertEq(_pendingDelta(), target, "everything in flight");

        uint64 n = gateway.actionCount();
        _placeAndFill(n - 1, bound(firstFillBps, 0, 10_000));
        _placeAndFill(n, bound(secondFillBps, 0, 10_000));
        core.setFillBps(10_000);
        _nextBlock(5);
        _post(n);

        int64 gap = target - core.szi(hedge);
        _sync();
        if (_pendingDelta() != 0) {
            assertEq(_pendingDelta(), gap, "asks for exactly what is missing");
            _relay();
            _sync();
        }
        assertEq(_pendingDelta(), 0, "settled");
        assertEq(vault.confirmedShort(), core.szi(hedge));
        assertLe(_abs(target - core.szi(hedge)), risk.get().maxUnhedged);
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── the minimum ──────────────────────────────────────────────────────

    /// @dev At any price: refused under the minimum, and over it the short clears HyperCore's $10 even at its limit price,
    ///      1% under the oracle and less a size unit.
    function testFuzz_liquidate_everyShortClearsHyperCoresMinimum(uint256 px, uint256 units) public {
        uint256 highest = START_PX * 76 / 77; // borrowed at 76% LTV, liquidatable over 77%
        px = bound(px, highest / 2e3, highest / 1e3 - 1) * 1e3; // on HyperCore's price grid
        units = bound(units, 1, 2 * _minUnits(px));
        _setPrice(px);
        if (Units.value(units * DUST, px) < vault.MIN_LIQUIDATION()) {
            vm.expectRevert(ISeiz3Vault.TooSmall.selector);
            vault.liquidate(market, borrower, units * DUST);
            return;
        }
        vault.liquidate(market, borrower, units * DUST);
        HyperCoreGateway.Order memory o = gateway.orders(gateway.actionCount());
        assertGe(uint256(o.sz) * o.limitPx, 10e16, "size x price, each with 8 decimals");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _setCap(uint256 usdc6) internal {
        RiskParams.Params memory r = risk.params();
        r.maxLiquidation = usdc6;
        _setRisk(r);
    }

    function _placeAndFill(uint64 nonce, uint256 fillBps) internal {
        core.setFillBps(uint16(fillBps));
        _place(nonce);
        core.processBlock();
    }

    function _liquidateSecond(uint256 seized) internal {
        vm.prank(keeper);
        vault.liquidate(market, borrower2, seized);
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }
}
