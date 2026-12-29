// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {LiquidationQueueBase} from "./LiquidationQueueBase.sol";

/// @notice Audit finding 16 as a rule: whatever LPs, prices, gains and earlier liquidations have done, a liquidation
///         leaves the queue what it is owed, and the vault turns one down for its USDC only when it would not.
/// @dev The test is its own handler: the fuzzer calls the `do…` functions.
contract LiquidationQueueInvariantsTest is LiquidationQueueBase {
    address[3] internal lps = [lp, makeAddr("second"), makeAddr("third")];

    bool internal queueSpent; // a liquidation left less than the reserve and what the queue is owed
    bool internal turnedDown; // the vault refused one it had the USDC for

    function setUp() public override {
        super.setUp();
        _deposit(lps[1], LP_DEPOSIT);
        _deposit(lps[2], LP_DEPOSIT);
        core.forceDexBalance(hedge, 40 * CORE_MARGIN); // shares worth more than the idle USDC, and room for any short

        bytes4[] memory actions = new bytes4[](6);
        actions[0] = this.doDeposit.selector;
        actions[1] = this.doRequest.selector;
        actions[2] = this.doClaim.selector;
        actions[3] = this.doLiquidate.selector;
        actions[4] = this.doMoveCash.selector;
        actions[5] = this.doMoveSharePrice.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── what LPs do ──────────────────────────────────────────────────────

    function doDeposit(uint256 who, uint256 assets) external {
        _deposit(lps[who % 3], bound(assets, 1e6, LP_DEPOSIT / 10));
    }

    function doRequest(uint256 who, uint256 shares) external {
        address a = lps[who % 3];
        shares = bound(shares, 0, vault.balanceOf(a));
        vm.prank(a);
        vault.requestWithdraw(shares);
    }

    function doClaim(uint256 who) external {
        vm.prank(lps[who % 3]);
        vault.claimQueued();
    }

    // ─── what the vault and the market do ─────────────────────────────────

    /// @dev Any size, with the USDC the vault has or, as often, an amount close to what it takes.
    function doLiquidate(uint256 seized, uint256 idle, bool close) external {
        seized = bound(seized, _smallest(CRASH_PX), _largest(CRASH_PX));
        uint256 cost = _cost(seized);
        uint256 need = _kept() + cost;
        if (close && need + 100 <= _movable()) _setIdle(bound(idle, need - 100, need + 100));
        if (cost == 0 || _cost(seized) == 0) return; // refused for another reason, such as too little margin

        uint256 kept = _kept();
        uint256 before = _idle();
        vm.prank(anyone);
        try vault.liquidate(market, risky, seized) {
            if (_idle() < kept) queueSpent = true;
        } catch (bytes memory reason) {
            if (before >= kept + cost || bytes4(reason) != ISeiz3Vault.ExceedsIdle.selector) turnedDown = true;
            return;
        }
        if (_kept() > kept + 1) queueSpent = true; // buying the stock didn't raise what the queue is owed either
        _relay();
        _sync();
    }

    /// @dev Between the vault and HyperCore, as when the stock is sold: the share price stays.
    function doMoveCash(uint256 idle) external {
        _setIdle(bound(idle, 0, _movable()));
    }

    /// @dev By what the hedge earns or loses, and by the gains that vest.
    function doMoveSharePrice(uint256 bps, uint256 secs) external {
        core.forceDexBalance(hedge, uint64(uint256(core.dexBalance(hedge, DEX)) * bound(bps, 9500, 10_500) / 10_000));
        _wait(bound(secs, 2, 6 hours));
    }

    // ─── what always holds ────────────────────────────────────────────────

    function invariant_liquidationsLeaveTheQueueItsPart() public view {
        assertFalse(queueSpent);
    }

    function invariant_theQueueHoldsBackNoMoreThanItsPart() public view {
        assertFalse(turnedDown);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev The USDC that can sit on either side, with enough left on HyperCore for the margin of any short.
    function _movable() internal view returns (uint256) {
        return _idle() + Math.saturatingSub(core.dexBalance(hedge, DEX), 10 * CORE_MARGIN);
    }
}
