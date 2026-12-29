// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {MarketParams} from "@morpho-blue/interfaces/IMorpho.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {Units} from "../../src/libs/Units.sol";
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
    uint256 internal constant SMALLEST = 0.062e18; // the smallest the vault takes at CRASH_PX: $12.12

    address internal borrower2 = makeAddr("borrower2");
    RivalLiquidator internal rival;

    function setUp() public override {
        super.setUp();
        _openBorrower(borrower2, COLLATERAL, 7600);
        rival = new RivalLiquidator(vault);
        _setPrice(CRASH_PX); // both borrowers can be liquidated
    }

    // ─── the attack no longer keeps the vault out ─────────────────────────

    function test_liquidate_refusesDust() public {
        vm.expectRevert(ISeiz3Vault.TooSmall.selector);
        rival.syncAndLiquidate(market, borrower, DUST);
        assertEq(_pendingDelta(), 0, "the hedge slot is still free");
    }

    function test_liquidate_rightAfterTheSmallestLiquidation() public {
        rival.syncAndLiquidate(market, borrower, SMALLEST);
        assertEq(_pendingDelta(), -62, "a short is in flight");

        uint256 idle = usdc.balanceOf(address(vault));
        _liquidate(SEIZE);
        uint256 repaid = idle - usdc.balanceOf(address(vault));

        assertGt(Units.value(SEIZE, CRASH_PX) - repaid, 500e6, "the vault earns the bonus, not the caller");
        assertEq(vault.inventory(), SMALLEST + SEIZE);
        assertEq(_pendingDelta(), -40_062, "both shorts are in flight");
    }

    /// @dev `syncHedge` is open to anyone, so the rival can keep the vault from ever being Idle. It liquidates anyway.
    function test_liquidate_whileARivalAlwaysKeepsAShortInFlight() public {
        rival.syncAndLiquidate(market, borrower, SMALLEST);
        for (uint256 i; i < 10; ++i) {
            assertLt(_pendingDelta(), 0, "a short is in flight");
            if (i % 2 == 1) _relay(); // every other round it is filled already, and only the sync is missing
            _liquidateSecond(1e18);
            _relay();
            rival.syncAndLiquidate(market, borrower, SMALLEST);
        }
        assertEq(vault.inventory(), 10e18 + 11 * SMALLEST);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _liquidateSecond(uint256 seized) internal {
        vm.prank(keeper);
        vault.liquidate(market, borrower2, seized);
    }

    function _pendingDelta() internal view returns (int64 delta) {
        (delta,) = _pending();
    }
}
