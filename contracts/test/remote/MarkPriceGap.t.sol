// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {UnwindLib} from "../../src/libs/UnwindLib.sol";
import {RemoteBase} from "./RemoteBase.sol";

/// @notice Audit leads on the mark price: HyperCore values the vault's short and fills its orders near the mark, while the
///         vault and its hook go by the oracle alone. On a thin book the two part: on 2027-01-02 testnet's xyz:NVDA had
///         its oracle at 212.87 and its mark at 251.79.
contract MarkPriceGapTest is RemoteBase {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant TESTNET_MARK_BPS = 251.79e6 * BPS / 212.87e6; // of the oracle

    address internal eve = makeAddr("eve");

    // ─── one test per lead: each fails before the fix ─────────────────────

    /// @dev Lead "the share price moves with the mark/oracle gap": a gap that opens and closes changes nothing about what
    ///      the vault owns, so nobody may leave with more because of it, and the LP who stayed may not have less.
    function test_lead_aGapThatOpensAndClosesCostsTheLpsNothing() public {
        _takeAndHedge();
        uint256[4] memory marks = [BPS + _cap(), BPS - _cap(), TESTNET_MARK_BPS, 2 * BPS - TESTNET_MARK_BPS];
        for (uint256 i; i < marks.length; ++i) {
            uint256 id = vm.snapshotState();
            _enterAndLeaveAround(marks[i]);
            vm.revertToState(id);
        }
    }

    /// @dev Lead "the hook ask ignores the mark price": stock goes out at the ask, and the buy-back HyperCore fills near
    ///      the mark never comes. Whatever a buyer does, stock and short must still match once the relayer is through.
    function test_lead_theHookSellsNothingItCannotBuyTheShortBackFor() public {
        _takeAndHedge();
        _mark(TESTNET_MARK_BPS);

        _buy(eve, 1e18);
        _relay();
        assertEq(core.szi(hedge), -_coreUnits(vault.inventory()), "short without stock");
    }

    /// @dev Lead "a liquidation does not check the mark price": with the mark under the short's limit price the vault pays
    ///      for stock that gets no short. It may refuse, but not end up with bare stock.
    function test_lead_aLiquidationWithTheMarkUnderTheLimitLeavesNoBareStock() public {
        _setPrice(CRASH_PX);
        _mark(BPS - 2 * _cap());

        vm.prank(keeper);
        try vault.liquidate(market, borrower, SEIZE) {} catch {}
        for (uint256 i; i < risk.get().maxTries; ++i) {
            _relay();
            _sync();
        }
        assertEq(core.szi(hedge), -_coreUnits(vault.inventory()), "stock without a short");
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    /// @dev How far off the oracle the vault's orders may fill.
    function _cap() internal view returns (uint256) {
        return risk.get().hedgeCapBps;
    }

    /// @dev The mark at `bps` of the oracle, and a snapshot that shows it.
    function _mark(uint256 bps) internal {
        core.setMarkPx(uint64(uint256(core.oraclePx()) * bps / BPS));
        _post(gateway.executedNonce());
    }

    /// @dev Eve comes before or during the gap and leaves during or after it, if the vault lets her.
    function _enterAndLeaveAround(uint256 markBps) internal {
        uint256 id = vm.snapshotState();
        uint256 before = _worth(lp);
        _mark(markBps);
        if (vault.maxDeposit(eve) != 0) {
            uint256 late = _deposit(eve, LP_DEPOSIT / 2);
            _mark(BPS);
            _exit(eve, late);
        }
        _mark(BPS);
        assertGe(_worth(lp) + 1, before, "came during the gap, left after it");

        vm.revertToState(id);
        uint256 early = _deposit(eve, LP_DEPOSIT / 2);
        _mark(markBps);
        _exit(eve, early);
        _mark(BPS);
        assertGe(_worth(lp) + 1, before, "came before the gap, left during it");
    }

    /// @dev `who` buys `amount` NVDAx in the vault's pool: from the hook if it sells, from the curve otherwise.
    function _buy(address who, uint256 amount) internal {
        usdc.mint(who, 1_000_000e6);
        vm.startPrank(who);
        usdc.approve(address(swapRouter), type(uint256).max);
        swapRouter.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: !nvdax0, amountSpecified: int256(amount), sqrtPriceLimitX96: UnwindLib.noLimit(!nvdax0)
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
    }
}
