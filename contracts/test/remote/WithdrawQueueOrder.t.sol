// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
import {WithdrawQueueLib} from "../../src/libs/WithdrawQueueLib.sol";
import {Seiz3VaultRemote} from "../../src/remote/Seiz3VaultRemote.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice An LP that joins the withdrawal queue and claims from it in one call.
contract QueueJumper {
    Seiz3VaultRemote internal immutable vault;

    constructor(Seiz3VaultRemote vault_) {
        vault = vault_;
    }

    function deposit(uint256 assets) external {
        IERC20 usdc = vault.usdc();
        usdc.approve(address(vault), assets);
        vault.deposit(assets, address(this));
    }

    function run() external {
        vault.requestWithdraw(vault.balanceOf(address(this)));
        vault.claimQueued();
    }
}

/// @notice Audit finding 6 (.solidity-auditor/runs/20261223-030250/full-report.md): `claimQueued` used to pay whoever
///         called it out of all the free USDC without looking at who else was waiting, so an LP who joined the queue
///         last could leave first: with all 200,000 USDC in the first case here, in one call. The queue is now paid in
///         the order LPs joined it.
/// @dev Most of the vault's value sits on HyperCore here, as it does after a run of liquidations: each of the two LPs
///      owns 300,000 USDC of it, and the vault has 200,000 to pay with.
contract WithdrawQueueOrderTest is RemoteBase {
    uint64 internal constant ON_CORE = 400_000e6;
    uint256 internal constant IDLE = 2 * LP_DEPOSIT;
    uint256 internal constant WORTH = 300_000e6; // what each LP owns
    uint256 internal constant ROUNDING = 5; // in millionths of a USDC

    QueueJumper internal jumper;
    address internal late;

    function setUp() public override {
        super.setUp();
        jumper = new QueueJumper(vault);
        late = address(jumper);
        usdc.mint(late, LP_DEPOSIT);
        jumper.deposit(LP_DEPOSIT); // at the price `lp` paid: the operator's margin isn't in it
        core.forceDexBalance(hedge, CORE_MARGIN + ON_CORE); // what the hedge has earned is
        _post(gateway.executedNonce());
    }

    // ─── the late LP waits its turn ───────────────────────────────────────

    function test_lateLp_cantTakeWhatAnEarlierLpWaitsFor() public {
        _requestAll(lp);
        assertEq(vault.instantLiquidity(), 0, "everything the vault has is owed to the first LP");
        _wait(1 days);

        vm.expectRevert(ISeiz3Vault.NothingToClaim.selector);
        jumper.run();

        assertApproxEqAbs(_claim(lp), IDLE, ROUNDING, "it is still there for the LP who queued a day earlier");
    }

    /// Cash that comes back later goes down the line too, however often the late LP tries.
    function test_lateLp_isPaidOnceTheEarlierOneIsCovered() public {
        _requestAll(lp);
        _claim(lp);
        _requestAll(late);

        _cashComesIn(60_000e6);
        assertLe(_claimIfAny(late), ROUNDING, "the first LP still waits for 100,000");

        _cashComesIn(60_000e6);
        assertApproxEqAbs(_claim(late), 20_000e6, ROUNDING, "what is left over once the first LP is covered");
        assertApproxEqAbs(_claim(lp), 100_000e6, ROUNDING, "which finds its part untouched");
        assertEq(vault.queued(lp), 0);

        _cashComesIn(WORTH - 20_000e6);
        assertApproxEqAbs(_claim(late), WORTH - 20_000e6, ROUNDING, "then it is the late LP's turn");
    }

    /// Paying in order must not mean waiting for the LPs ahead to act: one may have lost its key, or be on USDC's
    /// blocklist.
    function test_anLpWhoNeverClaims_doesntStopTheLine() public {
        _requestAll(lp); // never heard of again
        _requestAll(late);
        _cashComesIn(ON_CORE); // enough for both

        assertApproxEqAbs(_claim(late), WORTH, ROUNDING);
        assertEq(vault.queued(late), 0, "paid in full");
        assertApproxEqAbs(usdc.balanceOf(address(vault)), WORTH, ROUNDING, "with the other part left where it was");
    }

    /// Any two amounts and any cash, in one part or two: the late LP gets what the first one doesn't need, no more.
    function testFuzz_lateLp_getsOnlyWhatIsLeft(uint256 first, uint256 second, uint256 cash, uint256 more) public {
        first = _request(lp, bound(first, _tooMuchForNow(), vault.balanceOf(lp)));
        second = _request(late, bound(second, 1e12, vault.balanceOf(late)));
        cash = bound(cash, 0, ON_CORE / 2);
        more = bound(more, 0, ON_CORE / 2);

        _cashComesIn(cash);
        uint256 paid = _claimIfAny(late);
        assertApproxEqAbs(paid, _min(_over(IDLE + cash, first), second), ROUNDING);

        _cashComesIn(more);
        paid += _claimIfAny(late);
        assertApproxEqAbs(paid, _min(_over(IDLE + cash + more, first), second), ROUNDING);
        assertApproxEqAbs(_claimIfAny(lp), _min(IDLE + cash + more, first), ROUNDING, "the first LP lost nothing by it");
    }

    // ─── asking more than once ────────────────────────────────────────────

    /// The shares an LP adds later go to the end of the line; the ones already in it stay where they are.
    function test_askingAgain_keepsTheEarlierPlaceAndPassesNobody() public {
        uint256 shares = vault.balanceOf(lp);
        _request(lp, shares * 9 / 10); // 270,000 USDC
        _requestAll(late); // 300,000
        _request(lp, vault.balanceOf(lp)); // the other 30,000

        assertApproxEqAbs(_claim(lp), IDLE, ROUNDING, "its first request is still first");
        _cashComesIn(70_000e6 + WORTH);
        assertApproxEqAbs(_claim(lp), 70_000e6, ROUNDING, "the second waits behind the other LP");
        assertApproxEqAbs(_claim(late), WORTH, ROUNDING);

        _cashComesIn(30_000e6);
        assertApproxEqAbs(_claim(lp), 30_000e6, ROUNDING);
        assertEq(vault.queuedShares(), 0, "everyone is paid in full and nothing is left behind");
    }

    function test_oneClaim_paysEveryRequestItsMoneyReaches() public {
        uint256 shares = vault.balanceOf(lp);
        _request(lp, shares * 7 / 10); // 210,000 USDC
        _request(lp, shares / 10);
        _request(lp, shares / 10);
        _cashComesIn(45_000e6);

        assertApproxEqAbs(_claim(lp), 245_000e6, ROUNDING, "two and a half of the three");
        assertApproxEqAbs(vault.previewRedeem(vault.queued(lp)), 25_000e6, ROUNDING, "the rest still waits");
    }

    /// One claim finishes a hundred requests at most, so that no number of them can make claiming impossible.
    function test_manyRequests_takeMoreThanOneClaim() public {
        _requestAll(late);
        uint256 part = vault.balanceOf(lp) / 150;
        for (uint256 i; i < 150; ++i) {
            _request(lp, part);
        }
        _cashComesIn(ON_CORE);

        assertApproxEqAbs(_claim(lp), WORTH * 100 / 150, ROUNDING);
        assertEq(vault.queued(lp), 50 * part);
        assertApproxEqAbs(_claim(lp), WORTH * 50 / 150, ROUNDING);
        assertEq(vault.queued(lp), 0);
    }

    /// A claim stops after a hundred requests. If those are worth nothing together it has nothing to pay and reverts, so
    /// the next one starts at the same hundred: what the LP queued behind them is locked.
    function test_requestsWorthNothing_lockTheOneBehindThem() public {
        _requestAll(lp);
        for (uint256 i; i < WithdrawQueueLib.MAX_PER_CLAIM; ++i) {
            _request(late, 1);
        }
        _requestAll(late);
        _cashComesIn(ON_CORE); // enough for both

        assertEq(_claimIfAny(late), 0);
        assertApproxEqAbs(vault.previewRedeem(vault.queued(late)), WORTH, ROUNDING, "all it owns, with no way out");
        _claim(lp);
        assertEq(_claimIfAny(late), 0, "with nobody in front of it either");
    }

    // ─── the way around the queue ─────────────────────────────────────────

    /// New cash is owed to the queue first, so the instant exits can't pass it either.
    function test_instantExit_leavesTheQueueItsPart() public {
        _requestAll(lp);
        _cashComesIn(150_000e6); // 50,000 more than the queue is owed

        assertApproxEqAbs(vault.maxWithdraw(late), 50_000e6, ROUNDING);
        uint256 shares = vault.maxRedeem(late);
        vm.prank(late);
        vault.redeem(shares, late, late);
        _requestAll(late);
        assertLe(_claimIfAny(late), ROUNDING, "nothing more, by any route");
        assertApproxEqAbs(_claim(lp), WORTH, ROUNDING);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @return worth what the shares redeem for now
    function _request(address who, uint256 shares) internal returns (uint256 worth) {
        worth = vault.previewRedeem(shares);
        vm.prank(who);
        vault.requestWithdraw(shares);
    }

    function _requestAll(address who) internal {
        uint256 shares = vault.balanceOf(who);
        uint256 before = vault.queued(who);
        _request(who, shares);
        assertEq(vault.queued(who) - before, shares, "the vault can't pay it now, so it is queued");
    }

    function _claim(address who) internal returns (uint256 paid) {
        uint256 before = usdc.balanceOf(who);
        vm.prank(who);
        vault.claimQueued();
        paid = usdc.balanceOf(who) - before;
    }

    /// @dev Like `_claim`, with 0 when there is nothing to pay.
    function _claimIfAny(address who) internal returns (uint256 paid) {
        uint256 before = usdc.balanceOf(who);
        vm.prank(who);
        try vault.claimQueued() {}
        catch (bytes memory reason) {
            assertEq(bytes4(reason), ISeiz3Vault.NothingToClaim.selector);
        }
        paid = usdc.balanceOf(who) - before;
    }

    /// @dev Value the vault already counts turns into USDC it can pay with, as in an unwind. The share price stays.
    function _cashComesIn(uint256 amount) internal {
        core.forceDexBalance(hedge, uint64(core.accountValue(hedge) - amount));
        usdc.mint(address(vault), amount);
        _post(gateway.executedNonce());
    }

    /// @dev The fewest shares that go to the queue instead of being paid at once.
    function _tooMuchForNow() internal view returns (uint256) {
        return vault.maxRedeem(lp) + 1;
    }

    function _over(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }
}
