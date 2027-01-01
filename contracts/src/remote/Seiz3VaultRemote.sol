// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IMorpho, MarketParams, Id} from "@morpho-blue/interfaces/IMorpho.sol";
import {IMorphoLiquidateCallback} from "@morpho-blue/interfaces/IMorphoCallbacks.sol";
import {IOracle} from "@morpho-blue/interfaces/IOracle.sol";
import {MarketParamsLib} from "@morpho-blue/libraries/MarketParamsLib.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {ISeiz3Vault} from "../interfaces/ISeiz3Vault.sol";
import {RiskParams} from "../RiskParams.sol";
import {HedgeLib} from "../libs/HedgeLib.sol";
import {UnwindLib} from "../libs/UnwindLib.sol";
import {Units} from "../libs/Units.sol";
import {VestingLib} from "../libs/VestingLib.sol";
import {WithdrawQueueLib} from "../libs/WithdrawQueueLib.sol";
import {HyperCoreGateway} from "./HyperCoreGateway.sol";

/// @title Seiz3VaultRemote
/// @notice ERC-4626 USDC vault on an EVM chain without HyperCore (Base Sepolia) that buys seized stock collateral
///         from Morpho, shorts the same stock on HyperCore (xyz:NVDA) and unwinds into Uniswap v4 while closing the
///         short. Every door into HyperCore goes through `HyperCoreGateway`: orders are queued there for the relayer,
///         which places them from the hedge account, and reads come from the gateway's last attested snapshot of
///         that account.
/// @dev Implements the full ISeiz3Vault interface. What follows from the chain:
///        - the short is placed by the relayer a few seconds after `liquidate`, not in the same transaction, and
///          `syncHedge` waits for the gateway to acknowledge the order (`settled`) before it reads the result;
///        - there is no USDC bridge to HyperCore from here: the operator funds the hedge account on HyperCore, and the
///          vault has no function that moves margin;
///        - `activateCore` only starts counting the hedge account, once the gateway shows its margin;
///        - the margin there is the operator's (`coreMargin`), never the LPs'. What the hedge earns or loses on top is
///          theirs, and since it can't be bridged back either, the operator pays a gain here (`payHedgeGain`).
contract Seiz3VaultRemote is
    ERC4626,
    Ownable,
    ReentrancyGuardTransient,
    ISeiz3Vault,
    IMorphoLiquidateCallback,
    IUnlockCallback
{
    using SafeERC20 for IERC20;
    using MarketParamsLib for MarketParams;
    using VestingLib for VestingLib.Schedule;
    using WithdrawQueueLib for WithdrawQueueLib.Queue;

    // ─── pause flags ──────────────────────────────────────────────────────
    uint8 public constant PAUSE_HEDGE = 1; // no hedge after maxTries, or no margin for one; cleared by a matching sync
    uint8 public constant PAUSE_MARGIN = 2; // perp margin below buffer; cleared by a sync once topped up
    uint8 public constant PAUSE_OWNER = 4; // emergency stop; only `unpause` clears it
    uint8 public constant PAUSE_FUNDING = 8; // the operator is moving margin (`startMarginMove`); ends with `unpause`

    uint256 internal constant BPS = 10_000;

    /// @dev The most HyperCore takes from an IOC order on a builder-deployed perp, rounded up: 0.045%, times 6 at the
    ///      highest deployer share.
    uint256 internal constant MAX_TAKER_FEE_BPS = 30;

    /// @notice How long a gain takes to reach the share price. Long enough to unwind the largest default liquidation
    ///         first (50,000 USDC, 2 NVDA every 5 minutes after hours: about 10 hours).
    uint256 public constant GAIN_VESTING = 1 days;

    /// @notice The smallest liquidation the vault takes, USDC 6 dec at the Core oracle price. HyperCore rejects orders
    ///         under $10, so a smaller one could not be hedged; the rest is room for the price to move on the way there.
    uint256 public constant MIN_LIQUIDATION = 12e6;

    // ─── immutable wiring ─────────────────────────────────────────────────
    IERC20 public immutable usdc; // 6 dec
    IERC20 public immutable nvdax; // 18 dec
    IMorpho public immutable morpho;
    IPoolManager public immutable poolManager;
    HyperCoreGateway public immutable gateway; // HyperCore's precompiles + CoreWriter on this chain
    address public immutable coreDepositWallet; // ISeiz3Vault's USDC entry to Core; here the gateway
    uint32 public immutable perpAsset; // order id: 100000 + perpDexIndex*10000 + indexInMeta
    uint32 public immutable perpIndex; // read id: perpDexIndex*10000 + indexInMeta
    uint32 public immutable perpDexIndex;
    uint8 public immutable szDecimals;
    bool public immutable nvdaxIsCurrency0;

    PoolKey public poolKey;
    RiskParams public risk;

    // ─── position state ───────────────────────────────────────────────────
    uint256 public inventory; // NVDAx held as hedged inventory, 18 dec
    int64 public confirmedShort; // last szi read through the gateway (negative = short)
    Pending public pendingHedge; // last order sent but not yet seen, or a run of liquidations' shorts added up
    bytes32 public hedgeId; // current hedge cycle; cloid = keccak(hedgeId, tries), never used twice
    uint256 public hedgeNonce;
    uint256 public marginFloat; // USDC (6 dec) on the xyz perp account, refreshed on sync
    uint8 public pauseFlags;
    uint64 public lastUnwindAt; // last `unwindStep`; a hook fill doesn't count
    bool public coreFunded; // set by `activateCore`; until then the hedge account's USDC isn't counted
    uint256 public coreMargin; // USDC (6 dec) on HyperCore that is the operator's, not the LPs'
    uint256 public cashBefore; // the hedge account's cash (`usdcHeld`) when the last margin move started
    uint256 public cashAfter; // what the gateway has to show for that move to end
    mapping(Id => bool) public marketAllowed;

    // ─── LP state ─────────────────────────────────────────────────────────
    uint256 public queuedShares; // shares waiting in the withdrawal queue (held by the vault itself)
    mapping(address => uint256) public queued;
    WithdrawQueueLib.Queue internal _queue; // each request's place in line
    VestingLib.Schedule internal _gains; // earned on liquidations and sales, not yet in the share price

    // ─── callback guards (transient storage) ──────────────────────────────
    bool transient inLiquidation;
    bool transient inUnwind;

    struct Wiring {
        IERC20 usdc;
        IERC20 nvdax;
        IMorpho morpho;
        IPoolManager poolManager;
        PoolKey poolKey;
        RiskParams risk;
        HyperCoreGateway gateway;
        uint32 perpAsset;
        uint32 perpDexIndex;
        uint8 szDecimals; // from Hyperliquid's info API (`meta`) in the deploy script
    }

    constructor(address owner_, Wiring memory w) ERC20("Seiz3 Vault USDC", "abUSDC") ERC4626(w.usdc) Ownable(owner_) {
        address c0 = Currency.unwrap(w.poolKey.currency0);
        address c1 = Currency.unwrap(w.poolKey.currency1);
        bool nvdax0 = c0 == address(w.nvdax) && c1 == address(w.usdc);
        uint32 index = HedgeLib.perpIndexOf(w.perpAsset);
        if (
            IERC20Metadata(address(w.usdc)).decimals() != Units.USDC_DECIMALS
                || IERC20Metadata(address(w.nvdax)).decimals() != Units.NVDAX_DECIMALS
                || (!nvdax0 && !(c0 == address(w.usdc) && c1 == address(w.nvdax)))
                || w.szDecimals > Units.PERP_PX_DECIMALS || address(w.risk) == address(0)
                || address(w.gateway) == address(0) || w.gateway.perpIndex() != index
                || w.gateway.perpDexIndex() != w.perpDexIndex
                || (w.perpAsset >= HedgeLib.HIP3_ASSET_OFFSET && index / 10_000 != w.perpDexIndex)
        ) revert BadWiring();

        usdc = w.usdc;
        nvdax = w.nvdax;
        morpho = w.morpho;
        poolManager = w.poolManager;
        gateway = w.gateway;
        coreDepositWallet = address(w.gateway);
        poolKey = w.poolKey;
        risk = w.risk;
        perpAsset = w.perpAsset;
        perpIndex = index;
        perpDexIndex = w.perpDexIndex;
        szDecimals = w.szDecimals;
        nvdaxIsCurrency0 = nvdax0;
    }

    function _decimalsOffset() internal pure override returns (uint8) {
        return 6; // first-depositor inflation protection
    }

    // ═══ LP accounting ═════════════════════════════════════════════════════

    /// @notice idle USDC + inventory × Core oraclePx + what the hedge has earned or lost on HyperCore, less the gains
    ///         still vesting (`lockedGain`). The operator's margin is left out: LPs were never owed it.
    ///         With a stale snapshot it reverts only while that leaves the value of something open unknown, so with nothing
    ///         open LPs can always leave. Once the relayer has been gone for a day the stock counts for nothing, so they
    ///         can leave then too (`HyperCoreGateway.valuation`).
    function totalAssets() public view override returns (uint256) {
        (uint256 total, uint256 cash, uint64 px) = _known();
        return Math.saturatingSub(_holdings(_counted(total, cash), px), coreMargin + lockedGain());
    }

    /// @dev Everything on both chains, the operator's margin included.
    function _holdings(uint256 core, uint64 px) internal view returns (uint256) {
        return usdc.balanceOf(address(this)) + core + Units.value(inventory, _corePxUsdc(px));
    }

    /// @dev What the gateway can still tell of the hedge account, with and without the open short's result, and of the
    ///      stock's price. Until `activateCore` there is no stock, and the account isn't counted: nothing to ask.
    function _onCore() internal view returns (HyperCoreGateway.Basis basis, uint256 total, uint256 cash, uint64 px) {
        if (!coreFunded) return (HyperCoreGateway.Basis.Fresh, 0, 0, 0);
        return gateway.valuation(_stock());
    }

    /// @dev The same, reverting where there is no price to be had.
    function _known() internal view returns (uint256 total, uint256 cash, uint64 px) {
        HyperCoreGateway.Basis basis;
        (basis, total, cash, px) = _onCore();
        if (basis == HyperCoreGateway.Basis.None) _oraclePx(); // reverts, and says why
    }

    /// @dev The account as the share price counts it. While the operator moves margin, its cash counts as it was before, so
    ///      the transfer doesn't show, whenever it arrives. The open short's result still counts: the stock's does too.
    function _counted(uint256 total, uint256 cash) internal view returns (uint256) {
        return pauseFlags & PAUSE_FUNDING == 0 ? total : Math.saturatingSub(total + cashBefore, cash);
    }

    /// @dev What the account holds right now, for booking margin. Reverts on a stale snapshot, also with nothing open.
    function _usdcHeld() internal view returns (uint256 total, uint256 cash) {
        HyperCoreGateway.Basis basis;
        (basis, total, cash,) = _onCore();
        if (basis != HyperCoreGateway.Basis.Fresh) _oraclePx();
    }

    /// @notice USDC the hedge has earned on HyperCore. It is the LPs' and in the share price, but the vault can't pay
    ///         it out before the operator brings it here (`payHedgeGain`).
    function hedgeGain() public view returns (uint256) {
        (uint256 total, uint256 cash,) = _known();
        return Math.saturatingSub(_counted(total, cash), coreMargin);
    }

    /// @notice What the vault has earned on liquidations and sales but doesn't count in `totalAssets` yet. It vests over
    ///         `GAIN_VESTING`: counted at once, a caller could deposit, liquidate or make the vault sell, and redeem in
    ///         one transaction and leave with the gain. An LP who exits early leaves its part to the LPs who stay.
    function lockedGain() public view returns (uint256) {
        return _gains.locked();
    }

    /// @notice USDC the hedge account holds on HyperCore, the operator's margin included: account value on the xyz DEX
    ///         (already includes the short's uPnL) plus any spot USDC. Zero until `activateCore`, which also keeps the
    ///         seed deposit free of gateway reads (nothing has been observed yet when the deploy script runs). As old
    ///         as `totalAssets` allows: margin is booked by `_usdcHeld`.
    function coreUsdc() public view returns (uint256 total) {
        (total,,) = _known();
    }

    /// @notice Always 0: nothing moves to HyperCore from this chain (kept for ISeiz3Vault).
    function inTransit() public pure returns (uint256) {
        return 0;
    }

    function maxDeposit(address receiver) public view override returns (uint256) {
        return _depositsClosed() ? 0 : super.maxDeposit(receiver);
    }

    function maxMint(address receiver) public view override returns (uint256) {
        return _depositsClosed() ? 0 : super.maxMint(receiver);
    }

    /// @dev Closed under a pause, and while more gains are locked than the share price counts: after a near-total
    ///      loss a newcomer would get almost every share for next to nothing, and with them what is still vesting, which
    ///      is then most of what the LPs have left. It opens again by itself as the gains vest, within a day.
    ///      Closed too if the hedge has lost more than the LPs have: a deposit would only fill that hole.
    ///      A stale snapshot can't price a deposit; that closes them too, since `maxDeposit` must not revert. Nor can one
    ///      with the mark far off the oracle (`Basis.Apart`): the short counts for less then, until the gap closes.
    ///      Closed while an order is in flight: until it fills, stock and short don't match, so a price move since the last
    ///      snapshot is a gain that somebody who saw it on HyperCore would share without having risked anything.
    function _depositsClosed() internal view returns (bool) {
        if (pauseFlags != 0 || pendingHedge.delta != 0) return true;
        // as the account is: during a margin move the vault is paused
        (HyperCoreGateway.Basis basis, uint256 core,, uint64 px) = _onCore();
        return basis != HyperCoreGateway.Basis.Fresh || _holdings(core, px) < coreMargin + 2 * lockedGain();
    }

    /// @notice Instant withdrawals are capped at idle USDC minus the margin reserve and what queued LPs are owed. 0 while
    ///         a stale snapshot leaves the shares without a price: these two must not revert (ERC-4626).
    function maxWithdraw(address holder) public view override returns (uint256) {
        uint256 shares = maxRedeem(holder);
        return shares == 0 ? 0 : previewRedeem(shares);
    }

    function maxRedeem(address holder) public view override returns (uint256) {
        (HyperCoreGateway.Basis basis,,,) = _onCore();
        if (basis == HyperCoreGateway.Basis.None) return 0;
        return Math.min(super.maxRedeem(holder), _convertToShares(instantLiquidity(), Math.Rounding.Floor));
    }

    /// @notice USDC available to instant withdrawals right now. Queued LPs are paid first.
    ///         0 while something is open: the share price is as old as the gateway's last snapshot, and HyperCore is
    ///         public, so an LP could leave ahead of a loss at the cost of the others. Such exits go through the queue.
    function instantLiquidity() public view returns (uint256) {
        return _exposed() ? 0 : Math.saturatingSub(_freeIdle(), _owedToQueue());
    }

    /// @notice Redeem now if nothing is open and idle USDC covers it; otherwise lock the shares in the queue, where
    ///         `claimQueued` pays them at the share price of now or a lower one. Queued shares stay in `totalSupply`:
    ///         they still share losses, and give up what they gain from here on.
    function requestWithdraw(uint256 shares) external nonReentrant {
        if (previewRedeem(shares) == 0) revert ZeroAmount(); // a hundred of these would block the LP's later claims
        if (shares > balanceOf(msg.sender)) revert ExceedsBalance();

        if (shares <= maxRedeem(msg.sender)) {
            _withdraw(msg.sender, msg.sender, msg.sender, previewRedeem(shares), shares);
            return;
        }
        _transfer(msg.sender, address(this), shares);
        queued[msg.sender] += shares;
        queuedShares += shares;
        _queue.join(msg.sender, shares, previewRedeem(WithdrawQueueLib.PRICE_UNIT), gateway);
        emit WithdrawQueued(msg.sender, shares);
    }

    /// @notice Pay out as much of the caller's queue as free idle USDC allows once everyone who asked earlier is
    ///         covered, at the share price of each request or the current one, whichever is lower. While something is
    ///         open, a request waits for a snapshot from after it (a heartbeat of the relayer, as a rule).
    /// @dev What the shares gained in the queue is left to the LPs who stay. It vests like every other gain, so a claim
    ///      doesn't move the share price.
    function claimQueued() external nonReentrant {
        // the most shares that redeem for no more than the free USDC: one more would be worth over it
        uint256 funded = _convertToShares(_freeIdle() + 1, Math.Rounding.Ceil) - 1;
        (uint256 shares, uint256 assets) = _queue.claim(
            msg.sender,
            queuedShares,
            funded,
            previewRedeem(WithdrawQueueLib.PRICE_UNIT),
            _exposed() ? gateway : HyperCoreGateway(address(0)) // with nothing open, no snapshot can lower the price
        );
        if (assets == 0) revert NothingToClaim();

        _bookTrade(previewRedeem(shares), assets);
        queued[msg.sender] -= shares;
        queuedShares -= shares;
        _burn(address(this), shares);
        usdc.safeTransfer(msg.sender, assets);
        emit Withdraw(msg.sender, msg.sender, msg.sender, assets, shares);
        emit WithdrawClaimed(msg.sender, shares, assets);
    }

    // ═══ liquidation ═══════════════════════════════════════════════════════

    /// @notice Buy `seized` NVDAx from an unhealthy Morpho borrower and queue the matching short on HyperCore.
    ///         Every check that can fail runs before Morpho is touched.
    function liquidate(MarketParams calldata params, address borrower, uint256 seized) external nonReentrant {
        MarketParams memory mp = params;
        (uint64 sz, uint64 corePx) = _preLiquidate(mp, seized);

        bytes32 id = _newHedgeId();
        inLiquidation = true;
        (, uint256 repaid) = morpho.liquidate(mp, borrower, seized, 0, abi.encode(id, seized, corePx));
        inLiquidation = false;

        emit LiquidationTaken(id, borrower, seized, repaid, -int64(sz), HedgeLib.makeCloid(id, 1));
    }

    /// @notice Morpho has already sent the collateral; it pulls `repaidAssets` USDC once this returns.
    function onMorphoLiquidate(uint256 repaidAssets, bytes calldata data) external {
        if (msg.sender != address(morpho)) revert NotMorpho();
        if (!inLiquidation) revert NotInLiquidation();
        inLiquidation = false; // one callback per liquidation

        (bytes32 id, uint256 seized, uint64 corePx) = abi.decode(data, (bytes32, uint256, uint64));
        RiskParams.Params memory r = risk.get();

        // Morpho's bonus comes from LLTV; this floor only guards against a mispriced market.
        uint256 seizedValue = Units.value(seized, _corePxUsdc(corePx));
        if (repaidAssets * BPS > seizedValue * (BPS - r.minDiscountBps)) revert DiscountTooLow();
        // LPs who asked for their USDC before this come first. Priced before the stock is booked: until Morpho takes the
        // USDC for it, both would count, and the queue would seem to be owed more than it is.
        if (usdc.balanceOf(address(this)) < repaidAssets + r.withdrawReserve + _owedToQueue()) revert ExceedsIdle();

        inventory += seized;
        _bookTrade(seizedValue, repaidAssets);

        hedgeId = id;
        int64 inFlight = pendingHedge.delta;
        _sendHedge(-int64(Units.toCoreSize(seized, szDecimals)), corePx, 1, r);
        if (inFlight < 0) pendingHedge.delta += inFlight; // `_preLiquidate` let it join the shorts already on their way

        usdc.forceApprove(address(morpho), repaidAssets);
    }

    // ═══ hedge ═════════════════════════════════════════════════════════════

    /// @notice The vault's only way to learn what HyperCore did. Aims at `−inventory`, so a dropped
    ///         liquidation order, a dropped unwind order and a double fill all heal the same way.
    /// @dev With orders in flight it waits for the gateway to acknowledge every one (`settled`): the snapshot it then
    ///      reads was taken after HyperCore saw them.
    ///      It never asks for a short the hedge account can't open: HyperCore would reject it, and every sale would wait
    ///      for that order. The vault stays paused with nothing in flight, until a sync finds the margin.
    function syncHedge() external nonReentrant {
        Pending memory p = pendingHedge;
        RiskParams.Params memory r = risk.get();
        if (p.delta != 0) {
            if (block.number <= p.sentBlock) revert SameBlock();
            if (block.timestamp < uint256(p.sentAt) + r.orderDelaySec || !gateway.settled()) revert TooEarly();
        }

        int64 actual = _shortOnCore();
        confirmedShort = actual;
        int64 target = _target();
        int64 gap = target - actual; // < 0: need more short, > 0: over-short
        uint64 corePx = _oraclePx();
        bool hedged = _isHedged(target, gap, corePx, r);

        int64 short = _shortToCarry(actual, r);
        bool carried = _checkMargin(short, corePx, r);
        bool refused = !carried && short != actual; // more short than the account can open

        if (hedged) {
            if (p.delta != 0) emit HedgeConfirmed(actual, target);
            _clearPause(PAUSE_HEDGE);
        } else if (refused || p.tries >= r.maxTries) {
            _setPause(PAUSE_HEDGE);
            emit HedgeStuck(gap);
        }
        if (hedged || refused) {
            delete pendingHedge;
            return;
        }

        // At 0 nothing was in flight: this is drift (e.g. Core liquidated the short), so a new hedge cycle starts. At its
        // maximum the count stays, so that liquidations keep waiting for this order, and each retry takes its id from a
        // new cycle: the relayer never places an id twice.
        uint8 tries = p.tries;
        if (tries == 0 || tries == type(uint8).max) hedgeId = _newHedgeId();
        unchecked {
            if (tries != type(uint8).max) ++tries;
        }
        _sendHedge(gap, corePx, tries, r);
    }

    // ═══ unwind ════════════════════════════════════════════════════════════

    /// @notice Sell one chunk of NVDAx into v4 and queue a reduce-only buy of the short it no longer needs, if any.
    /// @dev Until that buy lands, the short is over the stock by the chunk plus whatever HyperCore left unfilled of
    ///      earlier buys. The chunk is sized to keep the two together within `maxUnhedged`. If that leaves nothing to
    ///      sell, the step only buys the short back: `syncHedge` calls such a gap hedged and would leave it.
    ///      The swap's price limit caps impact at `maxImpactBps`; `minOut` is measured against the Core oracle, the price
    ///      the short is bought back at. It is rounded down as the pool's payout is, or some dust could never be sold.
    function unwindStep() external nonReentrant {
        if (pauseFlags & PAUSE_OWNER != 0) revert VaultPaused();
        if (pendingHedge.delta != 0) revert HedgePending();
        uint256 inv = inventory;
        if (inv == 0) revert NoInventory();
        RiskParams.Params memory r = risk.get();
        if (block.timestamp < uint256(lastUnwindAt) + risk.cooldown()) revert Cooldown();
        lastUnwindAt = uint64(block.timestamp);

        uint64 corePx = _oraclePx();
        (int64 actual, uint256 chunk) = _saleLimit(inv, r);
        if (chunk == 0) {
            _buyBack(actual, corePx, r); // on HyperCore: the pool's price doesn't matter
            return;
        }

        uint256 pxUsdc = _corePxUsdc(corePx);
        (uint160 sqrtPriceX96, uint256 poolPx) = UnwindLib.poolPrice(poolManager, poolKey, nvdaxIsCurrency0);
        if (Units.diffBps(poolPx, pxUsdc) > r.oracleBandBps) revert OracleBand();

        uint160 limit = UnwindLib.impactLimit(sqrtPriceX96, r.maxImpactBps, nvdaxIsCurrency0);
        inUnwind = true;
        (uint256 sold, uint256 usdcOut) = abi.decode(poolManager.unlock(abi.encode(chunk, limit)), (uint256, uint256));
        inUnwind = false;
        if (sold == 0) revert NothingSold();
        if (usdcOut < Units.value(sold, pxUsdc) * (BPS - r.maxSlippageBps) / BPS) revert Slippage();

        _afterSale(inv, sold, usdcOut, actual, corePx, r);
        emit Unwound(sold, usdcOut);
    }

    /// @notice The pool's hook sold `sold` NVDAx to a buyer at its ask (`Seiz3HookRemote.beforeSwap`) and has paid
    ///         `usdcIn` USDC to the vault. Send the stock to the PoolManager and queue the matching reduce-only buy.
    /// @dev The same rules as `unwindStep` except the cooldown, and the short must be at most `maxUnhedged` over the stock
    ///      once this sale is out. The hook checks them first; they are re-checked here because the stock is ours.
    ///      Only the hook named in `poolKey` may call it, and only at or above the Core oracle price.
    ///      The cooldown paces the vault's own sells into the pool. A fill neither waits for it nor restarts it: if it
    ///      did, a buyer of one size unit every few minutes would keep `unwindStep` from ever running.
    function onHookFill(uint256 sold, uint256 usdcIn) external nonReentrant {
        if (msg.sender != address(poolKey.hooks)) revert NotHook();
        if (pauseFlags & PAUSE_OWNER != 0) revert VaultPaused();
        if (pendingHedge.delta != 0) revert HedgePending();
        uint256 inv = inventory;
        RiskParams.Params memory r = risk.get();
        if (sold == 0 || sold > inv || sold > Units.fromCoreSize(r.maxUnhedged, szDecimals)) revert OverCap();

        // the short may be over the stock already, and what is sold adds to that: sell no more than there is room for
        (int64 actual, uint256 most) = _saleLimit(inv, r);
        if (sold > most) revert HedgeDrift();
        uint64 corePx = _oraclePx();
        if (usdcIn < Units.value(sold, _corePxUsdc(corePx))) revert Slippage();

        nvdax.safeTransfer(address(poolManager), sold);
        _afterSale(inv, sold, usdcIn, actual, corePx, r);
        emit Unwound(sold, usdcIn);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        if (!inUnwind) revert NotInUnwind();
        (uint256 amountIn, uint160 limit) = abi.decode(data, (uint256, uint160));
        (uint256 sold, uint256 out) = UnwindLib.swapExactIn(poolManager, poolKey, nvdaxIsCurrency0, amountIn, limit);
        return abi.encode(sold, out);
    }

    // ═══ views ═════════════════════════════════════════════════════════════

    function paused() external view returns (bool) {
        return pauseFlags != 0;
    }

    function hedgeState() external view returns (HedgeState) {
        if (pauseFlags != 0) return HedgeState.Paused;
        Pending memory p = pendingHedge;
        if (p.delta == 0) return HedgeState.Idle;
        return p.tries > 1 ? HedgeState.Retrying : HedgeState.Pending;
    }

    /// @notice True when the keeper's `syncHedge` would not revert on timing: the order delay has passed and the
    ///         gateway has acknowledged the order.
    function canSync() external view returns (bool) {
        Pending memory p = pendingHedge;
        return p.delta != 0 && block.number > p.sentBlock
            && block.timestamp >= uint256(p.sentAt) + risk.get().orderDelaySec && gateway.settled();
    }

    /// @notice Margin with which the vault takes one max-size liquidation on top of the target short.
    function marginTarget() public view returns (uint256) {
        RiskParams.Params memory r = risk.get();
        uint256 targetNotional = inventory == 0 ? 0 : Units.value(inventory, _corePxUsdc(_oraclePx()));
        return _entryMargin(targetNotional + r.maxLiquidation, r);
    }

    /// @notice USDC missing from the hedge account (funded on HyperCore) for a `syncHedge` now not to pause the vault.
    ///         0 means that a sync clears `PAUSE_MARGIN`. Reverts if the gateway's snapshot is stale.
    function marginShortfall() external view returns (uint256) {
        RiskParams.Params memory r = risk.get();
        uint256 notional = _shortNotional(_shortToCarry(_shortOnCore(), r), _corePxUsdc(_oraclePx()));
        return Math.saturatingSub(_requiredMargin(notional, r), _dexAccountValue());
    }

    // ═══ admin ═════════════════════════════════════════════════════════════

    function setRisk(RiskParams r) external onlyOwner {
        if (address(r) == address(0)) revert BadWiring();
        risk = r;
        emit RiskSet(address(r));
    }

    /// @notice Only allow-listed markets can be liquidated: anyone can create a Morpho market with any oracle.
    function setMarketAllowed(MarketParams calldata params, bool allowed) external onlyOwner {
        if (params.loanToken != address(usdc) || params.collateralToken != address(nvdax)) revert BadMarket();
        MarketParams memory mp = params;
        Id id = mp.id();
        marketAllowed[id] = allowed;
        emit MarketAllowed(Id.unwrap(id), allowed);
    }

    /// @notice Start counting the hedge account, once the gateway shows the margin put there (fund it on HyperCore first).
    ///         All it holds now is the operator's margin, so the share price doesn't move; from here on it follows the
    ///         hedge's result. Calling it again does nothing.
    /// @dev The gateway shows the account as it was up to `maxStateAge` ago. Margin sent after that would be missing from
    ///      `coreMargin` and raise the share price with the next snapshot, for anyone who deposits in between to share.
    ///      Margin taken out after that would still be in `coreMargin`, and the LPs would pay for it.
    ///      Reverts while a position is open in the account, an earlier vault's for example: this one has no stock against
    ///      it, and the LPs would carry what it earns or loses. `syncHedge`, which anyone may call, closes a short. One too
    ///      small for HyperCore to close doesn't count.
    /// @param margin USDC (6 dec) the hedge account holds on HyperCore: all of it, not just the last transfer. Reverts
    ///        until the gateway shows just that, no less and no more, and on 0.
    function activateCore(uint256 margin) external onlyOwner nonReentrant {
        if (coreFunded) return;
        if (!gateway.coreUserExists(address(this))) revert CoreAccountMissing();
        coreFunded = true;
        (coreMargin,) = _usdcHeld();
        if (margin == 0 || coreMargin != margin) revert LowMargin();
        if (_shortNotional(_shortOnCore(), _corePxUsdc(_oraclePx())) >= MIN_LIQUIDATION) revert HedgeDrift();
        emit MarginMoved(coreMargin, true);
    }

    /// @notice Call before sending margin to the hedge account on HyperCore or taking some out. It pauses the vault and
    ///         keeps the transfer out of the share price. Once the gateway shows it, `unpause` books it as the operator's.
    ///         Exits stay open, at a share price that follows the stock and its short as always.
    /// @dev Call it again during a move to correct the amount, with 0 if nothing was moved in the end.
    /// @param amount USDC (6 dec) that is sent or taken out. The operator can't take out more than its own: the hedge's
    ///        gain has to be paid first (`payHedgeGain`).
    /// @param toCore true to send margin, false to take some out
    function startMarginMove(uint256 amount, bool toCore) external onlyOwner {
        if (!coreFunded) revert CoreAccountMissing();
        if (!toCore && amount > coreMargin) revert ExceedsCore();
        if (pauseFlags & PAUSE_FUNDING == 0) (, cashBefore) = _usdcHeld();
        cashAfter = toCore ? cashBefore + amount : cashBefore - amount;
        _setPause(PAUSE_OWNER | PAUSE_FUNDING);
    }

    /// @notice Pay the LPs up to `amount` of `hedgeGain` in USDC here. The operator takes over as much on HyperCore in
    ///         return, so the share price doesn't move, but the vault can now pay it. Best done once the vault is flat:
    ///         a gain can still turn, and there is no way back.
    function payHedgeGain(uint256 amount) external onlyOwner nonReentrant {
        amount = Math.min(amount, hedgeGain());
        if (amount == 0) revert ZeroAmount();
        coreMargin += amount;
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        emit HedgeGainPaid(amount);
    }

    function pause() external onlyOwner {
        _setPause(PAUSE_OWNER);
    }

    /// @notice Manual override: clears every flag. A sync re-pauses if the hedge or margin is still bad.
    ///         After `startMarginMove` it books the margin that moved, and reverts until the gateway shows just that.
    /// @dev Unpaused on a snapshot from before the transfer, the next one would bring in a top-up as the hedge's gain, for
    ///      anyone who deposits in between to share, or charge the LPs for margin taken out.
    ///      A fill, a fee or funding during the move changes the cash too. That is the operator's: it corrects the amount.
    function unpause() external onlyOwner {
        if (pauseFlags & PAUSE_FUNDING != 0) {
            (, uint256 cash) = _usdcHeld();
            uint256 before = cashBefore;
            if (cash != cashAfter) revert LowMargin();
            coreMargin = coreMargin + cash - before;
            emit MarginMoved(cash > before ? cash - before : before - cash, cash > before);
        }
        _clearPause(PAUSE_HEDGE | PAUSE_MARGIN | PAUSE_OWNER | PAUSE_FUNDING);
    }

    /// @notice Recover stray tokens. LP USDC, vault shares and hedged inventory are off limits.
    function rescue(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (address(token) == address(usdc) || address(token) == address(this)) revert NotRescuable();
        if (address(token) == address(nvdax) && amount + inventory > nvdax.balanceOf(address(this))) {
            revert NotRescuable();
        }
        token.safeTransfer(to, amount);
    }

    // ═══ internals ═════════════════════════════════════════════════════════

    /// @dev The liquidation pre-checks: not paused, no bigger short in flight, allow-listed market, hedge account counted,
    ///      big enough to hedge, mark not under the short's limit price, notional ≤ cap, lending oracle within band of the
    ///      Core oracle, margin for the short after this one.
    ///      Anyone may call `liquidate`, and the vault pays for the stock. If every short in flight held up the next
    ///      liquidation, a small one would keep the vault out of a big one and leave that to its caller. So it waits only
    ///      for shorts bigger than its own: to keep the vault out of a position, someone has to hand it a bigger one, or
    ///      half the cap, first. Shorts in flight count toward the cap and the margin, so a run of liquidations leaves no
    ///      more stock unhedged than one may, and it stays short: each is at least as big as all before it together.
    ///      A short being retried holds up every liquidation: HyperCore didn't fill it, so the vault buys nothing more.
    ///      So does one that `syncHedge` found missing and the account has no margin for.
    ///      A buy-back in flight doesn't block: if it did, anyone could buy a little stock from the hook to keep the
    ///      vault out of a liquidation and take it themselves. The margin check allows for a buy-back that never
    ///      fills: `confirmedShort` still counts the short it is closing.
    function _preLiquidate(MarketParams memory mp, uint256 seized) internal returns (uint64 sz, uint64 corePx) {
        if (pauseFlags != 0) revert VaultPaused();
        sz = Units.toCoreSize(seized, szDecimals);
        Pending memory p = pendingHedge;
        int64 inFlight = p.delta < 0 ? p.delta : int64(0);
        if (inFlight != 0 && (p.tries > 1 || sz < _abs(inFlight))) revert HedgePending();
        if (!marketAllowed[mp.id()]) revert MarketNotAllowed();
        if (sz == 0) revert ZeroSize();

        RiskParams.Params memory r = risk.get();
        // stock whose short HyperCore closed gets it back first: the checks below don't count it
        if (confirmedShort + p.delta > _target() + int64(r.maxUnhedged)) revert HedgeDrift();
        if (!coreFunded) revert CoreAccountMissing(); // `coreMargin` must be booked before the hedge earns or loses

        corePx = gateway.pxToShort(r.hedgeCapBps);
        uint256 pxUsdc = _corePxUsdc(corePx);
        uint256 notional = Units.value(seized, pxUsdc);
        if (notional < MIN_LIQUIDATION) revert TooSmall();
        notional += _shortNotional(inFlight, pxUsdc);
        if (notional > r.maxLiquidation) revert OverCap();
        if (Units.diffBps(Units.morphoPxToUsdc(IOracle(mp.oracle).price()), pxUsdc) > r.oracleBandBps) {
            revert OracleBand();
        }

        uint256 margin = _dexAccountValue();
        marginFloat = margin;
        if (margin < _entryMargin(_shortNotional(confirmedShort, pxUsdc) + notional, r)) revert LowMargin();
    }

    /// @dev Queues one IOC order of `delta` (negative = sell / more short) priced `hedgeCapBps` off the oracle,
    ///      and records it as the hedge in flight. A liquidation's short can take the place of a buy-back that is still
    ///      on its way: `syncHedge` waits for both and aims at `−inventory`, whatever each of them filled.
    ///      Every buy is reduce-only: the vault is only ever short, so a late double fill can never flip it long.
    function _sendHedge(int64 delta, uint64 corePx, uint8 tries, RiskParams.Params memory r) internal {
        bool isBuy = delta > 0;
        uint64 wirePx = Units.pxToWire(Units.offsetPx(corePx, r.hedgeCapBps, isBuy, szDecimals), szDecimals);
        uint128 cloid = HedgeLib.makeCloid(hedgeId, tries);
        gateway.placeOrder(perpAsset, isBuy, wirePx, Units.sizeToWire(_abs(delta), szDecimals), isBuy, cloid);
        pendingHedge = Pending(delta, uint64(block.number), uint64(block.timestamp), tries);
        emit HedgeSent(delta, wirePx, isBuy, tries, cloid);
    }

    /// @dev After stock left the vault for `usdcIn` (push or hook fill): book it, and buy back the part of the short the
    ///      remaining stock no longer needs.
    function _afterSale(
        uint256 inv,
        uint256 sold,
        uint256 usdcIn,
        int64 actual,
        uint64 corePx,
        RiskParams.Params memory r
    ) internal {
        inventory = inv - sold;
        _bookTrade(usdcIn, Units.value(sold, _corePxUsdc(corePx)));
        _buyBack(actual, corePx, r);
    }

    /// @dev Queue a reduce-only buy of the part of the short the stock doesn't need, if there is any.
    function _buyBack(int64 actual, uint64 corePx, RiskParams.Params memory r) internal {
        confirmedShort = actual;
        int64 gap = _target() - actual; // > 0: the short is bigger than the stock
        if (gap > 0) {
            hedgeId = _newHedgeId();
            _sendHedge(gap, corePx, 1, r);
        }
    }

    /// @dev The short on Core, and the most NVDAx that can be sold before the short is more than `maxUnhedged` over the
    ///      stock. 0 when it is at that limit already. A short that is too small doesn't stop a sale: selling brings the
    ///      two closer, and once HyperCore has closed the short for lack of margin it is the only way out of the stock.
    function _saleLimit(uint256 inv, RiskParams.Params memory r) internal view returns (int64 actual, uint256 most) {
        actual = _shortOnCore();
        int64 gap = _target() - actual; // > 0: over the stock, e.g. by what HyperCore didn't fill of a buy-back
        uint64 room = r.maxUnhedged;
        if (gap > int64(room)) revert HedgeDrift();
        if (gap > 0) room -= uint64(gap);
        most = Math.min(inv, Units.fromCoreSize(room, szDecimals));
    }

    /// @dev Anyone can make the vault buy or sell stock, so no trade may move the share price in one step: somebody would
    ///      hold shares, or stay out, for just that moment. What a trade earns at the Core oracle price is locked and
    ///      vests; what it loses comes out of the gains still locked, and only the rest lowers the share price.
    /// @param received value of what the vault got
    /// @param given value of what it paid
    function _bookTrade(uint256 received, uint256 given) internal {
        if (received >= given) {
            uint256 gain = received - given;
            (uint256 locked, uint256 until) = _gains.add(gain, GAIN_VESTING);
            emit GainLocked(gain, locked, until);
        } else {
            uint256 loss = given - received;
            emit LossAbsorbed(loss, _gains.absorb(loss));
        }
    }

    /// @dev The short the hedge account's margin has to cover: the one on Core, also where it is over the stock, or all
    ///      the stock needs if a sync would ask for more. `syncHedge` pauses by it and `marginShortfall` reports by it:
    ///      were they to differ, the vault could be paused for lack of margin and report that none is missing.
    function _shortToCarry(int64 actual, RiskParams.Params memory r) internal view returns (int64 short) {
        short = _target();
        if (short + int64(r.maxUnhedged) >= actual) short = actual;
    }

    /// @dev Refreshes `marginFloat` and sets or clears PAUSE_MARGIN for a short of `szi`.
    /// @return carried whether the account can open that short at `leverage`, even with less than `marginBufferBps` to
    ///         spare. The buffer only decides about the pause: once it is thin, a short is still safer than bare stock.
    function _checkMargin(int64 szi, uint64 corePx, RiskParams.Params memory r) internal returns (bool carried) {
        uint256 value = _dexAccountValue();
        uint256 notional = _shortNotional(szi, _corePxUsdc(corePx));
        uint256 required = _requiredMargin(notional, r);
        carried = value >= notional / r.leverage; // rounded like `required`, so never false while `ok`
        bool ok = value >= required;
        marginFloat = value;
        if (ok) _clearPause(PAUSE_MARGIN);
        else _setPause(PAUSE_MARGIN);
        emit MarginChecked(value, required, ok);
    }

    function _setPause(uint8 flag) internal {
        uint8 before = pauseFlags;
        if (before & flag == flag) return;
        pauseFlags = before | flag;
        if (before == 0) emit Paused(true);
    }

    function _clearPause(uint8 flag) internal {
        uint8 before = pauseFlags;
        if (before & flag == 0) return;
        uint8 next = before & ~flag;
        pauseFlags = next;
        if (next == 0) emit Paused(false);
    }

    function _newHedgeId() internal returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), ++hedgeNonce));
    }

    /// @dev Where the short should be: −inventory in Core size units.
    function _target() internal view returns (int64) {
        return -int64(_stock());
    }

    /// @dev The stock in Core size units, rounded down.
    function _stock() internal view returns (uint64) {
        return Units.toCoreSize(inventory, szDecimals);
    }

    /// @dev With stock left, a gap within maxUnhedged is hedged. With none, the short has to be closed, or worth too little
    ///      for HyperCore to take an order: retrying that would only pause the vault. Such a rest doesn't add up: the
    ///      next liquidation's buy-backs cover it too, and so does a sync once the price has made it big enough.
    ///      Stock under one Core size unit counts as none: a hook fill sells whole units and can leave that dust behind,
    ///      and no order can hedge it (the keeper reads it the same way).
    function _isHedged(int64 target, int64 gap, uint64 corePx, RiskParams.Params memory r)
        internal
        view
        returns (bool)
    {
        return target == 0 ? _shortNotional(gap, _corePxUsdc(corePx)) < MIN_LIQUIDATION : _abs(gap) <= r.maxUnhedged;
    }

    /// @dev The Core oracle through the gateway; 0 means unknown, as with the oraclePx precompile.
    function _oraclePx() internal view returns (uint64 px) {
        px = gateway.oraclePx(perpIndex);
        if (px == 0) revert HyperCoreGateway.UnknownAsset(perpIndex);
    }

    /// @dev The hedge account's position through the gateway, in Core size units (negative = short).
    function _shortOnCore() internal view returns (int64) {
        return gateway.position(address(this), perpIndex).szi;
    }

    /// @dev Cross margin, so the whole account on the HIP-3 DEX backs the short. Its value there already includes the
    ///      position's uPnL, at the mark: HyperCore goes by that too.
    function _dexAccountValue() internal view returns (uint256) {
        return gateway.marginUsdc();
    }

    /// @dev With no stock and no order in flight, a short that is still open is one `_isHedged` found too small to close.
    ///      It can stay open for long, so it doesn't hold the reserve back from the LPs. Nor does dust (`_exposed`).
    function _freeIdle() internal view returns (uint256) {
        uint256 idle = usdc.balanceOf(address(this));
        uint256 reserve = _exposed() ? risk.get().withdrawReserve : 0;
        return idle > reserve ? idle - reserve : 0;
    }

    /// @dev Whether something is open that the next snapshot can show a loss on: stock, or an order in flight. Stock under
    ///      one Core size unit doesn't count: no order can hedge it, and it is worth too little to leave ahead of. It can
    ///      stay for long, and whoever calls `liquidate` or buys from the hook decides whether some is left.
    function _exposed() internal view returns (bool) {
        return _target() != 0 || pendingHedge.delta != 0;
    }

    /// @dev What the shares in the withdrawal queue are worth now. That USDC pays LPs, not for stock.
    function _owedToQueue() internal view returns (uint256) {
        uint256 shares = queuedShares;
        return shares == 0 ? 0 : _convertToAssets(shares, Math.Rounding.Ceil);
    }

    function _corePxUsdc(uint64 corePx) internal view returns (uint256) {
        return Units.pxToUsdc(corePx, szDecimals);
    }

    function _shortNotional(int64 szi, uint256 pxUsdc) internal view returns (uint256) {
        return Units.value(Units.fromCoreSize(_abs(szi), szDecimals), pxUsdc);
    }

    /// @dev Under this much for the short on Core, `_checkMargin` pauses the vault.
    function _requiredMargin(uint256 notional, RiskParams.Params memory r) internal pure returns (uint256) {
        return notional * (BPS + r.marginBufferBps) / (uint256(r.leverage) * BPS);
    }

    /// @dev What a liquidation must find in the account for a short of `notional`, its own included: enough for
    ///      `_checkMargin` once the order has cost what it can. Were the two limits the same, anyone could pause the vault
    ///      with a liquidation of the right size. The order may fill `hedgeCapBps` under the oracle price and pays a fee,
    ///      and that price may rise by `oracleBandBps`: the lending oracle may be that far ahead already. All of the short
    ///      counts for the order's cost, since a buy-back in flight can cost as much on the part it closes.
    function _entryMargin(uint256 notional, RiskParams.Params memory r) internal pure returns (uint256) {
        uint256 raised = notional * (BPS + r.oracleBandBps) / BPS;
        uint256 cost = raised - notional + notional * (r.hedgeCapBps + MAX_TAKER_FEE_BPS) / BPS;
        return _requiredMargin(raised, r) + cost;
    }

    function _abs(int64 x) internal pure returns (uint64) {
        return x >= 0 ? uint64(x) : uint64(-(x + 1)) + 1;
    }
}
