// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ISeiz3Vault} from "../../src/interfaces/ISeiz3Vault.sol";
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

/// @notice Audit finding 6 (.solidity-auditor/runs/20261223-030250/full-report.md): `claimQueued` pays whoever calls it
///         out of all the free USDC and never looks at who else is waiting, so an LP who joins the queue last can leave
///         first with the USDC that earlier LPs wait for.
/// @dev Most of the vault's value sits on HyperCore here, as it does after a run of liquidations: each of the two LPs
///      owns 300,000 USDC of it, and the vault has 200,000 to pay with.
contract WithdrawQueueOrderTest is RemoteBase {
    uint64 internal constant ON_CORE = 400_000e6;
    uint256 internal constant IDLE = 2 * LP_DEPOSIT;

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

    function test_lateLp_takesTheUsdcAnEarlierLpWaitsFor() public {
        uint256 shares = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(shares);
        assertEq(vault.queued(lp), shares, "the vault can't pay all of it, so the LP is in the queue");
        assertEq(vault.instantLiquidity(), 0, "and everything the vault has is owed to it");
        _wait(1 days);

        jumper.run();

        assertApproxEqAbs(usdc.balanceOf(late), IDLE, 1, "an LP who queued a day later takes all of it in one call");
        vm.prank(lp);
        vm.expectRevert(ISeiz3Vault.NothingToClaim.selector);
        vault.claimQueued();
    }

    /// The same without a contract: cash comes back from HyperCore or an unwind, and the late LP claims it first.
    function test_lateLp_takesTheNextCashToo() public {
        _request(lp);
        _claim(lp);
        assertApproxEqAbs(usdc.balanceOf(lp), IDLE, 1, "paid in part; 100,000 USDC to go");
        _request(late);

        _cashComesIn(100_000e6);
        _claim(late);

        assertApproxEqAbs(usdc.balanceOf(late), 100_000e6, 1, "what the first LP was still waiting for");
        assertGt(vault.queued(lp), 0, "who is still waiting");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _request(address who) internal {
        uint256 shares = vault.balanceOf(who);
        vm.prank(who);
        vault.requestWithdraw(shares);
    }

    function _claim(address who) internal returns (uint256 paid) {
        uint256 before = usdc.balanceOf(who);
        vm.prank(who);
        vault.claimQueued();
        paid = usdc.balanceOf(who) - before;
    }

    /// @dev Value the vault already counts turns into USDC it can pay with, as in an unwind. The share price stays.
    function _cashComesIn(uint256 amount) internal {
        core.forceDexBalance(hedge, uint64(core.accountValue(hedge) - amount));
        usdc.mint(address(vault), amount);
        _post(gateway.executedNonce());
    }
}
