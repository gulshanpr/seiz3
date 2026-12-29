// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 14: `liquidate` accepted a short that needed exactly the margin the hedge account had, and
///         `syncHedge` paused the vault as soon as the account had less than that. Whatever the hedge order cost was then
///         missing, so anyone could pause the vault with a liquidation of the right size, which the vault pays for.
///         A liquidation now needs room for that cost on top.
/// @dev No test knows the numbers of one setup: the rules the limit is made of, the sizes and the fee are fuzzed, and the
///      limit itself is the vault's own `marginTarget`. The three tests at the top failed before the fix.
contract MarginLimitPauseTest is RemoteBase {
    using stdStorage for StdStorage;

    uint256 internal constant BPS = 10_000;
    /// @dev What HyperCore takes from an IOC order on a builder-deployed perp: 0.045%, doubled for its deployer.
    uint16 internal constant USUAL_FEE_BPS = 9;
    /// @dev The same with the highest share a deployer can ask for (300%), which makes it six times 0.045%.
    uint16 internal constant HIGHEST_FEE_BPS = 27;

    /// @dev The risk parameters that decide how much margin a short needs and what its order may cost.
    struct Rules {
        uint16 leverage;
        uint16 marginBufferBps;
        uint16 hedgeCapBps;
        uint16 oracleBandBps;
    }

    address internal borrower2 = makeAddr("borrower2");

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        _setPrice(CRASH_PX); // both borrowers can be liquidated
    }

    // ─── the order's cost no longer pauses the vault ──────────────────────

    function test_liquidate_atTheLimitSurvivesTheOrdersFee() public {
        _setAccountValue(_limitFor(SEIZE));
        core.setFeeBps(USUAL_FEE_BPS);
        _liquidate(SEIZE);
        _relay();
        _sync();
        _assertOpen();
    }

    /// @dev The order may sell down to `hedgeCapBps` under the oracle price. The account is short of the difference.
    function test_liquidate_atTheLimitSurvivesAFillUnderTheOracle() public {
        _setAccountValue(_limitFor(SEIZE));
        _liquidate(SEIZE);
        _fillAtTheWorstPrice();
        _priceSettlesAt(CRASH_PX);
        _sync();
        _assertOpen();
    }

    function test_liquidate_atTheLimitSurvivesAPriceTick() public {
        _setAccountValue(_limitFor(SEIZE));
        _liquidate(SEIZE);
        _relay();
        _setPrice(CRASH_PX + 10 ** SZ_DEC);
        _sync();
        _assertOpen();
    }

    // ─── under any rules, at any size ─────────────────────────────────────

    /// @dev All of it at once: the worst fill, any fee, and Core's price catching up with a lending oracle anywhere in
    ///      the band.
    function testFuzz_liquidate_atTheLimitIsNotPausedByItsOwnOrder(
        Rules memory rules,
        uint256 size,
        uint256 feeBps,
        uint256 riseBps
    ) public {
        _setRules(rules);
        size = _anySize(size);
        core.setFeeBps(uint16(bound(feeBps, 0, HIGHEST_FEE_BPS)));

        _setAccountValue(_limitFor(size));
        _liquidate(size);
        _fillAtTheWorstPrice();
        _priceSettlesAt(_risenBy(bound(riseBps, 0, risk.get().oracleBandBps)));
        _sync();
        _assertOpen();
    }

    /// @dev HyperCore fills a part, the vault sends the rest again, and both parts fill at the worst price.
    function testFuzz_liquidate_atTheLimitIsNotPausedByARetry(
        Rules memory rules,
        uint256 size,
        uint256 fillBps,
        uint256 riseBps
    ) public {
        _setRules(rules);
        size = _anySize(size);
        core.setFeeBps(HIGHEST_FEE_BPS);

        _setAccountValue(_limitFor(size));
        _liquidate(size);
        core.setFillBps(uint16(bound(fillBps, 0, BPS)));
        _fillAtTheWorstPrice();
        _priceSettlesAt(CRASH_PX);
        _sync();
        assertEq(vault.pauseFlags(), 0, "after the first part");

        core.setFillBps(uint16(BPS));
        _fillAtTheWorstPrice(); // nothing to fill if what was left is within `maxUnhedged`
        _priceSettlesAt(_risenBy(bound(riseBps, 0, risk.get().oracleBandBps)));
        _sync();
        _assertOpen();
    }

    /// @dev On top of a short that is confirmed or still on its way: the limit is for all of them together.
    function testFuzz_liquidate_atTheLimitAfterAnotherOne(
        Rules memory rules,
        uint256 first,
        uint256 second,
        uint256 riseBps,
        bool confirmed
    ) public {
        _setRules(rules);
        first = _anySize(first);
        second = _anySize(second);
        if (second < first) (first, second) = (second, first); // a smaller one would have to wait for the bigger
        core.setFeeBps(HIGHEST_FEE_BPS);

        uint256 limit = _limitFor(first + second);
        _setAccountValue(limit);
        _liquidate(first);
        if (confirmed) {
            _fillAtTheWorstPrice();
            _priceSettlesAt(CRASH_PX);
            _sync();
            _setAccountValue(limit); // the first order's cost is made up for
        }
        _liquidateSecond(second);
        _fillAtTheWorstPrice();
        _priceSettlesAt(_risenBy(bound(riseBps, 0, risk.get().oracleBandBps)));
        _sync();
        assertEq(vault.confirmedShort(), -_coreUnits(first + second));
        _assertOpen();
    }

    // ─── the limit is no higher than it has to be, and the views agree ────

    /// @dev When everything goes as badly as the limit allows for, less than 0.1% of the short is left over: the fee is
    ///      rounded up, and is charged on a price under the oracle.
    function testFuzz_liquidate_asksForNoMoreThanTheOrderCanCost(Rules memory rules, uint256 size) public {
        _setRules(rules);
        size = _anySize(size);
        core.setFeeBps(HIGHEST_FEE_BPS);

        _setAccountValue(_limitFor(size));
        _liquidate(size);
        _fillAtTheWorstPrice();
        _priceSettlesAt(_risenBy(risk.get().oracleBandBps));
        assertLe(core.accountValue(hedge) - _requiredMargin(), Units.value(size, CRASH_PX) / 1000);
    }

    /// @dev `marginTarget` is what the operator funds the account to. One USDC unit under it is refused, with or without
    ///      stock in the vault.
    function testFuzz_marginTarget_isWhatTheNextLiquidationNeeds(Rules memory rules, uint256 stock, uint256 size)
        public
    {
        _setRules(rules);
        size = _anySize(size);
        if (stock % 4 != 0) {
            stock = _anySize(stock);
            _setAccountValue(_limitFor(stock));
            _liquidate(stock);
            _relay();
            _sync();
        }

        uint256 target = _limitFor(size);
        _setAccountValue(target - 1);
        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.LowMargin.selector);
        vault.liquidate(market, borrower2, size);

        _setAccountValue(target);
        _liquidateSecond(size);
    }

    /// @dev Only what a liquidation needs has changed. The vault still pauses at the same margin, to the unit.
    function testFuzz_sync_stillPausesUnderTheBuffer(Rules memory rules, uint256 size) public {
        _setRules(rules);
        size = _anySize(size);
        _setAccountValue(_limitFor(size));
        _liquidate(size);
        _relay();
        _sync();

        RiskParams.Params memory p = risk.get();
        uint256 required = Units.value(size, CRASH_PX) * (BPS + p.marginBufferBps) / (p.leverage * BPS);
        _setAccountValue(required - 1);
        _sync();
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN());
        assertEq(vault.marginShortfall(), 1);

        _setAccountValue(required);
        _sync();
        _assertOpen();
    }

    // ─── setup ────────────────────────────────────────────────────────────

    /// @dev From 1x with twice the margin to 50x with none to spare, and up to 10% for the order cap and the band.
    ///      HyperCore's own leverage follows, as the operator would set it.
    function _setRules(Rules memory rules) internal {
        RiskParams.Params memory p = risk.get();
        p.leverage = uint16(bound(rules.leverage, 1, 50));
        p.marginBufferBps = uint16(bound(rules.marginBufferBps, 0, BPS));
        p.hedgeCapBps = uint16(bound(rules.hedgeCapBps, 0, BPS / 10));
        p.oracleBandBps = uint16(bound(rules.oracleBandBps, 0, BPS / 10));
        _setRisk(p);
        stdstore.enable_packed_slots().target(address(core)).sig("leverage()").checked_write(p.leverage);
    }

    /// @dev Whole Core size units, from the smallest liquidation the vault takes to SEIZE.
    function _anySize(uint256 seed) internal view returns (uint256) {
        return Units.fromCoreSize(uint64(bound(seed, _minUnits(CRASH_PX), uint64(_coreUnits(SEIZE)))), SZ_DEC);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The least margin with which the vault takes `size` on top of its stock, by its own account. It also becomes
    ///      the most the vault takes in one liquidation.
    function _limitFor(uint256 size) internal returns (uint256) {
        RiskParams.Params memory p = risk.get();
        p.maxLiquidation = Units.value(size, CRASH_PX);
        _setRisk(p);
        return vault.marginTarget();
    }

    /// @dev The operator moves margin until the account, with what its short has earned or lost, is worth `value`.
    function _setAccountValue(uint256 value) internal {
        vm.prank(owner);
        vault.startMarginMove();
        core.forceDexBalance(hedge, uint64(uint256(int256(value) - core.uPnl(hedge))));
        _post(gateway.executedNonce());
        vm.prank(owner);
        vault.unpause();
        assertEq(core.accountValue(hedge), value);
    }

    /// @dev Every order on its way finds its best bid right at its limit price.
    function _fillAtTheWorstPrice() internal {
        for (uint64 i = gateway.executedNonce() + 1; i <= gateway.actionCount(); ++i) {
            HyperCoreGateway.Order memory o = gateway.orders(i);
            core.setMarkPx(o.limitPx / uint64(10 ** (2 + SZ_DEC)));
            _place(i);
            core.processBlock();
        }
    }

    /// @dev The price a few seconds later, in a snapshot that acknowledges every order.
    function _priceSettlesAt(uint256 usd6) internal {
        core.setPx(_raw(usd6));
        _nextBlock(risk.get().orderDelaySec);
        _post(gateway.actionCount());
    }

    function _risenBy(uint256 bps) internal pure returns (uint256) {
        return CRASH_PX * (BPS + bps) / BPS;
    }

    function _liquidateSecond(uint256 seized) internal {
        vm.prank(keeper);
        vault.liquidate(market, borrower2, seized);
    }

    /// @dev Under this the vault pauses: what is missing from an empty account.
    function _requiredMargin() internal returns (uint256 required) {
        uint256 clean = vm.snapshotState();
        core.forceDexBalance(hedge, 0);
        core.forcePosition(hedge, 0, 0);
        _post(gateway.executedNonce());
        required = vault.marginShortfall();
        vm.revertToState(clean);
    }

    /// @dev Hedged, and open to deposits and liquidations.
    function _assertOpen() internal view {
        assertEq(vault.pauseFlags(), 0);
        assertGt(vault.maxDeposit(lp), 0);
        (int64 delta,) = _pending();
        assertEq(delta, 0, "settled");
    }
}
