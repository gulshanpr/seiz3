// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

import {RiskParams} from "../RiskParams.sol";
import {UnwindLib} from "../libs/UnwindLib.sol";
import {Units} from "../libs/Units.sol";
import {Seiz3VaultRemote} from "./Seiz3VaultRemote.sol";
import {HyperCoreGateway} from "./HyperCoreGateway.sol";

/// @dev The callbacks Seiz3HookRemote's address must carry, and the only ones it implements. File-level so deploy
///      scripts and tests can mine or place the address before the hook exists.
uint160 constant SEIZ3_HOOK_FLAGS =
    Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;

/// @title Seiz3HookRemote
/// @notice The hook for Seiz3VaultRemote (Base Sepolia). Its two HyperCore reads (the oracle price and the vault's
///         short) come from the vault's HyperCoreGateway.
///         Uniswap v4 hook on the vault's NVDAx/USDC pool. Buyers of NVDAx are filled from the vault's hedged
///         inventory at the HyperCore oracle price plus a spread, off the curve (`beforeSwap` returns a delta), and
///         each fill queues the matching reduce-only buy on HyperCore through `Seiz3VaultRemote.onHookFill`. The price is
///         never less than that buy may cost. Whatever the hook doesn't fill goes to the curve at a fee set by market
///         hours: wide after the bell, tight while the stock market is open.
/// @dev Fills follow `unwindStep`'s rules: no owner pause, no hedge in flight, at most `maxUnhedged` per fill, and the
///      short at most `maxUnhedged` over the stock after it, so one that is already over the stock leaves room for less.
///      A short that is too small stops nothing: selling is the way out of stock that lost its short. No fill is worth
///      less than `MIN_FILL`, or leaves the vault a rest that is: HyperCore would reject the buy-back. A fill that needs
///      a buy-back sets the vault's pending hedge, so the next one waits for `syncHedge`. The hook only sells at its ask
///      when the pool's own price is at or above it, so a buyer never pays more than the curve's current price. It holds
///      no tokens between swaps.
///      The ask is never under the buy-back's limit price (`RiskParams.hedgeCapBps` over the oracle). HyperCore fills an
///      order at the price of whoever it meets: with a lower ask, a seller there could buy here, sell to the buy-back and
///      keep the difference. HyperCore's taker fee isn't in the ask; the vault pays it, also when it buys at the limit.
///      The ask is only as good as the snapshot it comes from: HyperCore's price is public, so whoever sees it rise
///      past the ask first buys under it. The hook stops selling once the snapshot is over `maxFillAge` old, and sells
///      once per snapshot; the spread has to cover what the price can do in that time.
contract Seiz3HookRemote is IHooks, Ownable {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using LPFeeLibrary for uint24;

    uint256 internal constant BPS = 10_000;
    uint8 internal constant PAUSE_OWNER = 4; // Seiz3VaultRemote.PAUSE_OWNER

    /// @notice The smallest fill, USDC 6 dec at the Core oracle price; a smaller purchase goes to the curve. HyperCore
    ///         rejects orders under $10, so its buy-back would never fill, and would hold up `unwindStep` all the same.
    ///         The vault's `MIN_LIQUIDATION` is the same amount for the same reason.
    uint256 public constant MIN_FILL = 12e6;

    uint160 public constant FLAGS = SEIZ3_HOOK_FLAGS;

    struct Settings {
        uint16 spreadOpenBps; // least the ask is over the Core oracle while the stock market is open (see `_ask`)
        uint16 spreadClosedBps; // the same after the bell
        uint24 feeOpen; // LP fee (pips) for curve swaps while open, and always for the vault's own sells
        uint24 feeClosed; // LP fee (pips) for everyone else's curve swaps after the bell
        bool fillsEnabled; // kill switch: false turns the hook into a plain dynamic-fee pool
    }

    IPoolManager public immutable poolManager;

    // set once by `setVault`
    Seiz3VaultRemote public vault;
    HyperCoreGateway public gateway; // the vault's: HyperCore's oracle and the vault's short
    PoolId public poolId;
    IERC20 public usdc;
    IERC20 public nvdax;
    bool public nvdaxIsCurrency0;
    uint32 public perpIndex;
    uint8 public szDecimals;

    /// @notice The oldest gateway snapshot, in seconds, the hook sells at. Keep it just over the relayer's heartbeat while
    ///         the vault holds stock (`STOCK_HEARTBEAT_MS`, 10 s by default): under it, the hook stops selling between two
    ///         snapshots. It can only be stricter than the gateway's `maxStateAge`, which every read goes by.
    uint32 public maxFillAge = 15;
    uint64 internal _soldAt; // `observedAt` of the snapshot the last fill was sold on

    Settings internal _s;

    event VaultSet(address vault, bytes32 poolId);
    event SettingsSet(Settings s);
    event MaxFillAgeSet(uint32 age);
    event InventoryFill(address indexed sender, uint256 nvdaxOut, uint256 usdcIn, uint256 ask, bool marketOpen);

    error NotPoolManager();
    error WrongPool();
    error VaultNotSet();
    error VaultAlreadySet();
    error BadVault();
    error BadSettings();
    error HookNotImplemented();

    constructor(IPoolManager poolManager_, address owner_) Ownable(owner_) {
        poolManager = poolManager_;
        Hooks.validateHookPermissions(IHooks(address(this)), permissions()); // reverts unless mined to FLAGS
        _setSettings(
            Settings({spreadOpenBps: 10, spreadClosedBps: 100, feeOpen: 3000, feeClosed: 10_000, fillsEnabled: true})
        );
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    function permissions() public pure returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeSwap = true;
        p.beforeSwapReturnDelta = true;
    }

    // ═══ admin ═════════════════════════════════════════════════════════════

    /// @notice Bind the hook to its vault, once. The vault's pool key must already name this hook with a dynamic
    ///         fee; until this runs, the pool can't be initialised or swapped.
    function setVault(Seiz3VaultRemote v) external onlyOwner {
        if (address(vault) != address(0)) revert VaultAlreadySet();
        (Currency c0, Currency c1, uint24 fee, int24 tickSpacing, IHooks hooks) = v.poolKey();
        if (address(hooks) != address(this) || !fee.isDynamicFee() || address(v.poolManager()) != address(poolManager))
        {
            revert BadVault();
        }
        PoolKey memory key = PoolKey(c0, c1, fee, tickSpacing, hooks);
        vault = v;
        gateway = v.gateway();
        poolId = key.toId();
        usdc = v.usdc();
        nvdax = v.nvdax();
        nvdaxIsCurrency0 = v.nvdaxIsCurrency0();
        perpIndex = v.perpIndex();
        szDecimals = v.szDecimals();
        emit VaultSet(address(v), PoolId.unwrap(poolId));
    }

    function setSettings(Settings calldata s) external onlyOwner {
        _setSettings(s);
    }

    /// @notice Set with the relayer's heartbeat in mind, see `maxFillAge`. 0 leaves only the snapshot's own second.
    function setMaxFillAge(uint32 age) external onlyOwner {
        maxFillAge = age;
        emit MaxFillAgeSet(age);
    }

    function settings() external view returns (Settings memory) {
        return _s;
    }

    // ═══ quote ═════════════════════════════════════════════════════════════

    /// @notice What a buyer would get from the vault right now. Nothing (`capacity` 0) while the snapshot behind `ask` is
    ///         over `maxFillAge` old; the fee still follows market hours then.
    /// @return capacity NVDAx (18 dec) the hook would sell in one fill; 0 when fills are blocked or the pool
    ///                  trades below the ask. A buyer who asks for less than `MIN_FILL` gets none of it
    /// @return ask      USDC (6 dec) per whole NVDAx the hook sells at: Core oracle × (1 + spread), or the buy-back's
    ///                  limit price if that is higher
    /// @return fee      LP fee (pips) a non-vault curve swap pays now
    /// @return open     the stock market flag the spread and fee were picked from
    function quote() public view returns (uint256 capacity, uint256 ask, uint24 fee, bool open) {
        Seiz3VaultRemote v = vault;
        if (address(v) == address(0)) revert VaultNotSet();
        RiskParams risk = v.risk();
        open = risk.marketOpen();
        Settings memory s = _s;
        fee = open ? s.feeOpen : s.feeClosed;
        RiskParams.Params memory r = risk.get();
        ask = _ask(open ? s.spreadOpenBps : s.spreadClosedBps, r.hedgeCapBps);
        if (s.fillsEnabled && _askIsRecent()) capacity = _capacity(v, r, ask);
    }

    /// @dev The Core oracle price plus the spread, but at least the limit price `Seiz3VaultRemote._sendHedge` puts on the
    ///      buy-back, rounded up to HyperCore's price grid as it is there.
    function _ask(uint16 spreadBps, uint16 hedgeCapBps) internal view returns (uint256) {
        uint8 dec = szDecimals;
        uint64 corePx = _oraclePx();
        uint256 withSpread = Math.mulDiv(Units.pxToUsdc(corePx, dec), BPS + spreadBps, BPS, Math.Rounding.Ceil);
        return Math.max(withSpread, Units.pxToUsdc(Units.offsetPx(corePx, hedgeCapBps, true, dec), dec));
    }

    /// @dev HyperCore's clock may run a little ahead of the block's (the gateway allows it): that counts as recent.
    function _askIsRecent() internal view returns (bool) {
        return block.timestamp <= uint256(gateway.lastSnapshot().observedAt) + maxFillAge;
    }

    /// @dev NVDAx the vault can sell at `ask` right now, on the Core size grid. `unwindStep`'s rules, plus the
    ///      hedge as the sale would leave it, the pool's own price and the PoolManager's USDC.
    function _capacity(Seiz3VaultRemote v, RiskParams.Params memory r, uint256 ask) internal view returns (uint256) {
        if (v.pauseFlags() & PAUSE_OWNER != 0) return 0;
        (int64 pending,,,) = v.pendingHedge();
        uint256 inv = v.inventory();
        if (pending != 0 || inv == 0) return 0;
        // Stock without a short needs no buy-back, so there `pending` doesn't hold the next fill up. A buyer who sees the
        // price rise first could take all of it before the next snapshot.
        if (gateway.lastSnapshot().observedAt == _soldAt) return 0;

        // never add to a short that is over the stock by more than the limit (same check as `unwindStep`)
        int64 gap = -int64(Units.toCoreSize(inv, szDecimals)) - gateway.position(address(v), perpIndex).szi;
        if (gap > int64(r.maxUnhedged)) return 0;

        // only sell at the ask when the curve is at or above it: the buyer never pays more than the pool's price
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        if (UnwindLib.usdcPerNvdaxAt(sqrtPriceX96, nvdaxIsCurrency0) < ask) return 0;

        // what is sold adds to a short that is already over the stock (gap > 0): sell only what keeps it in the limit
        uint64 room = gap > 0 ? r.maxUnhedged - uint64(gap) : r.maxUnhedged;
        // With the mark over the buy-back's limit price HyperCore wouldn't fill one: sell only stock that has no short.
        // Otherwise the mark is under the ask, which is never below that limit.
        if (gateway.markPx(perpIndex) > Units.offsetPx(_oraclePx(), r.hedgeCapBps, true, szDecimals)) {
            uint64 bare = gap < 0 ? uint64(-gap) : 0;
            if (bare < room) room = bare;
        }
        uint256 cap = Math.min(inv, Units.fromCoreSize(room, szDecimals));
        // the hook pays the vault out of the PoolManager's USDC before the buyer settles, so it can't take more
        // than the PoolManager holds
        cap = Math.min(cap, Math.mulDiv(usdc.balanceOf(address(poolManager)), 1e18, ask));
        return _hedgeable(cap);
    }

    /// @dev The most of `wanted` NVDAx (at most the stock) the vault can sell with buy-backs that HyperCore takes, in
    ///      whole Core size units. The sale has to be worth `MIN_FILL`. So does what is left to buy back after it: the
    ///      last buy-back closes the whole short, and if HyperCore rejects it the vault is left with a short and no stock.
    function _hedgeable(uint256 wanted) internal view returns (uint256) {
        uint8 dec = szDecimals;
        uint256 smallest = Math.ceilDiv(MIN_FILL * 10 ** dec, Units.pxToUsdc(_oraclePx(), dec)); // Core size units
        uint256 stock = Units.toCoreSize(vault.inventory(), dec);
        uint256 sold = Units.toCoreSize(wanted, dec);
        // selling part of the stock leaves the rest for later; selling all of it closes the short now, however small
        uint256 last = stock - sold;
        if (last == 0) last = SignedMath.abs(gateway.position(address(vault), perpIndex).szi);
        if (last != 0 && last < smallest) sold = Math.saturatingSub(stock, smallest);
        return sold < smallest ? 0 : Units.fromCoreSize(uint64(sold), dec);
    }

    // ═══ hooks ═════════════════════════════════════════════════════════════

    /// @dev Only the vault's own pool may use this hook. Its id covers both tokens, the dynamic fee and tick spacing.
    ///      Only the owner may create it: whoever does picks its first price, and the liquidity added next is worth
    ///      taking when that price is wrong. `sender` is the PoolManager's caller, so the owner calls it directly: a
    ///      router or a PoolSeeder in between is refused, whoever is behind it.
    function beforeInitialize(address sender, PoolKey calldata key, uint160)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        if (sender != owner()) revert OwnableUnauthorizedAccount(sender);
        if (address(vault) == address(0)) revert VaultNotSet();
        if (PoolId.unwrap(key.toId()) != PoolId.unwrap(poolId)) revert WrongPool();
        return IHooks.beforeInitialize.selector;
    }

    function beforeSwap(address sender, PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (PoolId.unwrap(key.toId()) != PoolId.unwrap(poolId)) revert WrongPool();

        uint256 capacity;
        uint256 ask;
        uint24 fee;
        bool open;
        // a failed HyperCore read (a stale gateway) must not brick the pool: fall back to a plain curve swap at the closed fee
        try this.quote() returns (uint256 c, uint256 a, uint24 f, bool o) {
            (capacity, ask, fee, open) = (c, a, f, o);
        } catch {
            fee = _s.feeClosed;
        }
        if (sender == address(vault)) fee = _s.feeOpen; // the vault's own push sells (unwindStep) pay the open fee

        // a buy of NVDAx pays the other currency in: zeroForOne when NVDAx is currency1
        BeforeSwapDelta delta = BeforeSwapDeltaLibrary.ZERO_DELTA;
        if (params.zeroForOne != nvdaxIsCurrency0 && capacity != 0 && _within(params.sqrtPriceLimitX96, ask)) {
            delta = _fill(sender, params.amountSpecified, capacity, ask, open);
        }
        return (IHooks.beforeSwap.selector, delta, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @dev Whether a buyer with this price limit pays `ask`. The PoolManager doesn't check that: it compares the limit with
    ///      the curve's price only, and not at all once a fill leaves nothing for the curve. A buyer with a lower limit gets
    ///      the curve, which is at or above the ask whenever the hook sells, so the swap reverts there.
    function _within(uint160 sqrtPriceLimitX96, uint256 ask) internal view returns (bool) {
        uint160 atAsk = UnwindLib.sqrtPriceAt(ask, nvdaxIsCurrency0);
        return nvdaxIsCurrency0 ? sqrtPriceLimitX96 >= atAsk : sqrtPriceLimitX96 <= atAsk;
    }

    /// @dev Sell up to `capacity` NVDAx at `ask` for the specified side of the swap; zero delta if that is less than
    ///      `MIN_FILL`. Whatever isn't filled here goes to the curve.
    function _fill(address sender, int256 amountSpecified, uint256 capacity, uint256 ask, bool open)
        internal
        returns (BeforeSwapDelta)
    {
        bool exactIn = amountSpecified < 0;
        uint256 nvdaxOut = exactIn
            ? Math.mulDiv(uint256(-amountSpecified), 1e18, ask)  // USDC in → NVDAx at the ask, rounded down
            : uint256(amountSpecified);
        nvdaxOut = _hedgeable(Math.min(nvdaxOut, capacity)); // whole Core units: the buy-back is exact
        if (nvdaxOut == 0) return BeforeSwapDeltaLibrary.ZERO_DELTA;
        uint256 usdcIn = Math.mulDiv(nvdaxOut, ask, 1e18, Math.Rounding.Ceil); // ≤ the exact-in amount by construction
        _soldAt = gateway.lastSnapshot().observedAt;

        // pay the vault from the PoolManager, then move the stock from the vault into it; the buyer's own
        // settlement after the swap closes both deltas
        Seiz3VaultRemote v = vault;
        poolManager.take(Currency.wrap(address(usdc)), address(v), usdcIn);
        poolManager.sync(Currency.wrap(address(nvdax)));
        v.onHookFill(nvdaxOut, usdcIn);
        poolManager.settle();
        emit InventoryFill(sender, nvdaxOut, usdcIn, ask, open);

        // positive = the hook took that currency, negative = the hook sent it (IHooks.beforeSwap)
        return exactIn
            ? toBeforeSwapDelta(int128(int256(usdcIn)), -int128(int256(nvdaxOut)))
            : toBeforeSwapDelta(-int128(int256(nvdaxOut)), int128(int256(usdcIn)));
    }

    // ─── callbacks this hook's address doesn't enable (PoolManager never calls them) ───

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function beforeAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata
    ) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function afterSwap(address, PoolKey calldata, IPoolManager.SwapParams calldata, BalanceDelta, bytes calldata)
        external
        pure
        returns (bytes4, int128)
    {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    // ═══ internals ═════════════════════════════════════════════════════════

    function _setSettings(Settings memory s) internal {
        if (s.spreadOpenBps >= BPS || s.spreadClosedBps >= BPS || !s.feeOpen.isValid() || !s.feeClosed.isValid()) {
            revert BadSettings();
        }
        _s = s;
        emit SettingsSet(s);
    }

    /// @dev The Core oracle through the gateway; 0 means unknown, as with the precompile.
    function _oraclePx() internal view returns (uint64 px) {
        px = gateway.oraclePx(perpIndex);
        if (px == 0) revert HyperCoreGateway.UnknownAsset(perpIndex);
    }
}
