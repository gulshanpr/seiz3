// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit finding 26 as a rule instead of a list of attacks: in whatever order LPs, trades, HyperCore's price and the
///         relayer's snapshots come, no LP is paid before a snapshot shows what it could know when it asked, none is paid
///         more than the share price it asked at or the one it is paid at, and no exit moves the price for the others.
/// @dev The test is its own handler: the fuzzer calls the `do…` functions. It keeps every request in a list of its own and
///      works out from that what each claim may pay.
contract ExitPriceInvariantsTest is RemoteBase {
    struct Request {
        address who;
        uint256 left; // shares still waiting
        uint256 price; // of `UNIT` shares, when it was made
        uint256 askedAt;
        uint64 orders; // sent to HyperCore by then
    }

    uint256 internal constant UNIT = 1e27;
    uint256 internal constant ROUNDING = 3; // in millionths of a USDC

    address internal risky = makeAddr("risky"); // a position large enough to stay liquidatable for a whole run
    address internal stays = makeAddr("stays"); // an LP who never asks
    address[2] internal lps = [lp, makeAddr("second")];

    Request[] internal requests;
    uint256 internal px = CRASH_PX;

    bool internal tooEarly; // paid while the last snapshot could still miss something
    bool internal instantWhileOpen; // or without asking at all
    bool internal overpaid;
    bool internal underpaid;
    bool internal movedThePrice; // an exit changed what the shares of `stays` are worth

    function setUp() public virtual override {
        super.setUp();
        _addLiquidity(_poolDepth(), 3000, "wide"); // the pool can trade at every price these runs reach
        _deposit(lps[1], LP_DEPOSIT);
        _deposit(stays, LP_DEPOSIT);
        _openBorrower(risky, 650_000e6 * 1e18 / START_PX, 7600); // about half of what the lender has left
        _setPrice(CRASH_PX);

        bytes4[] memory actions = new bytes4[](11);
        actions[0] = this.doDeposit.selector;
        actions[1] = this.doAsk.selector;
        actions[2] = this.doClaim.selector;
        actions[3] = this.doRedeem.selector;
        actions[4] = this.doLiquidate.selector;
        actions[5] = this.doSell.selector;
        actions[6] = this.doMovePriceUnseen.selector;
        actions[7] = this.doHeartbeat.selector;
        actions[8] = this.doRelay.selector;
        actions[9] = this.doSync.selector;
        actions[10] = this.doWait.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
        targetContract(address(this));
    }

    // ─── what LPs do ──────────────────────────────────────────────────────

    function doDeposit(uint256 who, uint256 assets) external virtual {
        _deposit(lps[who % 2], bound(assets, 1e6, LP_DEPOSIT / 10));
    }

    function doAsk(uint256 who, uint256 shares) external {
        address a = lps[who % 2];
        uint256 held = vault.balanceOf(a);
        if (held == 0) return;
        shares = bound(shares, 1, held);
        uint256 before = vault.queued(a);
        uint256 worth = _worth(stays);
        bool open = _open();
        Request memory r = Request(a, shares, vault.previewRedeem(UNIT), block.timestamp, gateway.actionCount());
        vm.prank(a);
        vault.requestWithdraw(shares);
        if (vault.queued(a) != before) requests.push(r);
        else if (open) instantWhileOpen = true;
        _compare(worth);
    }

    function doClaim(uint256 who) external {
        address a = lps[who % 2];
        uint256 before = vault.queued(a);
        uint256 cash = usdc.balanceOf(a);
        uint256 price = vault.previewRedeem(UNIT);
        uint256 worth = _worth(stays);
        bool open = _open();
        vm.prank(a);
        vault.claimQueued();
        _check(a, before - vault.queued(a), usdc.balanceOf(a) - cash, price, open);
        _compare(worth);
    }

    function doRedeem(uint256 who, uint256 shares) external {
        address a = lps[who % 2];
        shares = bound(shares, 0, vault.maxRedeem(a));
        if (shares == 0) return;
        if (_open()) instantWhileOpen = true;
        uint256 worth = _worth(stays);
        vm.prank(a);
        vault.redeem(shares, a, a);
        _compare(worth);
    }

    // ─── what moves the share price ───────────────────────────────────────

    /// @dev Small ones, so that the vault sells everything again within a run.
    function doLiquidate(uint256 units) external {
        _setPrice(px); // the lending oracle too
        units = bound(units, _minUnits(px), 3 * uint256(risk.get().maxUnhedged) / 2);
        vm.prank(keeper);
        vault.liquidate(market, risky, units * 10 ** (18 - SZ_DEC));
    }

    function doSell() external {
        _relay();
        if (_inFlight()) _sync();
        _wait(risk.cooldown());
        _alignPool(px);
        vault.unwindStep();
    }

    /// @dev On HyperCore only: whoever watches it knows before the vault does.
    function doMovePriceUnseen(uint256 bps) external {
        px = Math.max(px * bound(bps, 9700, 10_300) / 10_000, CRASH_PX * 8 / 10);
        px = Math.min(px, CRASH_PX);
        px -= px % 10 ** SZ_DEC;
        core.setPx(_raw(px));
    }

    /// @dev A snapshot without the orders that are on their way.
    function doHeartbeat() external {
        _post(gateway.executedNonce());
    }

    function doRelay() external {
        _relay();
    }

    function doSync() external {
        _sync();
    }

    function doWait(uint256 secs) external {
        _wait(bound(secs, 1, vault.GAIN_VESTING()));
    }

    // ─── what always holds ────────────────────────────────────────────────

    function invariant_nobodyLeavesAheadOfASnapshot() public view {
        assertFalse(tooEarly, "a claim");
        assertFalse(instantWhileOpen, "an instant exit");
    }

    function invariant_everyExitIsPaidTheLowerPrice() public view {
        assertFalse(overpaid);
        assertFalse(underpaid);
    }

    function invariant_noExitMovesTheSharePrice() public view {
        assertFalse(movedThePrice);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev Takes `paid` shares off the requests of `who`, the oldest first, and compares `assets` with what they allow.
    function _check(address who, uint256 paid, uint256 assets, uint256 price, bool open) internal {
        HyperCoreGateway.Snapshot memory s = gateway.lastSnapshot();
        uint256 due;
        for (uint256 i; i < requests.length && paid != 0; ++i) {
            Request storage r = requests[i];
            if (r.who != who || r.left == 0) continue;
            uint256 part = Math.min(r.left, paid);
            paid -= part;
            r.left -= part;
            due += part * Math.min(r.price, price);
            if (open && (s.observedAt <= r.askedAt || s.executedNonce < r.orders)) tooEarly = true;
        }
        due /= UNIT;
        if (assets > due || paid != 0) overpaid = true;
        if (assets < due) underpaid = true;
    }

    function _compare(uint256 before) internal {
        uint256 worth = _worth(stays);
        if (worth > before + ROUNDING || worth + ROUNDING < before) movedThePrice = true;
    }

    function _open() internal view returns (bool) {
        return vault.inventory() != 0 || _inFlight();
    }

    function _inFlight() internal view returns (bool) {
        (int64 delta,) = _pending();
        return delta != 0;
    }
}
