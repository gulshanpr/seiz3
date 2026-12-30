// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";

/// @notice `HyperCoreGateway.usdcHeld`, from which the vault tells the operator's margin from the hedge's result (audit
///         finding 21): a price move changes `total` and never `cash`, and a transfer changes both by the amount sent.
contract UsdcHeldTest is Test {
    uint32 internal constant PERP_INDEX = 10_002;
    int256 internal constant MAX_USD = 1e15; // a billion USDC

    address internal relayer = makeAddr("relayer");
    HyperCoreGateway internal gateway;

    function setUp() public {
        vm.warp(1_760_000_000);
        gateway = new HyperCoreGateway(address(this), makeAddr("forwarder"), relayer, PERP_INDEX, 1);
    }

    /// The same position at two prices, long or short, with any balance.
    function testFuzz_cash_isTheSameAtAnyPrice(int64 szi, uint64 entryPx, uint64[2] memory px, uint256 usdc) public {
        szi = int64(bound(szi, -1_000_000, 1_000_000)); // up to 1,000 NVDA
        entryPx = uint64(bound(entryPx, 1, 1_000_000)); // up to 1,000 USDC
        usdc = bound(usdc, uint256(2 * MAX_USD), uint256(4 * MAX_USD)); // more than the position can lose
        for (uint256 i; i < px.length; ++i) {
            px[i] = uint64(bound(px[i], 1, 1_000_000));
            int256 pnl = int256(szi) * (int256(uint256(px[i])) - int256(uint256(entryPx)));
            _post(szi, entryPx, px[i], int256(usdc) + pnl, 0);
            (uint256 total, uint256 cash) = gateway.usdcHeld();
            assertEq(cash, usdc);
            assertEq(int256(total), int256(usdc) + pnl);
        }
    }

    /// USDC sent to the perp DEX or to the spot balance: both show it, position or not.
    function testFuzz_aTransfer_showsInBothByItsAmount(int64 szi, uint64 px, uint64 usdc, uint64 sent, bool toSpot)
        public
    {
        szi = int64(bound(szi, -1_000_000, 1_000_000));
        px = uint64(bound(px, 1, 1_000_000));
        usdc = uint64(bound(usdc, uint256(MAX_USD), uint256(2 * MAX_USD)));
        sent = uint64(bound(sent, 0, uint256(MAX_USD)));
        _post(szi, 200_000, px, int256(uint256(usdc)), 0);
        (uint256 total, uint256 cash) = gateway.usdcHeld();

        _post(szi, 200_000, px, int256(uint256(toSpot ? usdc : usdc + sent)), toSpot ? sent : 0);
        (uint256 totalAfter, uint256 cashAfter) = gateway.usdcHeld();
        assertEq(totalAfter, total + sent);
        assertEq(cashAfter, cash + sent);
    }

    /// An account under water holds nothing, rather than reverting every read of the share price.
    function test_usdcHeld_isNeverNegative() public {
        _post(0, 0, 200_000, -1, 0);
        (uint256 total, uint256 cash) = gateway.usdcHeld();
        assertEq(total, 0);
        assertEq(cash, 0);
    }

    /// Like every other read.
    function test_usdcHeld_failsClosedOnAStaleSnapshot() public {
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, 0));
        gateway.usdcHeld();

        _post(0, 0, 200_000, 1, 0);
        uint64 at = gateway.lastSnapshot().observedAt;
        vm.warp(at + gateway.maxStateAge());
        gateway.usdcHeld();
        vm.warp(at + gateway.maxStateAge() + 1);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreGateway.StaleState.selector, at));
        gateway.usdcHeld();
    }

    function _post(int64 szi, uint64 entryPx, uint64 px, int256 value, uint64 spotUsdc) internal {
        vm.warp(vm.getBlockTimestamp() + 1);
        uint64 size = uint64(szi < 0 ? -szi : szi);
        HyperCoreGateway.Snapshot memory s;
        s.observedAt = uint64(vm.getBlockTimestamp());
        s.szi = szi;
        s.entryNtl = size * entryPx;
        s.ntlPos = size * px;
        s.accountValue = int64(value);
        s.spotUsdcWei = spotUsdc * 100; // 8 decimals there
        s.oraclePx = px;
        s.markPx = px;
        s.exists = true;
        vm.prank(relayer);
        gateway.relay(s);
    }
}
