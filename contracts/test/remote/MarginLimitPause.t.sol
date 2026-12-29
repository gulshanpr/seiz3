// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 14: `liquidate` accepted a short that needed exactly the margin the hedge account had, and
///         `syncHedge` paused the vault as soon as the account had less than that. Whatever the hedge order cost was then
///         missing, so anyone could pause the vault with a liquidation of the right size, which the vault pays for.
///         A liquidation now needs room for that cost on top.
/// @dev The limit is the vault's own `marginTarget`. All three tests failed before the fix.
contract MarginLimitPauseTest is RemoteBase {
    /// @dev What HyperCore takes from an IOC order on a builder-deployed perp: 0.045%, doubled for its deployer.
    uint16 internal constant USUAL_FEE_BPS = 9;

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

    /// @dev Hedged, and open to deposits and liquidations.
    function _assertOpen() internal view {
        assertEq(vault.pauseFlags(), 0);
        assertGt(vault.maxDeposit(lp), 0);
        (int64 delta,) = _pending();
        assertEq(delta, 0, "settled");
    }
}
