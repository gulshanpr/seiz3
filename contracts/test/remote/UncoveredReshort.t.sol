// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 17: `syncHedge` measured the margin against the short HyperCore still had. Once HyperCore had
///         closed it for lack of margin that was no short at all, which needs none. So any caller cleared the margin pause
///         and had the vault send the whole short again, to an account that couldn't carry it. Now the margin has to cover
///         the short a sync asks for, and one the account can't open isn't sent.
/// @dev No test knows the numbers of one setup: the risk rules, the dust in the stock and what HyperCore closes are
///      fuzzed, and what to expect is worked out from them. The two tests at the top failed before the fix.
contract UncoveredReshortTest is RemoteBase {
    using stdStorage for StdStorage;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant UNIT = 10 ** (18 - SZ_DEC); // one Core size unit in NVDAx
    /// @dev HyperCore closes a position when the account is under half the initial margin at the asset's highest
    ///      leverage: 2.5% at 20x.
    uint256 internal constant MAINTENANCE_BPS = 250;

    /// @dev The risk parameters that decide whether a sync sends a short.
    struct Rules {
        uint16 leverage;
        uint16 marginBufferBps;
        uint64 maxUnhedged;
    }

    address internal stranger = makeAddr("stranger");
    address internal borrower2 = makeAddr("borrower2");

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
    }

    // ─── the reported attack ──────────────────────────────────────────────

    function testFuzz_syncHedge_keepsThePauseOnceTheShortIsGone(uint256 dust) public {
        _start(dust);
        _priceRisesUntilCoreClosesTheShort();
        uint64 orders = gateway.actionCount();
        for (uint256 i; i < 2; ++i) {
            _syncAs(stranger);
            assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN() | vault.PAUSE_HEDGE());
            assertEq(vault.maxDeposit(stranger), 0, "deposits stay closed");
            assertEq(gateway.actionCount(), orders, "nothing sent to an account that can't carry it");
        }
    }

    /// @dev HyperCore would reject the short every time, and a sale waits for whatever is in flight. (Selling stock that
    ///      has no short is audit finding 28.)
    function testFuzz_syncHedge_leavesNoOrderInTheWayOfASale(uint256 dust) public {
        _start(dust);
        _priceRisesUntilCoreClosesTheShort();
        _syncAs(stranger);
        (int64 delta, uint8 tries) = _pending();
        assertEq(delta, 0);
        assertEq(tries, 0);
        try vault.unwindStep() {}
        catch (bytes memory err) {
            assertNotEq(bytes4(err), ISeiz3Vault.HedgePending.selector);
        }
    }

    // ─── which shorts are sent ────────────────────────────────────────────

    /// @dev One unit of USDC decides, whatever part of the short HyperCore closed.
    function testFuzz_syncHedge_sendsExactlyTheShortsTheAccountCanOpen(Rules memory rules, uint256 closed, uint256 dust)
        public
    {
        _start(dust);
        _setRules(rules);
        closed = bound(closed, risk.get().maxUnhedged + 1, _stockUnits());
        uint256 least = _notional(_stockUnits()) / risk.get().leverage;
        uint64 orders = gateway.actionCount();
        uint256 clean = vm.snapshotState();

        _coreCloses(closed, least - 1);
        _syncAs(stranger);
        assertEq(gateway.actionCount(), orders, "one unit short of it: not sent");
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN() | vault.PAUSE_HEDGE());
        assertGt(vault.marginShortfall(), 0, "and the keeper can see why");
        vm.revertToState(clean);

        _coreCloses(closed, least);
        _syncAs(stranger);
        assertEq(gateway.actionCount(), orders + 1);
        assertEq(_asked(), -int64(uint64(closed)), "all of what is missing");
        _relay();
        _syncAs(stranger);
        assertEq(core.szi(hedge), -int64(uint64(_stockUnits())), "HyperCore took it");
    }

    /// @dev The pause goes by the short that is asked for too, with the buffer on top.
    function testFuzz_syncHedge_pausesByTheShortItAsksFor(
        Rules memory rules,
        uint256 closed,
        uint256 value,
        uint256 dust
    ) public {
        _start(dust);
        _setRules(rules);
        uint256 required = _required(_stockUnits());
        value = bound(value, 0, 2 * required);

        _coreCloses(bound(closed, risk.get().maxUnhedged + 1, _stockUnits()), value);
        _syncAs(stranger);
        assertEq(vault.pauseFlags() & vault.PAUSE_MARGIN() != 0, value < required);
        assertEq(vault.maxDeposit(stranger) == 0, value < required);
    }

    /// @dev HyperCore rejects a new short, and the price ticks up before the retry. The account is under the pause limit
    ///      by that tick, but it can carry the short: leaving all of the stock without one would be far worse.
    function testFuzz_syncHedge_stillSendsAShortWhenOnlyTheBufferIsThin(Rules memory rules, uint256 dust) public {
        rules.marginBufferBps = uint16(bound(rules.marginBufferBps, 100, BPS));
        _crash(dust);
        _setRules(rules);
        core.setDropNext(1);
        _relay();
        core.forceDexBalance(hedge, uint64(_required(_stockUnits())));
        _setPrice(CRASH_PX + 10 ** SZ_DEC);

        _syncAs(stranger);
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN(), "paused by the tick");
        _relay();
        _syncAs(stranger);
        assertEq(_pendingDelta(), 0);
        assertEq(vault.confirmedShort(), -int64(uint64(_stockUnits())), "and hedged");
    }

    /// @dev HyperCore rejects a new short, and the account loses its margin before the retry. The vault stops retrying, so
    ///      no sale waits for that order, and starts over once the margin is back.
    function testFuzz_syncHedge_givesUpAShortInFlightItCanNoLongerCarry(Rules memory rules, uint256 value, uint256 dust)
        public
    {
        _crash(dust);
        _setRules(rules);
        core.setDropNext(1);
        _relay();
        assertEq(_pendingDelta(), -int64(uint64(_stockUnits())));
        _coreHolds(0, bound(value, 0, _notional(_stockUnits()) / risk.get().leverage - 1));

        uint64 orders = gateway.actionCount();
        _syncAs(stranger);
        assertEq(gateway.actionCount(), orders);
        assertEq(_pendingDelta(), 0, "nothing in flight");

        _topUp(_required(_stockUnits()));
        _syncAs(stranger);
        (int64 delta, uint8 tries) = _pending();
        assertEq(delta, -int64(uint64(_stockUnits())));
        assertEq(tries, 1, "a new hedge cycle");
        _relay();
        _syncAs(stranger);
        assertEq(vault.confirmedShort(), delta);
        assertEq(vault.pauseFlags(), 0);
    }

    // ─── what stays as it was ─────────────────────────────────────────────

    /// @dev Within `maxUnhedged` a sync sends nothing, so it asks for no more margin than the short on HyperCore needs.
    function testFuzz_syncHedge_asksNoMarginForAGapItTolerates(Rules memory rules, uint256 closed, uint256 dust)
        public
    {
        _start(dust);
        _setRules(rules);
        closed = bound(closed, 1, risk.get().maxUnhedged);
        _coreCloses(closed, _required(_stockUnits() - closed));
        uint64 orders = gateway.actionCount();
        _syncAs(stranger);
        assertEq(vault.pauseFlags(), 0);
        assertEq(gateway.actionCount(), orders);
    }

    /// @dev Buying a short back frees margin, so a lack of it never stops that.
    function testFuzz_syncHedge_buysAnOverShortBackWithoutMargin(Rules memory rules, uint256 over, uint256 dust)
        public
    {
        _start(dust);
        _setRules(rules);
        over = bound(over, risk.get().maxUnhedged + 1, 2 * SEIZE / UNIT);
        _coreHolds(_stockUnits() + over, 0);
        _syncAs(stranger);
        assertEq(_asked(), int64(uint64(over)));
        assertTrue(gateway.orders(gateway.actionCount()).reduceOnly);
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN());
    }

    // ─── the way back ─────────────────────────────────────────────────────

    /// @dev Topped up without `startMarginMove`: the sync that finds the margin sends the short, the next one opens the
    ///      vault.
    function testFuzz_recovery_oneSyncAfterTheMarginIsBack(Rules memory rules, uint256 closed, uint256 dust) public {
        _start(dust);
        _setRules(rules);
        _coreCloses(bound(closed, risk.get().maxUnhedged + 1, _stockUnits()), 0);
        _syncAs(stranger);

        core.forceDexBalance(hedge, uint64(_required(_stockUnits())));
        _post(gateway.executedNonce());
        _syncAs(stranger);
        assertEq(vault.pauseFlags(), vault.PAUSE_HEDGE(), "until HyperCore has filled it");
        _relay();
        _syncAs(stranger);
        assertEq(vault.pauseFlags(), 0);
        assertEq(vault.confirmedShort(), -int64(uint64(_stockUnits())));
    }

    /// @dev The documented top-up ends with `unpause`, which clears every flag. The stock still has no short then, and the
    ///      margin check of a liquidation would count only its own.
    function testFuzz_recovery_noLiquidationBeforeTheStockHasItsShortBack(
        Rules memory rules,
        uint256 closed,
        uint256 dust
    ) public {
        _start(dust);
        _setRules(rules);
        _coreCloses(bound(closed, risk.get().maxUnhedged + 1, _stockUnits()), 0);
        _syncAs(stranger);
        _topUp(4 * uint256(CORE_MARGIN)); // plenty for both, at any of the rules
        assertEq(vault.pauseFlags(), 0);

        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.HedgeDrift.selector);
        vault.liquidate(market, borrower2, SEIZE);

        _syncAs(stranger);
        _relay();
        _syncAs(stranger);
        vm.prank(keeper);
        vault.liquidate(market, borrower2, SEIZE);
        _relay();
        _syncAs(stranger);
        assertEq(vault.confirmedShort(), -int64(uint64(_stockUnits())), "both have their short");
        assertEq(vault.pauseFlags(), 0);
    }

    /// @dev Only stock the vault knows to be bare counts: up to `maxUnhedged` it is hedged, as everywhere else.
    function testFuzz_liquidate_toleratesTheSameGapAsASync(Rules memory rules, uint256 closed, uint256 dust) public {
        _start(dust);
        _setRules(rules);
        _coreCloses(bound(closed, 1, risk.get().maxUnhedged), 4 * uint256(CORE_MARGIN));
        _syncAs(stranger);
        vm.prank(keeper);
        vault.liquidate(market, borrower2, SEIZE);
        assertEq(_pendingDelta(), -_coreUnits(SEIZE));
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The vault holds SEIZE less some dust under one size unit, with its short in place.
    function _start(uint256 dust) internal {
        _crash(dust);
        _relay();
        _sync();
        assertEq(vault.pauseFlags(), 0);
    }

    function _crash(uint256 dust) internal {
        _setPrice(CRASH_PX);
        _liquidate(SEIZE - bound(dust, 0, UNIT - 1));
    }

    function _setRules(Rules memory rules) internal {
        RiskParams.Params memory p = risk.get();
        p.leverage = uint16(bound(rules.leverage, 1, 20));
        p.marginBufferBps = uint16(bound(rules.marginBufferBps, 0, BPS));
        p.maxUnhedged = uint64(bound(rules.maxUnhedged, 1, SEIZE / UNIT / 2));
        _setRisk(p);
        // the account's own leverage on HyperCore, up to which it takes a short
        stdstore.enable_packed_slots().target(address(core)).sig("leverage()").checked_write(p.leverage);
    }

    /// @dev The short loses until the account is under the maintenance margin. A sync on the way pauses the vault, and
    ///      then HyperCore closes the short at that price.
    function _priceRisesUntilCoreClosesTheShort() internal {
        uint256 funds = uint256(core.dexBalance(hedge, DEX)) + core.entryNtl(hedge);
        uint256 px = funds * BPS / (_abs(core.szi(hedge)) * (BPS + MAINTENANCE_BPS)) + 1;
        _setPrice(px * 10 ** SZ_DEC);
        _sync();
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN(), "paused while the short is still there");
        _coreCloses(_stockUnits(), core.accountValue(hedge));
    }

    /// @dev HyperCore closes `units` of the short and leaves `value` in the account.
    function _coreCloses(uint256 units, uint256 value) internal {
        _coreHolds(_abs(core.szi(hedge)) - units, value);
    }

    /// @dev The account is short `units`, opened at the current price, and worth `value`.
    function _coreHolds(uint256 units, uint256 value) internal {
        core.forcePosition(hedge, -int64(uint64(units)), uint64(units * core.markPx()));
        core.forceDexBalance(hedge, uint64(value));
        assertEq(core.accountValue(hedge), value);
        _post(gateway.executedNonce());
    }

    /// @dev What `base-stack.sh margin` does.
    function _topUp(uint256 value) internal {
        vm.prank(owner);
        vault.startMarginMove();
        core.forceDexBalance(hedge, uint64(value));
        _post(gateway.executedNonce());
        vm.prank(owner);
        vault.unpause();
    }

    function _syncAs(address who) internal {
        vm.prank(who);
        vault.syncHedge();
    }

    function _stockUnits() internal view returns (uint256) {
        return vault.inventory() / UNIT;
    }

    /// @dev USDC value of `units` at the Core oracle price.
    function _notional(uint256 units) internal view returns (uint256) {
        return Units.value(units * UNIT, uint256(core.oraclePx()) * 10 ** SZ_DEC);
    }

    /// @dev The margin under which a short of `units` pauses the vault.
    function _required(uint256 units) internal view returns (uint256) {
        RiskParams.Params memory p = risk.get();
        return _notional(units) * (BPS + p.marginBufferBps) / (uint256(p.leverage) * BPS);
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }

    /// @dev What the vault's last order asks of HyperCore, in Core size units: negative sells.
    function _asked() internal view returns (int64) {
        HyperCoreGateway.Order memory o = gateway.orders(gateway.actionCount());
        int64 size = int64(o.sz / uint64(10 ** (8 - SZ_DEC)));
        return o.isBuy ? size : -size;
    }
}
