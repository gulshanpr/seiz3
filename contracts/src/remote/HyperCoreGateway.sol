// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";
import {PrecompileLib} from "@hyper-evm-lib/src/PrecompileLib.sol";
import {ReceiverTemplate} from "../cre/ReceiverTemplate.sol";
import {Units} from "../libs/Units.sol";

/// @title HyperCoreGateway
/// @notice HyperCore's read precompiles and CoreWriter, for a vault on an EVM chain that has neither (Base Sepolia).
///         The vault's short lives on HyperCore in a hedge account the relayer controls; this contract is the vault's
///         only view of it and its only way to trade it.
///
///         Writes: the vault's IOC orders are stored and numbered (`orders`, `actionCount`). The relayer places each
///         one on HyperCore from the hedge account, with the vault's cloid, and acknowledges it in the next snapshot.
///
///         Reads: the same shapes as the precompiles (`position`, `oraclePx`, `accountMarginSummary`, …), served from
///         the last snapshot of the hedge account. Two sources post snapshots and the newest one wins:
///           - the relayer (`relay`), after every order and on a heartbeat;
///           - the Chainlink CRE workflow (`onReport` through the forwarder), an independent DON-signed observation.
///         A snapshot sets the vault's share price, so the CRE path is only as safe as the forwarder: Chainlink's
///         `KeystoneForwarder`, which checks the DON's signatures, with the workflow pinned. The simulation forwarder
///         checks no signature and delivers anyone's report. While CRE is off the forwarder is an address nobody
///         sends from (`DeployHelpers.CRE_OFF`); with none set (address(0)) every report is refused.
///         A snapshot older than `maxStateAge` makes every read revert, like a failed precompile read, so the vault
///         fails closed (no liquidations, no sales, no deposits) instead of acting on stale HyperCore state.
///         Only `valuation`, which prices the shares of an LP who leaves, can do with an older one (`Basis`).
///
///         `settled()`: the last snapshot was stored with the acknowledgement of every order or after it, so it already
///         shows each fill (or rejection). The vault's `syncHedge` waits for it instead of guessing an order delay.
/// @dev One vault (`account`), one perp. Reads for any other user return an empty account, like HyperCore does for an
///      address it has never seen. Report wire format: `abi.encode(Snapshot)`.
contract HyperCoreGateway is ReceiverTemplate {
    /// @notice One observation of the hedge account on HyperCore. Units follow the precompiles.
    struct Snapshot {
        uint64 observedAt; // unix seconds, HyperCore's clock (`clearinghouseState.time`)
        int64 szi; // position, Core size units (negative = short)
        uint64 entryNtl; // USD 6 dec
        int64 accountValue; // USD 6 dec on `perpDexIndex`, uPnL included
        uint64 marginUsed; // USD 6 dec
        uint64 ntlPos; // USD 6 dec
        uint64 spotUsdcWei; // spot USDC, 8 dec
        uint64 oraclePx; // raw perp px: 6 − szDecimals decimals
        uint64 markPx; // raw perp px
        uint32 leverage;
        bool exists; // the hedge account exists on HyperCore
        uint64 executedNonce; // every order up to this nonce was sent to HyperCore first (only the relayer's counts)
    }

    /// @notice One vault order, as CoreWriter's limit-order action would carry it.
    struct Order {
        uint32 asset; // order asset id (HIP-3: 100000 + dex × 10000 + index)
        bool isBuy;
        uint64 limitPx; // wire price (human × 1e8)
        uint64 sz; // wire size (human × 1e8)
        bool reduceOnly;
        uint8 tif; // 3 = IOC
        uint128 cloid;
        uint64 requestedAt; // block timestamp of the request
    }

    /// @notice What the last snapshot is worth to the vault's share price (`valuation`).
    enum Basis {
        None, // too old, and something is open whose value has moved since; or there is no price for the stock
        Fresh,
        Unchanged, // too old for everything else, but nothing is open: the account is as it was
        Floor, // something is open and no snapshot has come for `GONE_AFTER`: the stock counts for nothing
        Apart // as `Fresh`, but the short's mark is over `maxMarkGapBps` off the oracle: good for leaving, not for deposits
    }

    uint8 public constant TIF_IOC = 3;
    /// @notice How long after the last snapshot LPs may leave a vault with something open, at the floor price. Long enough
    ///         for the operator to bring the relayer back first, and for no withdrawal sent at the normal price to be
    ///         mined at the lower one.
    uint256 public constant GONE_AFTER = 1 days;
    /// @dev A short worth less than this counts as none, as in the vault (`MIN_LIQUIDATION`): HyperCore takes no order that
    ///      small, so the last one can stay open for long. USD 6 dec.
    uint256 internal constant SMALL_SHORT = 12e6;
    /// @dev How far ahead of the block a snapshot's observation may be (HyperCore's clock vs block time).
    uint256 internal constant MAX_CLOCK_SKEW = 60;
    uint256 internal constant BPS = 10_000;

    uint32 public immutable perpIndex; // precompile read id: perpDexIndex × 10000 + index
    uint32 public immutable perpDexIndex;

    address public account; // the vault: the only sender of orders, and the user the snapshots describe
    address public hedgeAccount; // the HyperCore address that holds the short (informational: relayer, API, CRE)
    address public relayer;
    /// @notice The oldest snapshot, in seconds, that the vault goes by. A liquidation pays by its price, so this is how long
    ///         the stock can fall unseen. With 60, a fall of 10% in two minutes costs 5%, less than the 6.9% Morpho's bonus
    ///         takes off at 77% LLTV. Keep the relayer's `HEARTBEAT_MS` at a third of this or less: past it the vault takes
    ///         no liquidations or deposits, and LPs can't leave while something is open.
    uint32 public maxStateAge = 60;
    /// @notice How far the mark may be off the oracle, in bps of it, before the vault closes its deposits. Keep it at
    ///         `RiskParams.hedgeCapBps`: within that the vault's orders can fill, and the gap costs no more than they may.
    uint16 public maxMarkGapBps = 100;

    Snapshot internal _last;
    uint64 public actionCount; // orders requested so far; nonces run from 1
    uint64 public executedNonce; // orders acknowledged by the relayer
    uint64 public executedAt; // observedAt of the snapshot that acknowledged them
    mapping(uint64 => Order) internal _orders;

    event AccountSet(address account);
    event HedgeAccountSet(address hedgeAccount);
    event RelayerSet(address relayer);
    event MaxStateAgeSet(uint32 age);
    event MaxMarkGapSet(uint16 bps);
    event OrderRequested(
        uint64 indexed nonce,
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        uint8 tif,
        uint128 cloid
    );
    event SnapshotPosted(
        address indexed source, uint64 observedAt, int64 szi, int64 accountValue, uint64 oraclePx, uint64 executedNonce
    );
    event SnapshotIgnored(address indexed source, uint64 observedAt, uint64 latest);
    event OrdersAcknowledged(uint64 executedNonce, uint64 observedAt);

    error NotAccount();
    error NotRelayer();
    error AccountAlreadySet();
    error ZeroAddress();
    error StaleState(uint64 observedAt);
    error ReportFromFuture(uint64 observedAt);
    error BadAck(uint64 executedNonce, uint64 actionCount);
    error UnknownAsset(uint32 index);
    error ForwarderNotSet();
    error MarkUnderLimit(uint64 markPx, uint64 oraclePx);

    /// @param forwarder_ the Chainlink forwarder allowed to deliver CRE snapshots (`ReceiverTemplate`)
    constructor(address owner_, address forwarder_, address relayer_, uint32 perpIndex_, uint32 perpDexIndex_)
        ReceiverTemplate(forwarder_)
    {
        _transferOwnership(owner_);
        perpIndex = perpIndex_;
        perpDexIndex = perpDexIndex_;
        relayer = relayer_;
        emit RelayerSet(relayer_);
    }

    // ═══ admin ═════════════════════════════════════════════════════════════

    /// @notice Bind the gateway to its vault, once (the vault takes the gateway in its constructor).
    function setAccount(address account_) external onlyOwner {
        if (account != address(0)) revert AccountAlreadySet();
        if (account_ == address(0)) revert ZeroAddress();
        account = account_;
        emit AccountSet(account_);
    }

    function setHedgeAccount(address hedgeAccount_) external onlyOwner {
        hedgeAccount = hedgeAccount_;
        emit HedgeAccountSet(hedgeAccount_);
    }

    /// @notice address(0) leaves the CRE workflow as the only source of snapshots (orders are then never acknowledged).
    function setRelayer(address relayer_) external onlyOwner {
        relayer = relayer_;
        emit RelayerSet(relayer_);
    }

    function setMaxStateAge(uint32 age) external onlyOwner {
        maxStateAge = age;
        emit MaxStateAgeSet(age);
    }

    function setMaxMarkGap(uint16 bps) external onlyOwner {
        maxMarkGapBps = bps;
        emit MaxMarkGapSet(bps);
    }

    // ═══ writes (the vault's CoreWriter) ═══════════════════════════════════

    /// @notice CoreWriter's limit order, for the relayer to place on HyperCore.
    function placeOrder(uint32 asset, bool isBuy, uint64 limitPx, uint64 sz, bool reduceOnly, uint128 cloid)
        external
        returns (uint64 nonce)
    {
        if (msg.sender != account) revert NotAccount();
        nonce = ++actionCount;
        _orders[nonce] = Order(asset, isBuy, limitPx, sz, reduceOnly, TIF_IOC, cloid, uint64(block.timestamp));
        emit OrderRequested(nonce, asset, isBuy, limitPx, sz, reduceOnly, TIF_IOC, cloid);
    }

    // ═══ snapshots ═════════════════════════════════════════════════════════

    /// @notice The relayer's snapshot, taken after it sent every order up to `s.executedNonce`.
    function relay(Snapshot calldata s) external {
        if (msg.sender != relayer) revert NotRelayer();
        _post(s, true);
    }

    /// @dev The CRE workflow's snapshot. It can't vouch for orders, so its `executedNonce` is ignored.
    ///      `ReceiverTemplate` lets every caller through while the forwarder is address(0); here that refuses every
    ///      report instead, so a forwarder cleared to turn CRE off can't hand the share price to anyone.
    function _processReport(bytes calldata report) internal override {
        if (this.getForwarderAddress() == address(0)) revert ForwarderNotSet();
        _post(abi.decode(report, (Snapshot)), false);
    }

    /// @dev The newest observation wins; an older one is ignored rather than reverting, so the two sources can't fail
    ///      each other's transactions. `observedAt` is in whole seconds, so an observation from before an order and one
    ///      from after its fill can carry the same time: there the one that acknowledges the order wins.
    ///      An acknowledgement always counts, but one whose snapshot is ignored settles nothing by itself (`settled`).
    function _post(Snapshot memory s, bool fromRelayer) internal {
        if (s.observedAt > block.timestamp + MAX_CLOCK_SKEW) revert ReportFromFuture(s.observedAt);
        bool acknowledges = fromRelayer && s.executedNonce > executedNonce;
        if (acknowledges) {
            if (s.executedNonce > actionCount) revert BadAck(s.executedNonce, actionCount);
            executedNonce = s.executedNonce;
            executedAt = s.observedAt;
            emit OrdersAcknowledged(s.executedNonce, s.observedAt);
        }

        uint64 latest = _last.observedAt;
        if (s.observedAt < latest || (s.observedAt == latest && !acknowledges)) {
            emit SnapshotIgnored(msg.sender, s.observedAt, latest);
            return;
        }
        s.executedNonce = executedNonce;
        _last = s;
        emit SnapshotPosted(msg.sender, s.observedAt, s.szi, s.accountValue, s.oraclePx, s.executedNonce);
    }

    // ═══ reads (the vault's precompiles) ═══════════════════════════════════

    /// @notice Every order acknowledged, and the last snapshot was taken after HyperCore saw each one.
    /// @dev Goes by the acknowledgements the last snapshot was stored with, not by its time: a snapshot kept from
    ///      before an acknowledgement may show the position from before the order, whatever its clock says.
    function settled() public view returns (bool) {
        return _last.executedNonce == actionCount;
    }

    /// @notice True while the last snapshot is within `maxStateAge`.
    function fresh() public view returns (bool) {
        uint64 at = _last.observedAt;
        return at != 0 && block.timestamp <= uint256(at) + maxStateAge;
    }

    /// @notice What the vault prices its shares with while it holds `stock` (Core size units). Unlike the reads below, it
    ///         doesn't revert on an old snapshot but says what that one is still good for: an LP who leaves needs less
    ///         than a liquidation or a sale does.
    /// @dev With no stock, no short and no order the snapshot doesn't show yet, nothing the shares are made of moves with
    ///      the market, so the last snapshot is still right however old it is.
    ///      With something open nobody can tell, and LPs wait for the relayer, but not for ever. After `GONE_AFTER` they may
    ///      leave their part of the stock to the others and go. The short gains what the stock loses and the other way
    ///      round, so a price without the stock is under the true one by about what the stock was worth.
    /// @return basis what the others are good for; on `None`, nothing
    /// @return usdc everything in the account, USD 6 dec: on the perp DEX, the short's result included, and spot (`_held`)
    /// @return cash that without what the open position has earned or lost so far (`usdcHeld`)
    /// @return px the stock's oracle price, raw perp px; 0 on `Floor`
    function valuation(uint64 stock) external view returns (Basis basis, uint256 usdc, uint256 cash, uint64 px) {
        Snapshot memory s = _last;
        (usdc, cash) = _held(s);
        px = s.oraclePx;

        if (fresh()) {
            if (px != 0 || stock == 0) basis = _apart(s) ? Basis.Apart : Basis.Fresh;
        } else if (s.observedAt != 0) {
            uint256 short = SignedMath.abs(s.szi) * px; // raw px × size units is USD 6 dec
            bool closed = s.szi == 0 || (px != 0 && short < SMALL_SHORT);
            if (stock == 0 && closed && settled()) basis = Basis.Unchanged;
            else if (gone()) (basis, px) = (Basis.Floor, 0);
        }
    }

    /// @notice True once no snapshot has come for `GONE_AFTER`. Before the first one the relayer isn't gone but yet to come.
    function gone() public view returns (bool) {
        uint64 at = _last.observedAt;
        return at != 0 && block.timestamp > uint256(at) + GONE_AFTER;
    }

    /// @notice Whether the last snapshot shows all that had happened on HyperCore at `time`, and what became of the vault's
    ///         first `nonce` orders. The vault pays an LP who leaves only once it does, or the LP could leave ahead of a
    ///         loss it has seen on HyperCore.
    /// @dev Strictly after `time`: `observedAt` is in whole seconds, so one from the same second may be from before it.
    ///      Also true once the relayer is `gone`: an exit then goes at the floor price, and mustn't wait for ever.
    function shows(uint64 time, uint64 nonce) external view returns (bool) {
        return gone() || (_last.observedAt > time && _last.executedNonce >= nonce);
    }

    function lastSnapshot() external view returns (Snapshot memory) {
        return _last;
    }

    function orders(uint64 nonce) external view returns (Order memory) {
        return _orders[nonce];
    }

    /// @notice position2 precompile.
    function position(address user, uint32 index) external view returns (PrecompileLib.Position memory p) {
        Snapshot memory s = _read(index);
        if (user != account) return p;
        p = PrecompileLib.Position({
            szi: s.szi, entryNtl: s.entryNtl, isolatedRawUsd: 0, leverage: s.leverage, isIsolated: true
        });
    }

    /// @notice oraclePx precompile; 0 means unknown, as there.
    function oraclePx(uint32 index) external view returns (uint64) {
        return _read(index).oraclePx;
    }

    /// @notice markPx precompile.
    function markPx(uint32 index) external view returns (uint64) {
        return _read(index).markPx;
    }

    /// @notice The oracle price, for a short about to be sent with a limit `capBps` under it. Not a precompile either: the
    ///         vault has no room to compare the two prices itself.
    /// @dev Reverts while the mark is under that limit. HyperCore fills near the mark, so the order would be cancelled, and
    ///      the vault would have paid for stock that gets no short.
    function pxToShort(uint16 capBps) external view returns (uint64 px) {
        Snapshot memory s = _read(perpIndex);
        px = s.oraclePx;
        if (px == 0) revert UnknownAsset(perpIndex);
        if (s.markPx < uint256(px) * (BPS - capBps) / BPS) revert MarkUnderLimit(s.markPx, px);
    }

    /// @notice `accountMarginSummary`'s account value, 0 when negative: the margin behind the vault's short. One number, which
    ///         takes the vault less code to read than the struct.
    function marginUsdc() external view returns (uint256) {
        int64 value = _read(perpIndex).accountValue;
        return value > 0 ? uint64(value) : 0;
    }

    /// @notice accountMarginSummary precompile, for the vault's perp DEX.
    function accountMarginSummary(uint32 dex, address user)
        external
        view
        returns (PrecompileLib.AccountMarginSummary memory m)
    {
        Snapshot memory s = _read(perpIndex);
        if (user != account || dex != perpDexIndex) return m;
        m = PrecompileLib.AccountMarginSummary({
            accountValue: s.accountValue,
            marginUsed: s.marginUsed,
            ntlPos: s.ntlPos,
            rawUsd: s.szi < 0 ? s.accountValue + int64(s.ntlPos) : s.accountValue - int64(s.ntlPos)
        });
    }

    /// @notice spotBalance precompile (USDC only).
    function spotBalance(address user, uint64 token) external view returns (PrecompileLib.SpotBalance memory b) {
        Snapshot memory s = _read(perpIndex);
        if (user == account && token == 0) b.total = s.spotUsdcWei;
    }

    /// @notice USDC (6 dec) the hedge account holds: on the vault's perp DEX, plus its spot balance. Not a precompile: the
    ///         vault is short of room, and this saves it two reads and the arithmetic.
    /// @return total with what the open position has earned or lost so far
    /// @return cash without that. A price move doesn't change it and a transfer does, by just the amount sent: so the
    ///         vault can tell the operator's margin from the hedge's result. Fills (by what they realise), fees and
    ///         funding change it too.
    function usdcHeld() external view returns (uint256 total, uint256 cash) {
        return _held(_read(perpIndex));
    }

    /// @dev HyperCore values the position at the mark, and the vault its stock at the oracle price. On a thin book the two
    ///      part, and a gap that opens and closes would move the share price for anyone to come or go at. So the position
    ///      counts at the oracle price too. With the mark further off (`_apart`) the vault can't count on closing it near
    ///      there: then it is the lower of the two, so that nobody leaves with more than the others may be left with.
    function _held(Snapshot memory s) internal view returns (uint256 total, uint256 cash) {
        uint256 spot = Units.spotWeiToUsdc(s.spotUsdcWei);
        int256 value = s.accountValue;
        int256 ntl = int256(uint256(s.ntlPos)); // at the mark
        int256 pnl = ntl - int256(uint256(s.entryNtl)); // a long's
        if (s.szi < 0) pnl = -pnl;
        int256 rest = value - pnl + int256(spot);
        cash = rest > 0 ? uint256(rest) : 0;

        if (s.szi != 0 && s.oraclePx != 0) {
            int256 gap = ntl - int256(SignedMath.abs(s.szi) * s.oraclePx);
            int256 atOracle = s.szi < 0 ? value + gap : value - gap;
            if (atOracle < value || !_apart(s)) value = atOracle;
        }
        total = (value > 0 ? uint256(value) : 0) + spot;
    }

    /// @dev Whether the mark is too far off the oracle to price a position by either. Without one, or with one that counts as
    ///      none, the gap costs nobody anything.
    function _apart(Snapshot memory s) internal view returns (bool) {
        uint64 px = s.oraclePx;
        if (px == 0 || SignedMath.abs(s.szi) * px < SMALL_SHORT) return false;
        return Units.diffBps(s.markPx, px) > maxMarkGapBps;
    }

    /// @notice coreUserExists precompile: the hedge account as last seen, however old (an account never disappears).
    function coreUserExists(address user) external view returns (bool) {
        return user == account && _last.exists;
    }

    function _read(uint32 index) internal view returns (Snapshot memory s) {
        if (index != perpIndex) revert UnknownAsset(index);
        s = _last;
        if (s.observedAt == 0 || block.timestamp > uint256(s.observedAt) + maxStateAge) {
            revert StaleState(s.observedAt);
        }
    }
}
