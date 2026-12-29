// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 17: `syncHedge` measures the margin against the short HyperCore still has. Once HyperCore has
///         closed it for lack of margin that is no short at all, which needs none. So any caller clears the margin pause
///         and has the vault send the whole short again, to an account that can't carry it.
contract UncoveredReshortTest is RemoteBase {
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

    function test_poc_anyoneClearsTheMarginPauseOnceTheShortIsGone() public {
        _priceRisesUntilCoreClosesTheShort();
        _syncAs(stranger);

        assertEq(vault.pauseFlags(), 0, "the pause is gone");
        assertGt(vault.marginShortfall(), 0, "the margin is not back");
        assertGt(vault.maxDeposit(stranger), 0, "deposits are open");
        assertEq(_asked(), -_coreUnits(vault.inventory()), "and the whole short is on its way again");
    }

    /// @dev HyperCore wants more margin for a new short than the account had left when it closed the old one, so it
    ///      rejects every retry, and every sale of the stock waits for them.
    function test_poc_theShortItCannotCarryBlocksEverySale() public {
        _priceRisesUntilCoreClosesTheShort();
        _syncAs(stranger);
        for (uint256 i; i < 2 * uint256(risk.get().maxTries); ++i) {
            _relay();
            assertEq(core.szi(hedge), 0, "rejected");
            _syncAs(stranger);
            vm.expectRevert(ISeiz3Vault.HedgePending.selector);
            vault.unwindStep();
        }
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The short loses until the account is under the maintenance margin. A sync on the way pauses the vault, and
    ///      then HyperCore closes the short at that price.
    function _priceRisesUntilCoreClosesTheShort() internal {
        uint256 funds = uint256(core.dexBalance(hedge, DEX)) + core.entryNtl(hedge);
        uint256 px = funds * BPS / (_abs(core.szi(hedge)) * (BPS + MAINTENANCE_BPS)) + 1;
        _setPrice(px * 10 ** SZ_DEC);
        _sync();
        assertEq(vault.pauseFlags(), vault.PAUSE_MARGIN(), "paused while the short is still there");

        uint64 left = uint64(core.accountValue(hedge));
        core.forcePosition(hedge, 0, 0);
        core.forceDexBalance(hedge, left);
        _post(gateway.executedNonce());
    }

    function _syncAs(address who) internal {
        vm.prank(who);
        vault.syncHedge();
    }

    /// @dev What the vault's last order asks of HyperCore, in Core size units: negative sells.
    function _asked() internal view returns (int64) {
        HyperCoreGateway.Order memory o = gateway.orders(gateway.actionCount());
        int64 size = int64(o.sz / uint64(10 ** (8 - SZ_DEC)));
        return o.isBuy ? size : -size;
    }
}
