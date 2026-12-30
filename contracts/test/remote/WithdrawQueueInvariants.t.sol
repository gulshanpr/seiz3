// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 6 as a rule instead of a list of attacks: whatever LPs, liquidations and prices do, a claim is
///         paid what the LPs in front of it leave, and no share is paid before the money has reached its place in line.
/// @dev The test is its own handler: the fuzzer calls the `do…` functions. It writes the line down as a plain list and
///      walks all of it at every claim, to compare with what the vault paid.
contract WithdrawQueueInvariantsTest is RemoteBase {
    struct Request {
        address who;
        uint256 start; // its place: the shares that asked before it
        uint256 left; // still waiting
    }

    uint256 internal constant UNIT = 1e15; // one Core size unit, 0.001 NVDA

    address internal risky = makeAddr("risky"); // a position large enough to stay liquidatable for a whole run
    address[3] internal lps = [lp, makeAddr("second"), makeAddr("third")];

    Request[] internal line;
    uint256 internal end; // where the next request starts
    uint256 internal reached; // the furthest place the money has reached at any claim

    bool internal outOfTurn; // a share was paid before the money had reached it
    bool internal shortPaid; // a claim got less than the LPs in front left for it
    bool internal overspent; // a claim took more than the free USDC

    function setUp() public override {
        super.setUp();
        _deposit(lps[1], LP_DEPOSIT);
        _deposit(lps[2], LP_DEPOSIT);
        core.forceDexBalance(hedge, 40 * CORE_MARGIN); // shares worth more than the idle USDC, and room for any short
        _openBorrower(risky, 3000e18, 7600);
        _takeAndHedge(); // never unwound here, so the vault holds back its reserve throughout

        bytes4[] memory actions = new bytes4[](7);
        actions[0] = this.doDeposit.selector;
        actions[1] = this.doRequest.selector;
        actions[2] = this.doClaim.selector;
        actions[3] = this.doRedeem.selector;
        actions[4] = this.doLiquidate.selector;
        actions[5] = this.doCashIn.selector;
        actions[6] = this.doMoveSharePrice.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── what LPs do ──────────────────────────────────────────────────────

    function doDeposit(uint256 who, uint256 assets) external {
        _deposit(lps[who % 3], bound(assets, 1e6, LP_DEPOSIT / 10));
    }

    function doRequest(uint256 who, uint256 shares) external {
        address a = lps[who % 3];
        uint256 held = vault.balanceOf(a);
        if (held == 0) return;
        shares = bound(shares, 1, held);
        uint256 before = vault.queued(a);
        vm.prank(a);
        vault.requestWithdraw(shares);
        if (vault.queued(a) == before) return; // paid at once
        line.push(Request(a, end, shares));
        end += shares;
    }

    function doClaim(uint256 who) external {
        _claim(lps[who % 3]);
    }

    function doRedeem(uint256 who, uint256 shares) external {
        address a = lps[who % 3];
        shares = bound(shares, 0, vault.maxRedeem(a));
        vm.prank(a);
        vault.redeem(shares, a, a);
    }

    // ─── what moves the money and the share price ─────────────────────────

    /// @dev Spends idle USDC, but never what the queue is owed (audit finding 16).
    function doLiquidate(uint256 units) external {
        vm.prank(keeper);
        vault.liquidate(market, risky, bound(units, _minUnits(CRASH_PX), 200_000) * UNIT);
        _relay();
        _sync();
    }

    /// @dev Value the vault already counts turns into USDC it can pay with, as in an unwind.
    function doCashIn(uint256 amount) external {
        _cashComesIn(bound(amount, 0, core.accountValue(hedge) / 8));
    }

    function doMoveSharePrice(uint256 bps) external {
        core.forceDexBalance(hedge, uint64(uint256(core.dexBalance(hedge, DEX)) * bound(bps, 9500, 10_500) / 10_000));
        _post(gateway.executedNonce());
    }

    // ─── what always holds ────────────────────────────────────────────────

    function invariant_nobodyIsPaidOutOfTurn() public view {
        assertFalse(outOfTurn);
    }

    function invariant_everyClaimGetsWhatTheOthersLeave() public view {
        assertFalse(shortPaid);
        assertFalse(overspent);
    }

    function invariant_theQueueAddsUp() public view {
        uint256 left;
        for (uint256 i; i < line.length; ++i) {
            left += line[i].left;
        }
        assertEq(vault.queuedShares(), left);
        assertEq(vault.queued(lps[0]) + vault.queued(lps[1]) + vault.queued(lps[2]), left);
        assertEq(vault.balanceOf(address(vault)), left, "the vault holds exactly the queued shares");
    }

    /// @dev However a run ends, nobody is stuck: once there is enough, every LP is paid in full, the last one first.
    function afterInvariant() public {
        vm.prank(owner);
        vault.unpause(); // a run can end with the margin too low, which closes deposits
        _deposit(makeAddr("newcomer"), vault.convertToAssets(vault.queuedShares()) + risk.get().withdrawReserve + 1e6);
        for (uint256 i = 3; i > 0; --i) {
            _claim(lps[i - 1]);
            assertEq(vault.previewRedeem(vault.queued(lps[i - 1])), 0);
        }
        assertFalse(outOfTurn || shortPaid || overspent);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _claim(address who) internal {
        uint256 before = vault.queued(who);
        if (before == 0) return;
        _post(gateway.executedNonce()); // nothing is paid on a snapshot from before the request (audit finding 26)
        uint256 free = Math.saturatingSub(usdc.balanceOf(address(vault)), risk.get().withdrawReserve);
        uint256 cash = usdc.balanceOf(who);
        uint256 due = _due(who, _payable(free));
        uint256 dueUsdc = vault.previewRedeem(due);

        vm.prank(who);
        try vault.claimQueued() {} catch {} // nothing to pay: compared with `due` below
        uint256 paid = before - vault.queued(who);

        if (paid < due && dueUsdc != 0) shortPaid = true;
        if (usdc.balanceOf(who) - cash > free) overspent = true;
        if (_crossOff(who, paid) > reached) outOfTurn = true;
    }

    /// @dev The most shares `free` USDC redeems.
    function _payable(uint256 free) internal view returns (uint256) {
        return Math.mulDiv(free + 1, vault.totalSupply() + 1e6, vault.totalAssets() + 1, Math.Rounding.Ceil) - 1;
    }

    /// @dev Hands `shares` out along the whole line, and notes how far they got.
    /// @return due what `who` gets of them
    function _due(address who, uint256 shares) internal returns (uint256 due) {
        for (uint256 i; i < line.length; ++i) {
            uint256 part = Math.min(line[i].left, shares);
            shares -= part;
            if (line[i].who == who) due += part;
            if (part != 0) reached = Math.max(reached, line[i].start + part);
        }
    }

    /// @dev Takes `paid` shares off the requests of `who`, the oldest first.
    /// @return place the furthest place that was paid
    function _crossOff(address who, uint256 paid) internal returns (uint256 place) {
        for (uint256 i; i < line.length && paid != 0; ++i) {
            if (line[i].who != who) continue;
            uint256 part = Math.min(line[i].left, paid);
            if (part == 0) continue;
            paid -= part;
            line[i].left -= part;
            line[i].start += part;
            place = line[i].start;
        }
    }

    function _cashComesIn(uint256 amount) internal {
        core.forceDexBalance(hedge, uint64(core.dexBalance(hedge, DEX) - amount));
        usdc.mint(address(vault), amount);
        _post(gateway.executedNonce());
    }
}
