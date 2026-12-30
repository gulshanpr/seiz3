// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {Units} from "../../src/libs/Units.sol";
import {ExitPriceInvariantsTest} from "./ExitPriceInvariants.t.sol";

/// @notice The rule for the way in, next to the ones for the way out: in whatever order LPs, trades, HyperCore's price, its
///         rejections and the relayer's snapshots come, no deposit gets in while an order is on its way, and none gets in
///         ahead of a gain that is on HyperCore already.
/// @dev The runs of `ExitPriceInvariantsTest`, with orders that HyperCore rejects. Its rules hold here too.
contract DepositPriceInvariantsTest is ExitPriceInvariantsTest {
    bool internal openInFlight;
    bool internal aheadOfAGain;

    function setUp() public override {
        super.setUp();
        bytes4[] memory actions = new bytes4[](1);
        actions[0] = this.doReject.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: actions}));
    }

    /// @dev Before each deposit it looks at what the next snapshot will show. The vault calls a gap of `maxUnhedged` between
    ///      stock and short hedged, so the price move on that much is all it may miss.
    function doDeposit(uint256 who, uint256 assets) external override {
        address a = lps[who % 2];
        if (vault.maxDeposit(a) == 0) return;
        if (_inFlight()) openInFlight = true;

        uint256 before = vm.snapshotState();
        uint256 last = gateway.lastSnapshot().oraclePx;
        uint256 total = _everything();
        _post(gateway.executedNonce());
        uint256 gain = Math.saturatingSub(_everything(), total);
        vm.revertToState(before);

        uint256 move = SignedMath.abs(int256(uint256(core.oraclePx())) - int256(last)) * 10 ** SZ_DEC;
        uint256 gap = Units.fromCoreSize(risk.get().maxUnhedged, SZ_DEC);
        if (gain > Units.value(gap, move) + ROUNDING) aheadOfAGain = true;
        _deposit(a, bound(assets, 1e6, LP_DEPOSIT / 10));
    }

    /// @dev HyperCore refuses what is on its way.
    function doReject() external {
        core.setDropNext(1);
        _relay();
        core.setDropNext(0);
    }

    function invariant_noDepositWhileAnOrderIsInFlight() public view {
        assertFalse(openInFlight);
    }

    function invariant_noDepositAheadOfAGain() public view {
        assertFalse(aheadOfAGain);
    }

    /// @dev Trades' gains count as soon as they are made here, so that only HyperCore's part can change.
    function _everything() internal view returns (uint256) {
        return vault.totalAssets() + vault.lockedGain();
    }
}
