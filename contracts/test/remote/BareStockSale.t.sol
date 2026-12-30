// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 28: before a sale the vault and its hook check that the short is within `maxUnhedged` of the
///         stock, in both directions. When HyperCore closes the short for lack of margin, the stock is left without one,
///         and the check then refuses every sale. With no margin for a new short either, the stock has no exit.
contract BareStockSaleTest is RemoteBase {
    uint256 internal constant BPS = 10_000;
    /// @dev HyperCore closes a position when the account is under half the initial margin at the asset's highest
    ///      leverage: 2.5% at 20x.
    uint256 internal constant MAINTENANCE_BPS = 250;

    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        _takeAndHedge();
    }

    // ─── proof of concept: these pass on the vulnerable contract ──────────

    /// @dev Neither way out works, however long anyone tries: no short for the stock, and no sale without a short.
    function test_poc_stockWithoutAShortHasNoExit() public {
        _priceRisesUntilCoreClosesTheShort();
        uint256 stock = vault.inventory();
        uint64 orders = gateway.actionCount();

        for (uint256 i; i < 10; ++i) {
            _syncAs(stranger);
            assertEq(gateway.actionCount(), orders, "no margin for a new short");
            assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN() | vault.PAUSE_HEDGE());

            _wait(risk.cooldown());
            vm.expectRevert(ISeiz3Vault.HedgeDrift.selector);
            vault.unwindStep();
            assertEq(_capacity(), 0, "the hook offers nothing");
        }
        assertEq(vault.inventory(), stock, "not a share of it sold");

        // nothing else is in the way: with the short back, both sell at this very price
        _coreIsShort(_abs(_coreUnits(stock)));
        assertGt(_capacity(), 0);
        vault.unwindStep();
        assertLt(vault.inventory(), stock);
    }

    /// @dev The LPs are long all of the stock meanwhile: a fall in its price is theirs in full.
    function test_poc_theLpsCarryThePriceOfStockTheyCannotSell() public {
        _priceRisesUntilCoreClosesTheShort();
        _syncAs(stranger);
        uint256 stock = vault.inventory();
        uint256 highest = _corePx();
        uint256 before = vault.totalAssets() + vault.lockedGain();

        _setPrice(CRASH_PX);
        uint256 lost = before - vault.totalAssets() - vault.lockedGain();
        assertApproxEqAbs(lost, Units.value(stock, highest) - Units.value(stock, CRASH_PX), 1);
    }

    /// @dev HyperCore may also close a part of the short. One Core size unit over the limit stops every sale.
    function test_poc_oneMissingUnitOverTheLimitStopsEverySale() public {
        uint64 stock = _abs(_coreUnits(vault.inventory()));
        _coreIsShort(stock - risk.get().maxUnhedged);
        assertGt(_capacity(), 0, "at the limit the hook sells");

        _coreIsShort(stock - risk.get().maxUnhedged - 1);
        assertEq(_capacity(), 0);
        _wait(risk.cooldown());
        vm.expectRevert(ISeiz3Vault.HedgeDrift.selector);
        vault.unwindStep();
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The account has no more margin than a liquidation needs, and the short loses until HyperCore closes it. A sync
    ///      on the way pauses the vault. The pool follows the price.
    function _priceRisesUntilCoreClosesTheShort() internal {
        uint256 units = _abs(core.szi(hedge));
        uint256 margin = Units.value(vault.inventory(), CRASH_PX) / risk.get().leverage;
        core.forceDexBalance(hedge, uint64(margin));
        uint256 px = (margin + core.entryNtl(hedge)) * BPS / (units * (BPS + MAINTENANCE_BPS)) + 1;
        _setPrice(px * 10 ** SZ_DEC);
        _sync();
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN(), "paused while the short is still there");

        uint64 left = uint64(core.accountValue(hedge));
        assertLt(left, units * px * MAINTENANCE_BPS / BPS, "HyperCore closes it here");
        core.forceDexBalance(hedge, left);
        _coreIsShort(0);
        _poolFollows();
    }

    /// @dev HyperCore's position, opened at the current price, and a snapshot that shows it.
    function _coreIsShort(uint64 units) internal {
        core.forcePosition(hedge, -int64(units), units * core.markPx());
        _post(gateway.executedNonce());
    }

    /// @dev The pool at the hook's ask, with liquidity to sell into: over the oracle price, and within the vault's band.
    function _poolFollows() internal {
        (, uint256 ask,,) = hook.quote();
        _alignPool(ask + 1e4);
        _addLiquidity(_poolDepth(), 1000, "followed");
    }

    function _syncAs(address who) internal {
        vm.prank(who);
        vault.syncHedge();
    }

    /// @dev What the hook offers a buyer right now.
    function _capacity() internal view returns (uint256 capacity) {
        (capacity,,,) = hook.quote();
    }

    /// @dev HyperCore's oracle price, USDC (6 dec) per NVDA.
    function _corePx() internal view returns (uint256) {
        return uint256(core.oraclePx()) * 10 ** SZ_DEC;
    }
}
