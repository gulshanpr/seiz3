// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

import {HyperCoreGateway} from "../../src/remote/HyperCoreGateway.sol";

/// @notice `HyperCoreGateway.valuation`, which prices the shares of an LP who leaves (audit finding 23): what each age and
///         content of the last snapshot is still good for. What the vault does with it is in `StaleGatewayExits.t.sol`.
contract GatewayValuationTest is Test {
    uint32 internal constant PERP_INDEX = 650_002;
    uint32 internal constant DEX = 65;

    address internal owner = makeAddr("owner");
    address internal relayer = makeAddr("relayer");
    address internal vault = makeAddr("vault");
    HyperCoreGateway internal gateway;

    function setUp() public {
        vm.warp(1_760_000_000);
        gateway = new HyperCoreGateway(owner, makeAddr("forwarder"), relayer, PERP_INDEX, DEX);
        vm.prank(owner);
        gateway.setAccount(vault);
    }

    /// While the snapshot is recent it says the same as the precompile-shaped reads. A short that lost more than its
    /// margin counts for nothing, not for less.
    function testFuzz_fresh_saysWhatTheOtherReadsSay(
        int64 value,
        uint64 spot,
        uint64 px,
        int32 szi,
        uint64 stock,
        uint256 age
    ) public {
        // so that the position's notional, alone and added to the account value, fits the snapshot's fields
        px = uint64(bound(px, 1, 2 ** 31 - 1));
        value = int64(bound(value, -(2 ** 62), 2 ** 62 - 1));
        _post(value, spot, px, szi);
        skip(bound(age, 0, gateway.maxStateAge()));

        (HyperCoreGateway.Basis basis, uint256 usdc, uint256 cash, uint64 shown) = gateway.valuation(stock);
        _assertBasis(basis, HyperCoreGateway.Basis.Fresh);
        assertEq(shown, gateway.oraclePx(PERP_INDEX));
        assertEq(shown, px);
        uint256 onDex = value > 0 ? uint64(gateway.accountMarginSummary(DEX, vault).accountValue) : 0;
        assertEq(usdc, onDex + gateway.spotBalance(vault, 0).total / 100, "USD 6 dec and spot wei 8 dec");
        (uint256 total, uint256 withoutPnl) = gateway.usdcHeld();
        assertEq(usdc, total);
        assertEq(cash, withoutPnl);
    }

    /// The short alone decides, at the last price: under 12 USDC it counts as none.
    function testFuzz_old_isUnchangedOnlyWithNothingOpen(uint64 px, int64 szi, uint64 stock, uint256 age) public {
        px = uint64(bound(px, 1, 1e12));
        szi = int64(bound(szi, -30e6 / int256(uint256(px)), 30e6 / int256(uint256(px))));
        _post(1e6, 0, px, szi);
        skip(bound(age, uint256(gateway.maxStateAge()) + 1, gateway.GONE_AFTER()));

        bool small = uint256(uint64(szi < 0 ? -szi : szi)) * px < 12e6;
        (HyperCoreGateway.Basis basis, uint256 usdc,, uint64 shown) = gateway.valuation(0);
        _assertBasis(basis, small ? HyperCoreGateway.Basis.Unchanged : HyperCoreGateway.Basis.None);
        assertEq(usdc, 1e6);
        assertEq(shown, px);

        (basis,,,) = gateway.valuation(uint64(bound(stock, 1, type(uint64).max)));
        _assertBasis(basis, HyperCoreGateway.Basis.None);
    }

    function testFuzz_gone_leavesTheStockOut(uint64 value, uint64 px, int64 szi, uint64 stock, uint256 age) public {
        value = uint64(bound(value, 0, uint64(type(int64).max)));
        _post(int64(value), 0, uint64(bound(px, 0, 1e12)), int64(bound(szi, -1e6, 0)));
        skip(bound(age, gateway.GONE_AFTER() + 1, 3650 days));

        (HyperCoreGateway.Basis basis, uint256 usdc,, uint64 shown) =
            gateway.valuation(uint64(bound(stock, 1, type(uint64).max)));
        _assertBasis(basis, HyperCoreGateway.Basis.Floor);
        assertEq(usdc, value);
        assertEq(shown, 0);
    }

    /// An order the snapshot doesn't show may have filled since.
    function test_old_isNotUnchangedWithAnOrderUnderway() public {
        _post(1e6, 0, 212_000, 0);
        vm.prank(vault);
        gateway.placeOrder(750_002, false, 210_000e5, 1000e5, false, 42);
        skip(gateway.GONE_AFTER());
        _assertBasis(_basis(0), HyperCoreGateway.Basis.None);
        skip(1);
        _assertBasis(_basis(0), HyperCoreGateway.Basis.Floor);
    }

    /// 0 means unknown, as in the precompile: stock can't be priced with it, and an open short can't be called small.
    function test_unknownPrice_pricesNothing() public {
        _post(1e6, 0, 0, 0);
        _assertBasis(_basis(1), HyperCoreGateway.Basis.None);
        _assertBasis(_basis(0), HyperCoreGateway.Basis.Fresh);

        skip(1);
        _post(1e6, 0, 0, -40_000);
        skip(uint256(gateway.maxStateAge()) + 1);
        _assertBasis(_basis(0), HyperCoreGateway.Basis.None);
    }

    function test_noSnapshotYet_pricesNothing() public view {
        _assertBasis(_basis(0), HyperCoreGateway.Basis.None);
    }

    /// The owner's limit comes first, also when it is longer than a day.
    function test_longerMaxStateAge_putsTheFloorOff() public {
        vm.prank(owner);
        gateway.setMaxStateAge(2 days);
        _post(1e6, 0, 212_000, -40_000);
        skip(2 days);
        _assertBasis(_basis(40_000), HyperCoreGateway.Basis.Fresh);
        skip(1);
        _assertBasis(_basis(40_000), HyperCoreGateway.Basis.Floor);
    }

    // ─── helpers ──────────────────────────────────────────────────────────

    function _post(int64 value, uint64 spot, uint64 px, int64 szi) internal {
        HyperCoreGateway.Snapshot memory s;
        s.observedAt = uint64(vm.getBlockTimestamp());
        s.accountValue = value;
        s.spotUsdcWei = spot;
        s.oraclePx = px;
        s.markPx = px;
        s.szi = szi;
        s.ntlPos = uint64(szi < 0 ? -szi : szi) * px;
        vm.prank(relayer);
        gateway.relay(s);
    }

    function _basis(uint64 stock) internal view returns (HyperCoreGateway.Basis basis) {
        (basis,,,) = gateway.valuation(stock);
    }

    function _assertBasis(HyperCoreGateway.Basis got, HyperCoreGateway.Basis want) internal pure {
        assertEq(uint8(got), uint8(want));
    }
}
