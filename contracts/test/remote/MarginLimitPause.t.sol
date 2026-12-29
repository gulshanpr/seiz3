// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../../src/RiskParams.sol";
import {Units} from "../../src/libs/Units.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 14: `liquidate` accepts a short that needs exactly the margin the hedge account has, and
///         `syncHedge` pauses the vault as soon as the account has less than that. Whatever the hedge order costs is
///         then missing, so anyone can pause the vault with a liquidation of the right size, which the vault pays for.
contract MarginLimitPauseTest is RemoteBase {
    /// @dev What HyperCore takes from an IOC order on a builder-deployed perp: 0.045%, doubled for its deployer.
    uint16 internal constant USUAL_FEE_BPS = 9;

    address internal borrower2 = makeAddr("borrower2");

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        _setPrice(CRASH_PX); // both borrowers can be liquidated
    }

    // ─── proof of concept: these pass on the vulnerable contract ──────────

    function test_poc_theOrdersFeePausesTheVault() public {
        _fundTheLimitFor(SEIZE);
        core.setFeeBps(USUAL_FEE_BPS);
        _liquidate(SEIZE);
        _relay();
        _sync();
        _assertPausedForMargin();
    }

    /// @dev The order may sell down to `hedgeCapBps` under the oracle price. The account is short of the difference.
    function test_poc_aFillUnderTheOraclePausesTheVault() public {
        _fundTheLimitFor(SEIZE);
        _liquidate(SEIZE);
        core.setMarkPx(_floorOf(gateway.actionCount())); // the best bid is at the order's limit
        _place(gateway.actionCount());
        core.processBlock();
        _setPrice(CRASH_PX);
        _relayed();
        _sync();
        _assertPausedForMargin();
    }

    /// @dev No cost at all, only the smallest step the price can take.
    function test_poc_onePriceTickPausesTheVault() public {
        _fundTheLimitFor(SEIZE);
        _liquidate(SEIZE);
        _relay();
        _setPrice(CRASH_PX + 10 ** SZ_DEC);
        _sync();
        _assertPausedForMargin();
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Give the hedge account the least margin with which the vault takes `seized`, by its own `marginTarget`.
    function _fundTheLimitFor(uint256 seized) internal {
        RiskParams.Params memory p = risk.get();
        p.maxLiquidation = Units.value(seized, CRASH_PX);
        _setRisk(p);
        core.forceDexBalance(hedge, uint64(vault.marginTarget()));
        _post(gateway.executedNonce());
    }

    /// @dev Closed to deposits and liquidations, and another sync doesn't help.
    function _assertPausedForMargin() internal {
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN());
        assertEq(vault.confirmedShort(), -_coreUnits(vault.inventory()), "though the hedge is in place");
        assertGt(vault.marginShortfall(), 0);
        assertEq(vault.maxDeposit(lp), 0);
        vm.prank(keeper);
        vm.expectRevert(ISeiz3Vault.VaultPaused.selector);
        vault.liquidate(market, borrower2, SEIZE);
        _sync();
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN());
    }

    /// @dev The limit price of a gateway order, as a raw perp price.
    function _floorOf(uint64 nonce) internal view returns (uint64) {
        HyperCoreGateway.Order memory o = gateway.orders(nonce);
        return o.limitPx / uint64(10 ** (2 + SZ_DEC));
    }

    /// @dev A snapshot that acknowledges every order, a few seconds later.
    function _relayed() internal {
        _nextBlock(risk.get().orderDelaySec);
        _post(gateway.actionCount());
    }
}
