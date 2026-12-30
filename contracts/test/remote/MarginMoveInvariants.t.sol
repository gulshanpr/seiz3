// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {SharePriceInvariantsTest} from "./SharePriceInvariants.t.sol";

/// @notice Audit finding 21 as a rule: however long a margin move takes and whatever happens meanwhile, neither the
///         operator's calls nor the transfer itself moves the share price, the vault opens only once the transfer shows,
///         and the operator owns just what it sent.
/// @dev Finding 3's runs, with a margin move in steps between everything else: said, sent in parts, shown, ended. (In
///      `OperatorMarginInvariantsTest` a whole move is one step.) Finding 3's rules have to hold as well.
contract MarginMoveInvariantsTest is SharePriceInvariantsTest {
    uint256 internal due; // of the move under way, still to be sent
    bool internal toCore;
    bool internal openedEarly; // `unpause` went through with margin still on its way
    uint256 internal owned = CORE_MARGIN; // what the operator's margin has to be by now
    uint64 internal balanceBefore; // on HyperCore, when the move under way started

    function setUp() public override {
        super.setUp();
        bytes4[] memory actions = new bytes4[](4);
        actions[0] = this.doStartMove.selector;
        actions[1] = this.doSend.selector;
        actions[2] = this.doTryToEnd.selector;
        actions[3] = this.doEnd.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
    }

    // ─── the operator ─────────────────────────────────────────────────────

    function doStartMove(uint256 amount, bool toCore_) external {
        if (_moving()) return;
        // HyperCore lets nobody take out what the short needs
        uint256 most = toCore_ ? 50 * CORE_MARGIN : Math.min(vault.coreMargin(), core.accountValue(hedge) / 2);
        amount = bound(amount, 0, most);
        uint256 before = _worth(lp);
        vm.prank(owner);
        vault.startMarginMove(amount, toCore_);
        _compareEither(before);
        (due, toCore, balanceBefore) = (amount, toCore_, core.dexBalance(hedge, DEX));
    }

    /// @dev A part of it or all that is left, and the relayer's next snapshot.
    function doSend(uint256 part, bool all) external {
        if (due == 0) return;
        part = all ? due : bound(part, 1, due);
        _post(gateway.executedNonce());
        uint256 before = _worth(lp);
        uint64 was = core.dexBalance(hedge, DEX);
        core.forceDexBalance(hedge, toCore ? was + uint64(part) : was - uint64(part));
        due -= part;
        bool vesting = vault.lockedGain() != 0;
        _post(gateway.executedNonce());
        if (!vesting) _compareEither(before); // else the second in between has raised it
    }

    /// @dev Too early, often.
    function doTryToEnd() external {
        if (!_moving()) return;
        uint256 before = _worth(lp);
        uint256 margin = vault.coreMargin();
        vm.prank(owner);
        vault.unpause();
        if (due != 0) openedEarly = true;
        _compareEither(before);
        _booked(margin);
    }

    /// @dev What `base-stack.sh margin` does once all of it shows: fills may have changed the balance too.
    function doEnd() public {
        if (!_moving() || due != 0) return;
        uint256 before = _worth(lp);
        uint256 margin = vault.coreMargin();
        (, uint256 cash) = gateway.usdcHeld();
        uint256 was = vault.cashBefore();
        vm.startPrank(owner);
        if (was > cash + margin) {
            // it took out all of its own, and a fill cost a little on top: that came out of the LPs' gain
            uint256 over = was - cash - margin;
            usdc.mint(owner, over);
            usdc.approve(address(vault), over);
            vault.payHedgeGain(over);
            margin += over;
        }
        vault.startMarginMove(cash > was ? cash - was : was - cash, cash > was);
        vault.unpause();
        vm.stopPrank();
        _compareEither(before);
        _booked(margin);
    }

    // ─── what always holds ────────────────────────────────────────────────

    function invariant_theVaultStaysPausedUntilTheMarginShows() public view {
        assertFalse(openedEarly);
        if (due != 0) assertTrue(_moving());
    }

    function invariant_theOperatorOwnsWhatItMoved() public view {
        assertEq(vault.coreMargin(), owned);
    }

    /// @dev However a run ends, the operator can finish.
    function afterInvariant() public override {
        if (_moving()) {
            uint64 was = core.dexBalance(hedge, DEX);
            core.forceDexBalance(hedge, toCore ? was + uint64(due) : was - uint64(due));
            due = 0;
            _post(gateway.executedNonce());
            this.doEnd();
            assertEq(vault.pauseFlags(), 0);
        }
        super.afterInvariant();
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _moving() internal view returns (bool) {
        return vault.pauseFlags() & vault.PAUSE_FUNDING() != 0;
    }

    /// @dev The operator's calls may not lower the share price either, locked gain or not.
    function _compareEither(uint256 before) internal {
        _compare(before);
        if (_worth(lp) + ROUNDING < before) loweredBy = msg.sig;
    }

    /// @dev A move adds to the operator's margin what the balance on HyperCore has changed by since it started.
    function _booked(uint256 margin) internal {
        owned = margin + core.dexBalance(hedge, DEX) - balanceBefore;
    }
}
