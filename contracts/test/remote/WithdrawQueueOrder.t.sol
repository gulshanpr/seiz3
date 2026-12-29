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
///      owns 300,000 USDC of it, and the vault has 200,000 to pay with. The tests work every amount out from what the
///      requests are worth, so they hold for any deposit, as long as one LP owns more than the vault can pay at once.
contract WithdrawQueueOrderTest is RemoteBase {
    uint64 internal constant ON_CORE = uint64(4 * LP_DEPOSIT);
    uint256 internal constant IDLE = 2 * LP_DEPOSIT;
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
        uint256 first = _requestAll(lp);
        first -= _claim(lp);
        uint256 second = _requestAll(late);

        uint256 cash = first * 6 / 10;
        _cashComesIn(cash);
        assertLe(_claimIfAny(late), ROUNDING, "not enough for the first LP yet");

        _cashComesIn(cash);
        uint256 over = 2 * cash - first;
        assertApproxEqAbs(_claim(late), over, ROUNDING, "what is left over once the first LP is covered");
        assertApproxEqAbs(_claim(lp), first, ROUNDING, "which finds its part untouched");
        assertEq(vault.queued(lp), 0);

        _allCashComesIn();
        assertApproxEqAbs(_claim(late), second - over, ROUNDING, "then it is the late LP's turn");
    }

    /// Paying in order must not mean waiting for the LPs ahead to act: one may have lost its key, or be on USDC's
    /// blocklist.
    function test_anLpWhoNeverClaims_doesntStopTheLine() public {
        uint256 first = _requestAll(lp); // never heard of again
        uint256 second = _requestAll(late);
        _allCashComesIn();

        assertApproxEqAbs(_claim(late), second, ROUNDING);
        assertEq(vault.queued(late), 0, "paid in full");
        assertGe(usdc.balanceOf(address(vault)), first, "with the other part left where it was");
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
        uint256 first = _request(lp, (_tooMuchForNow() + vault.balanceOf(lp)) / 2);
        uint256 second = _requestAll(late);
        uint256 third = _requestAll(lp);

        assertApproxEqAbs(_claim(lp), IDLE, ROUNDING, "its first request is still first");
        _cashComesIn(first - IDLE + second);
        assertApproxEqAbs(_claim(lp), first - IDLE, ROUNDING, "the second waits behind the other LP");
        assertApproxEqAbs(_claim(late), second, ROUNDING);

        _allCashComesIn();
        assertApproxEqAbs(_claim(lp), third, ROUNDING);
        assertEq(vault.previewRedeem(vault.queuedShares()), 0, "everyone is paid in full");
    }

    function test_oneClaim_paysEveryRequestItsMoneyReaches() public {
        uint256 first = _request(lp, _tooMuchForNow());
        uint256 part = vault.balanceOf(lp) / 3;
        uint256 second = _request(lp, part);
        uint256 third = _request(lp, part);
        uint256 cash = first + second + third / 2;
        _cashComesIn(cash - IDLE);

        assertApproxEqAbs(_claim(lp), cash, ROUNDING, "two and a half of the three");
        assertApproxEqAbs(vault.previewRedeem(vault.queued(lp)), third - third / 2, ROUNDING, "the rest still waits");
    }

    /// One claim finishes a hundred requests at most, so that no number of them can make claiming impossible.
    function test_manyRequests_takeMoreThanOneClaim() public {
        _requestAll(late);
        uint256 more = WithdrawQueueLib.MAX_PER_CLAIM / 2;
        uint256 part = vault.balanceOf(lp) / (WithdrawQueueLib.MAX_PER_CLAIM + more);
        for (uint256 i; i < WithdrawQueueLib.MAX_PER_CLAIM + more; ++i) {
            _request(lp, part);
        }
        _allCashComesIn();

        uint256 due = vault.previewRedeem(WithdrawQueueLib.MAX_PER_CLAIM * part);
        assertApproxEqAbs(_claim(lp), due, ROUNDING);
        assertEq(vault.queued(lp), more * part);
        due = vault.previewRedeem(more * part);
        assertApproxEqAbs(_claim(lp), due, ROUNDING);
        assertEq(vault.queued(lp), 0);
    }

    /// A claim that finished only requests worth nothing would have nothing to pay and revert, so the next one would
    /// start at the same hundred, and what the LP queued behind them would be locked. They don't get into the queue.
    function test_requestWorthNothing_isRefused() public {
        _requestAll(lp);
        uint256 least = vault.previewWithdraw(1); // the fewest shares worth a millionth of a USDC
        uint256[3] memory worthless = [uint256(0), 1, least - 1];
        for (uint256 i; i < worthless.length; ++i) {
            vm.prank(late);
            vm.expectRevert(ISeiz3Vault.ZeroAmount.selector);
            vault.requestWithdraw(worthless[i]);
        }

        _request(late, least);
        assertEq(vault.queued(late), least);
    }

    function test_theSmallestRequests_dontLockTheOneBehindThem() public {
        _requestAll(lp);
        uint256 least = vault.previewWithdraw(1);
        for (uint256 i; i < WithdrawQueueLib.MAX_PER_CLAIM; ++i) {
            _request(late, least);
        }
        uint256 behind = _requestAll(late);
        _allCashComesIn();

        assertGe(_claim(late), WithdrawQueueLib.MAX_PER_CLAIM, "a claim that stops at the limit still pays");
        assertApproxEqAbs(_claim(late), behind, ROUNDING, "and the next one gets to the request behind them");
        assertEq(vault.queued(late), 0);
    }

    // ─── the way around the queue ─────────────────────────────────────────

    /// New cash is owed to the queue first, so the instant exits can't pass it either.
    function test_instantExit_leavesTheQueueItsPart() public {
        uint256 owed = _requestAll(lp);
        uint256 spare = ON_CORE / 8;
        _cashComesIn(owed - IDLE + spare);

        assertApproxEqAbs(vault.maxWithdraw(late), spare, ROUNDING);
        uint256 shares = vault.maxRedeem(late);
        vm.prank(late);
        vault.redeem(shares, late, late);
        _requestAll(late);
        assertLe(_claimIfAny(late), ROUNDING, "nothing more, by any route");
        assertApproxEqAbs(_claim(lp), owed, ROUNDING);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @return worth what the shares redeem for now
    function _request(address who, uint256 shares) internal returns (uint256 worth) {
        worth = vault.previewRedeem(shares);
        vm.prank(who);
        vault.requestWithdraw(shares);
    }

    /// @return worth what the shares redeem for now
    function _requestAll(address who) internal returns (uint256 worth) {
        uint256 shares = vault.balanceOf(who);
        uint256 before = vault.queued(who);
        worth = _request(who, shares);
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

    /// @dev Everything the LPs still own on HyperCore: enough to pay every one of them in full.
    function _allCashComesIn() internal {
        _cashComesIn(vault.hedgeGain());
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
