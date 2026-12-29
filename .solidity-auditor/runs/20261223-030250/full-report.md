# 🔐 Security Review — seiz3

---

## Scope

|  |  |
| --- | --- |
| **Mode** | default |
| **Files reviewed** | `./contracts/script/DeployRemote.s.sol` · `./contracts/script/CreateMarkets.s.sol` · `./contracts/script/SeedPool.s.sol`<br>`./contracts/script/RemoteActors.s.sol` · `./contracts/script/RemoteInfra.s.sol` · `./contracts/script/DeployHelpers.sol`<br>`./contracts/script/RemoteExtras.s.sol` · `./contracts/src/RiskParams.sol` · `./contracts/src/libs/UnwindLib.sol`<br>`./contracts/src/libs/HedgeLib.sol` · `./contracts/src/libs/Units.sol` · `./contracts/src/remote/HyperCoreGateway.sol`<br>`./contracts/src/remote/Seiz3VaultRemote.sol` · `./contracts/src/remote/Seiz3HookRemote.sol` · `./contracts/src/cre/IReceiver.sol`<br>`./contracts/src/cre/ReceiverTemplate.sol` · `./contracts/src/cre/IERC165.sol` |
| **Confidence threshold (1-100)** | 75 |
| **Passes** | 3 |
| **Memory** | 0 records before this scan · 55 after · `515033f` |

---

## Findings

[90] **1. The live gateway trusts a forwarder that checks no signature**

`HyperCoreGateway.onReport` · Confidence: 90 · seen in 3/3 runs · NEW

**Description**
Any caller sends a snapshot through the simulation forwarder, so the caller sets the share price and takes the idle USDC of the LPs.

**Fix (Option A — restrict: owner-controlled forwarder)**:

```diff
     // owner, on the live gateway and on RiskParams, while CRE is off (never address(0)):
+    gateway.setForwarderAddress(OWNER_CONTROLLED);
     // a workflow ID or author pin does not help here: the simulation forwarder passes caller-written metadata
     // DeployRemote._forwarder: do not default to BASE_SEPOLIA_SIM_FORWARDER
```

**Fix (Option B — validate: no future-dated report; use with Option A)**:

```diff
     function _processReport(bytes calldata report) internal override {
-        _post(abi.decode(report, (Snapshot)), false);
+        Snapshot memory s = abi.decode(report, (Snapshot));
+        if (s.observedAt > block.timestamp) revert ReportFromFuture(s.observedAt); // a forged date blocks the relayer for 60 s
+        _post(s, false);
     }
```

**Fix (Option C — allow-and-handle: the owner can delete a forged snapshot)**:

```diff
+    function clearSnapshot() external onlyOwner {
+        delete _last; // a future-dated snapshot survives pause, a new forwarder and setMaxStateAge(0)
+    }
```

---

[90] **2. A hook purchase blocks the vault's next liquidation**

`Seiz3VaultRemote._preLiquidate` · Confidence: 90 · seen in 2/3 runs · NEW

**Description**
Any buyer buys 0.001 NVDAx through the hook to set a pending buy-back, so the vault's liquidation reverts and the buyer keeps the Morpho bonus. The buyer calls `syncHedge` and buys in the same transaction, so no liquidation window stays open. A plain `unwindStep` call also sets the pending buy-back and blocks liquidations.

**Fix (Option A — allow-and-handle: a pending buy-back does not block a liquidation)**:

```diff
-        if (pendingHedge.delta != 0) revert HedgePending();
+        // a pending reduce-only buy-back (delta > 0) does not block a liquidation; syncHedge hedges to target
+        // a minimum fill size does not fix this: the buyer syncs and buys in one transaction for about $10
+        if (pendingHedge.delta < 0) revert HedgePending();
```

**Fix (Option B — restrict: minimum fill size in the hook)**:

```diff
// Seiz3HookRemote._fill, after the grid rounding
-        if (nvdaxOut == 0) return BeforeSwapDeltaLibrary.ZERO_DELTA;
+        // MIN_FILL_USDC >= 12e6, above the HyperCore minimum order value; raises the cost of each block, does not remove it
+        if (nvdaxOut == 0 || Math.mulDiv(nvdaxOut, ask, 1e18) < MIN_FILL_USDC) return BeforeSwapDeltaLibrary.ZERO_DELTA;
```

**Fix (Option C — ban-path: no buy-back for a small over-short)**:

```diff
// Seiz3VaultRemote._afterSale
-        if (gap > 0) {
+        // do not combine with the post-sale drift check: syncHedge then never buys back and unwindStep stays blocked
+        if (gap > 0 && (_target() == 0 || gap > int64(r.maxUnhedged))) {
```

---

[90] **3. A caller takes the liquidation discount in one transaction**

`Seiz3VaultRemote.liquidate` · Confidence: 90 · seen in 3/3 runs · NEW

**Description**
A caller deposits with a Morpho flash loan, liquidates and redeems in one transaction, so the caller takes most of the discount from the LPs.

**Fix (Option A — restrict: lock new shares)**:

```diff
+    uint256 public constant SHARE_LOCK = 1 days; // at least one block
+    mapping(address => uint256) public sharesLockedUntil;
+    error SharesLocked();
+    error ReceiverNotCaller();
+    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
+        if (caller != receiver) revert ReceiverNotCaller();
+        super._deposit(caller, receiver, assets, shares);
+        sharesLockedUntil[receiver] = block.timestamp + SHARE_LOCK;
+    }
+    function _update(address from, address to, uint256 value) internal override {
+        if (from != address(0) && from != address(this) && block.timestamp < sharesLockedUntil[from]) revert SharesLocked();
+        super._update(from, to, value);
+    }
```

**Fix (Option B — validate: release the discount over time)**:

```diff
+    uint256 public lockedGain;        // liquidation discount not yet in the share price
+    uint64 public gainStart;
+    uint64 public constant GAIN_VEST = 1 days;
     // onMorphoLiquidate, after the discount check:
+        lockedGain = _unvestedGain() + (seizedValue - repaidAssets);
+        gainStart = uint64(block.timestamp);
     // totalAssets:
+        assets -= _unvestedGain(); // lockedGain * (GAIN_VEST - elapsed) / GAIN_VEST
```

**Fix (Option C — ban-path: keeper-only liquidation)**:

```diff
-    function liquidate(MarketParams calldata params, address borrower, uint256 seized) external nonReentrant {
+    function liquidate(MarketParams calldata params, address borrower, uint256 seized) external nonReentrant onlyKeeper {
```

---

[88] **4. The share price counts USDC that the vault cannot pay**

`Seiz3VaultRemote.totalAssets` · Confidence: 88 · seen in 3/3 runs · NEW

**Description**
The share price includes HyperCore USDC that no function returns, so early LPs take the idle USDC and the last LPs cannot redeem.

**Fix (Option A — validate: leave operator margin out of the share price)**:

```diff
+    uint256 public coreBaseline; // operator margin on HyperCore, never owed to LPs
     function totalAssets() public view override returns (uint256 assets) {
         assets = usdc.balanceOf(address(this)) + coreUsdc();
         uint256 inv = inventory;
         if (inv != 0) assets += Units.value(inv, _corePxUsdc(_oraclePx()));
+        assets = assets > coreBaseline ? assets - coreBaseline : 0;
     }
```

**Fix (Option B — restrict: pay each holder only its share of idle USDC)**:

```diff
     function maxWithdraw(address owner) public view override returns (uint256) {
+        // cap at the holder's pro-rata share of idle USDC, so early exits cannot take the USDC of later LPs
+        uint256 idleShare = Math.mulDiv(usdc.balanceOf(address(this)), balanceOf(owner), totalSupply());
```

---

[85] **5. A very small liquidation blocks the vault**

`Seiz3VaultRemote._preLiquidate` · Confidence: 85 · seen in 3/3 runs · NEW

**Description**
Any caller makes the vault liquidate 0.001 NVDAx to fill the one hedge slot, so the keeper's liquidation reverts and the caller keeps the bonus.

**Fix**

```diff
         uint256 notional = Units.value(seized, pxUsdc);
+        if (notional < MIN_HEDGE_NOTIONAL) revert ZeroSize(); // e.g. 12e6, above HyperCore's $10 minimum
         if (notional > r.maxLiquidation) revert OverCap();
```

---

[85] **6. A late LP claims before earlier queued LPs**

`Seiz3VaultRemote.claimQueued` · Confidence: 85 · seen in 3/3 runs · NEW

**Description**
The claim keeps no order and ignores `queuedShares`, so a late LP who queues and claims in one transaction takes the USDC that earlier LPs wait for.

**Fix**

```diff
+    uint256 public queuedEver;
+    uint256 public claimedEver;
+    mapping(address => uint256) public queueStart;
     // requestWithdraw, before `queued[msg.sender] += shares`:
+        queueStart[msg.sender] = queuedEver;
+        queuedEver += shares;
     // claimQueued, cap the payout at the caller's place in the queue:
+        uint256 reach = claimedEver + _convertToShares(free, Math.Rounding.Floor);
+        uint256 start = queueStart[msg.sender];
+        shares = Math.min(shares, reach > start ? reach - start : 0);
+        queueStart[msg.sender] = start + shares;
+        claimedEver += shares;
```

---

[85] **7. A very small hook purchase restarts the unwind cooldown**

`Seiz3VaultRemote.onHookFill` · Confidence: 85 · seen in 3/3 runs · NEW

**Description**
Any buyer of one Core unit through the hook restarts the unwind cooldown, so the keeper's `unwindStep` reverts with `Cooldown`.

**Fix (Option A — restrict: only unwindStep starts the cooldown)**:

```diff
+        uint64 previousUnwind = lastUnwindAt;
         _afterSale(inv, sold, actual, corePx, r);
+        lastUnwindAt = previousUnwind; // only unwindStep starts the cooldown
         emit Unwound(sold, usdcIn);
```

**Fix (Option B — validate: the hook obeys the same cooldown)**:

```diff
     // Seiz3HookRemote._capacity:
+        if (block.timestamp < uint256(v.lastUnwindAt()) + v.risk().cooldown()) return 0;
     // Seiz3VaultRemote.onHookFill:
+        if (block.timestamp < uint256(lastUnwindAt) + risk.cooldown()) revert Cooldown();
```

---

[85] **8. A hook sale leaves a short twice the allowed drift**

`Seiz3VaultRemote.onHookFill` · Confidence: 85 · seen in 2/3 runs · NEW

**Description**
The vault and the hook check the drift before the sale only, so a buyer's fill leaves the short two times `maxUnhedged` over the stock.

**Fix**

```diff
// Seiz3VaultRemote.onHookFill
-        if (_abs(_target() - actual) > r.maxUnhedged) revert HedgeDrift();
+        int64 gapAfter = -int64(Units.toCoreSize(inv - sold, szDecimals)) - actual;
+        if (_abs(_target() - actual) > r.maxUnhedged || _abs(gapAfter) > r.maxUnhedged) revert HedgeDrift();
// Seiz3HookRemote._capacity, after `uint256 cap = Math.min(...)`
+        if (gap > 0) cap = Math.min(cap, Units.fromCoreSize(r.maxUnhedged - uint64(gap), szDecimals));
```

---

[85] **9. Two sales leave a short twice the allowed drift**

`Seiz3VaultRemote.unwindStep` · Confidence: 85 · seen in 3/3 runs · NEW

**Description**
The vault checks the hedge gap before a sale only, so a sale while the short is `maxUnhedged` over the stock leaves it two times `maxUnhedged` over.

**Fix (Option A — restrict: half-size chunk)**:

```diff
-        uint256 chunk = Math.min(inv, Units.fromCoreSize(r.maxUnhedged, szDecimals));
+        uint256 chunk = Math.min(inv, Units.fromCoreSize(r.maxUnhedged / 2, szDecimals));
```

**Fix (Option B — validate: check the gap after the sale)**:

```diff
         if (_abs(_target() - actual) > r.maxUnhedged) revert HedgeDrift();
+        if (_abs(-int64(Units.toCoreSize(inv - chunk, szDecimals)) - actual) > r.maxUnhedged) revert HedgeDrift();
```

**Fix (Option C — allow-and-handle: shrink the chunk by the current over-short)**:

```diff
-        uint256 chunk = Math.min(inv, Units.fromCoreSize(r.maxUnhedged, szDecimals));
+        int64 gap = _target() - actual; // > 0 when the short is larger than the stock
+        uint64 room = gap > 0 ? r.maxUnhedged - uint64(gap) : r.maxUnhedged;
+        uint256 chunk = Math.min(inv, Units.fromCoreSize(room, szDecimals));
```

---

[80] **10. The gateway settles an order against an old position**

`HyperCoreGateway._post` · Confidence: 80 · seen in 3/3 runs · NEW

**Description**
The gateway counts an acknowledgement but drops its same-second snapshot, so `syncHedge` reads the position from before the order and sends the short again.

**Fix (Option A — allow-and-handle: store an acknowledging snapshot of the same second)**:

```diff
+        bool newAck = fromRelayer && s.executedNonce > executedNonce; // before executedNonce is updated
         if (fromRelayer && s.executedNonce > executedNonce) {
@@
-        if (s.observedAt <= latest) {
+        if (s.observedAt < latest || (s.observedAt == latest && !newAck)) {
```

**Fix (Option B — validate: settle only on a later snapshot)**:

```diff
+        bool acked = fromRelayer && s.executedNonce > executedNonce; // before executedNonce is updated
@@
         if (s.observedAt <= latest) {
+            if (acked) executedAt = latest + 1; // the ignored snapshot cannot settle the order
             emit SnapshotIgnored(msg.sender, s.observedAt, latest);
```

**Fix (Option C — restrict: accept an ack only with a newer snapshot)**:

```diff
-        if (fromRelayer && s.executedNonce > executedNonce) {
+        if (fromRelayer && s.executedNonce > executedNonce && s.observedAt > _last.observedAt) {
```

---

[80] **11. The seed script trusts an existing pool price**

`SeedPool._ensureInitialized` · Confidence: 80 · seen in 3/3 runs · NEW

**Description**
An attacker initializes the pool at a high price before SeedPool runs, so the script adds 200,000 USDC there and the attacker takes it.

**Fix (Option A — validate: check the existing price in the script)**:

```diff
         if (sqrtPriceX96 == 0) {
             sqrtPriceX96 = UnwindLib.sqrtPriceAt(c.initPrice, c.nvdax0);
             c.seeder.initialize(c.key, sqrtPriceX96);
+        } else {
+            uint256 px = UnwindLib.usdcPerNvdaxAt(sqrtPriceX96, c.nvdax0);
+            require(px * BPS >= c.initPrice * (BPS - c.rangeBps) && px * BPS <= c.initPrice * (BPS + c.rangeBps), "pool price off");
         }
```

**Fix (Option B — restrict: only the owner initializes the vault pool)**:

```diff
     // Seiz3HookRemote.beforeInitialize(address sender, ...)
+        if (sender != owner()) revert NotOwner();
```

---

[80] **12. The hook accepts a fill below the hedge minimum**

`Seiz3HookRemote._fill` · Confidence: 80 · seen in 3/3 runs · NEW

**Description**
The hook rejects only a zero amount, so a buyer of one size unit makes the vault queue a buy-back that HyperCore rejects and sets the pending hedge.

**Fix**

```diff
         uint256 usdcIn = Math.mulDiv(nvdaxOut, ask, 1e18, Math.Rounding.Ceil);
+        if (usdcIn < MIN_FILL_USDC) return BeforeSwapDeltaLibrary.ZERO_DELTA; // e.g. 12e6; the curve serves the rest
+        // also refuse a fill that leaves a final short below the HyperCore minimum
```

---

[80] **13. Any caller initializes the hooked pool at any price**

`Seiz3HookRemote.beforeInitialize` · Confidence: 80 · seen in 1/3 runs · NEW

**Description**
`beforeInitialize` ignores the sender and the price, so an attacker initializes the vault pool first and takes the liquidity that `SeedPool` adds there.

**Fix**

```diff
+    error NotInitializer();
-    function beforeInitialize(address, PoolKey calldata key, uint160) external view onlyPoolManager returns (bytes4) {
+    function beforeInitialize(address sender, PoolKey calldata key, uint160) external view onlyPoolManager returns (bytes4) {
+        if (sender != owner()) revert NotInitializer(); // the owner initializes in the SeedPool broadcast
         if (address(vault) == address(0)) revert VaultNotSet();
```

---

[80] **14. A liquidation at the margin limit pauses the vault**

`Seiz3VaultRemote._preLiquidate` · Confidence: 80 · seen in 3/3 runs · NEW

**Description**
The entry check and the sync check use the same margin limit, so a caller liquidates up to it and the order's trade fee sets `PAUSE_MARGIN`.

**Fix**

```diff
-        if (margin < _requiredMargin(_shortNotional(confirmedShort, pxUsdc) + notional, r)) revert LowMargin();
+        // require more margin at entry than maintenance, so a fee or price tick does not pause the vault
+        if (margin < _requiredMargin(_shortNotional(confirmedShort, pxUsdc) + notional, r) * (BPS + r.marginBufferBps) / BPS) revert LowMargin();
```

---

[80] **15. Activation adds the hedge margin to the share price in one step**

`Seiz3VaultRemote.activateCore` · Confidence: 80 · seen in 3/3 runs · NEW

**Description**
An LP who deposits just before `activateCore` and redeems after it takes part of the HyperCore margin that activation adds to the share price.

**Fix (Option A — validate: baseline at activation; apply the liquidation-before-activation fix first)**:

```diff
         coreFunded = true;
+        coreBaseline = coreUsdc(); // activation must not move the share price; update on every top-up
```

**Fix (Option B — restrict: no outside deposit before activation)**:

```diff
     function maxDeposit(address) public view override returns (uint256) {
+        if (!coreFunded) return 0; // activate before the first outside deposit
```

**Fix (Option C — allow-and-handle: mint the margin to its funder)**:

```diff
         coreFunded = true;
+        _mint(owner(), _convertToShares(coreUsdc(), Math.Rounding.Floor)); // the funder of the HyperCore margin owns its value
```

---

[80] **16. A liquidation spends the USDC that queued LPs wait for**

`Seiz3VaultRemote.onMorphoLiquidate` · Confidence: 80 · seen in 3/3 runs · NEW

**Description**
Any caller of `liquidate` spends idle USDC that queued LPs are owed, because the check reserves only `withdrawReserve`.

**Fix**

```diff
-        if (usdc.balanceOf(address(this)) < repaidAssets + r.withdrawReserve) revert ExceedsIdle();
+        uint256 owedToQueue = _convertToAssets(queuedShares, Math.Rounding.Ceil);
+        if (usdc.balanceOf(address(this)) < repaidAssets + r.withdrawReserve + owedToQueue) revert ExceedsIdle();
```

---

[80] **17. `syncHedge` clears the margin pause after HyperCore closes the short**

`Seiz3VaultRemote.syncHedge` · Confidence: 80 · seen in 2/3 runs · NEW

**Description**
After HyperCore closes the short, any caller of `syncHedge` clears the margin pause and sends a full short that no margin check covers. Deposits open again, and the pending short blocks every sale of the stock.

**Fix**

```diff
-        _checkMargin(actual, corePx, r);
+        _checkMargin(gap < 0 ? target : actual, corePx, r); // margin for the short this call aims at
         if (_isHedged(target, gap, r)) { ... }
+        if (gap < 0 && pauseFlags & PAUSE_MARGIN != 0) {
+            delete pendingHedge; // no short the account cannot carry; unwindStep may sell instead
+            emit HedgeStuck(gap);
+            return;
+        }
         _sendHedge(gap, corePx, tries, r);
     // unwindStep can sell only with the under-hedge-blocks-unwind fix as well
```

---

[75] **18. RiskParams accepts market reports from any caller of the forwarder**

`RiskParams.onReport` · Confidence: 75 · seen in 3/3 runs · NEW

**Description**
Any caller sends a report through the simulation forwarder while `maxReportAge` is above zero, so the caller stops every liquidation and overrides the market flag.

**Fix (Option A — restrict: owner-controlled forwarder)**:

```diff
     // owner, on RiskParams, while CRE is off (never address(0)):
+    riskParams.setForwarderAddress(OWNER_CONTROLLED);
```

**Fix (Option B — validate: feed off by default)**:

```diff
-    uint32 public maxReportAge = 300; // five one-minute cron runs
+    uint32 public maxReportAge; // the feed is off until the owner turns it on
```

---

[75] **19. The hook sells at a price up to 120 seconds old**

`Seiz3HookRemote.quote` · Confidence: 75 · seen in 3/3 runs · NEW

**Description**
The hook prices its ask from the last snapshot, so a buyer who sees a newer HyperCore oracle first buys NVDAx under its value.

**Fix (Option A — restrict: no fill on an old snapshot)**:

```diff
     // Seiz3HookRemote._capacity:
+        if (block.timestamp > gateway.lastSnapshot().observedAt + MAX_FILL_AGE) return 0; // e.g. 10 s; the curve serves the buyer
```

**Fix (Option B — allow-and-handle: widen the ask with the snapshot age)**:

```diff
-            BPS + (open ? s.spreadOpenBps : s.spreadClosedBps),
+            BPS + (open ? s.spreadOpenBps : s.spreadClosedBps) + ageBps, // ageBps grows with block.timestamp - observedAt
```

---

[75] **20. Liquidation before activation leaves the short out of the share price**

`Seiz3VaultRemote._preLiquidate` · Confidence: 75 · seen in 2/3 runs · NEW

**Description**
Any caller can liquidate before `activateCore`, so the share price counts the seized stock but not its short, and early LPs take the price move.

**Fix**

```diff
+        if (!coreFunded) revert CoreAccountMissing(); // the share price counts the hedge account only after activateCore
```

---

[75] **21. A depositor takes most of each HyperCore margin top-up**

`Seiz3VaultRemote.coreUsdc` · Confidence: 75 · seen in 1/3 runs · NEW

**Description**
An attacker who sees a margin top-up on HyperCore deposits before the relayer posts it, then redeems most of the top-up.

**Fix**

```diff
+    uint256 public coreBaseline; // HyperCore USDC that LPs did not fund; also set by the nav-step-on-activation fix
+    function expectCoreTopUp(uint256 amount) external onlyOwner { coreBaseline += amount; } // before the HyperCore transfer
+    function bookCoreTopUp(uint256 amount, address funder) external onlyOwner nonReentrant {
+        uint256 shares = previewDeposit(amount); // priced while the top-up is still left out
+        coreBaseline -= amount;
+        _mint(funder, shares); // the funder owns the top-up; the share price does not step
+    }
     function coreUsdc() public view returns (uint256) {
         if (!coreFunded) return 0;
         uint256 spot = Units.spotWeiToUsdc(gateway.spotBalance(address(this), HedgeLib.USDC_TOKEN).total);
-        return _dexAccountValue() + spot;
+        uint256 v = _dexAccountValue() + spot;
+        return v > coreBaseline ? v - coreBaseline : 0;
     }
```

---

[75] **22. The margin view reports no shortfall while the vault is margin-paused**

`Seiz3VaultRemote.marginShortfall` · Confidence: 75 · seen in 2/3 runs · NEW

**Description**
`marginShortfall` prices the stock, but `_checkMargin` prices the larger short, so the keeper and alerts see no shortfall while deposits and liquidations stay paused.

**Fix**

```diff
     function marginShortfall() external view returns (uint256) {
-        if (inventory == 0) return 0;
         RiskParams.Params memory r = risk.get();
-        uint256 required = _requiredMargin(Units.value(inventory, _corePxUsdc(_oraclePx())), r);
+        // same basis as _checkMargin: the confirmed HyperCore short, not the inventory
+        uint256 required = _requiredMargin(_shortNotional(_confirmedShort(), _corePxUsdc(_oraclePx())), r);
         uint256 have = _dexAccountValue();
     // marginTarget: price max(|short|, inventory) + maxLiquidation on the same basis
```

---

[75] **23. A stopped relayer blocks every LP exit**

`Seiz3VaultRemote.maxWithdraw` · Confidence: 75 · seen in 3/3 runs · NEW

**Description**
`maxWithdraw` reads the gateway, so a relayer outage over 120 seconds blocks every LP exit, even with idle USDC and no stock.

**Fix**

```diff
     function totalAssets() public view override returns (uint256 assets) {
-        assets = usdc.balanceOf(address(this)) + coreUsdc();
+        // while the gateway is stale, value HyperCore USDC at the last fresh reading less a haircut,
+        // so an exit from idle USDC still works; keep deposits closed while stale
+        assets = usdc.balanceOf(address(this)) + (gateway.isFresh() ? coreUsdc() : lastFreshCoreUsdc * (BPS - STALE_HAIRCUT_BPS) / BPS);
```

---

[75] **24. The hook ask sits below the buy-back price cap**

`Seiz3VaultRemote.onHookFill` · Confidence: 75 · seen in 2/3 runs · NEW

**Description**
The hook sells at oracle plus 10 bps and the buy-back pays up to oracle plus 100 bps, so a HyperCore seller takes the gap.

**Fix**

```diff
     // Seiz3HookRemote.quote
         ask = Math.mulDiv(
             Units.pxToUsdc(_oraclePx(), szDecimals),
-            BPS + (open ? s.spreadOpenBps : s.spreadClosedBps),
+            BPS + Math.max(open ? s.spreadOpenBps : s.spreadClosedBps, risk.get().hedgeCapBps),
             BPS,
             Math.Rounding.Ceil
         );
```

---

[75] **25. A saturated retry counter reuses one order id**

`Seiz3VaultRemote.syncHedge` · Confidence: 75 · seen in 3/3 runs · NEW

**Description**
After 255 attempts `tries` stops and every retry reuses one `cloid`, so the relayer skips the order as a duplicate and the hedge never recovers.

**Fix**

```diff
-            tries = p.tries == type(uint8).max ? p.tries : p.tries + 1;
+            if (p.tries == type(uint8).max) { hedgeId = _newHedgeId(); tries = 1; }
+            else { tries = p.tries + 1; }
```

---

[75] **26. An LP exits at the old share price before a loss posts**

`Seiz3VaultRemote.totalAssets` · Confidence: 75 · seen in 1/3 runs · NEW

**Description**
An LP who watches HyperCore redeems at the old share price before the relayer posts a loss, so the other LPs pay that LP's part.

**Fix (Option A — allow-and-handle: exit fee for one heartbeat of price risk)**:

```diff
+    uint16 public exitFeeBps = 10; // one heartbeat of HyperCore price risk; the fee stays with the LPs
+    function previewRedeem(uint256 shares) public view override returns (uint256 a) {
+        a = super.previewRedeem(shares);
+        a -= Math.mulDiv(a, exitFeeBps, BPS, Math.Rounding.Ceil);
+    }
+    function previewWithdraw(uint256 assets) public view override returns (uint256) {
+        return super.previewWithdraw(Math.mulDiv(assets, BPS, BPS - exitFeeBps, Math.Rounding.Ceil));
+    }
```

**Fix (Option B — validate: settle an exit against a later snapshot)**:

```diff
+    mapping(address => uint64) public requestedAt;
     // requestWithdraw, for every exit (the instant path queues too):
+        requestedAt[msg.sender] = uint64(block.timestamp);
     // claimQueued:
+        if (gateway.lastSnapshot().observedAt <= requestedAt[msg.sender]) revert TooEarly();
```

---

[75] **27. A dust tail of stock cannot pass the unwind slippage check**

`Seiz3VaultRemote.unwindStep` · Confidence: 75 · seen in 2/3 runs · NEW

**Description**
A liquidator picks a seized amount with a tail under one Core unit, so `unwindStep` reverts `Slippage` and the vault holds back `withdrawReserve` from LPs.

**Fix (Option A — allow-and-handle: no slippage check on a sale under one cent)**:

```diff
-        if (usdcOut * BPS < Units.value(sold, pxUsdc) * (BPS - r.maxSlippageBps)) revert Slippage();
+        uint256 fair = Units.value(sold, pxUsdc);
+        if (fair >= 10_000 && usdcOut * BPS < fair * (BPS - r.maxSlippageBps)) revert Slippage();
```

**Fix (Option B — validate: stock under one Core unit is flat)**:

```diff
// Seiz3VaultRemote._freeIdle
-        bool exposed = inventory != 0 || confirmedShort != 0 || pendingHedge.delta != 0;
+        bool exposed = Units.toCoreSize(inventory, szDecimals) != 0 || confirmedShort != 0 || pendingHedge.delta != 0;
```

---

[75] **28. The vault cannot sell stock after HyperCore shrinks the short**

`Seiz3VaultRemote.unwindStep` · Confidence: 75 · seen in 1/3 runs · NEW

**Description**
The drift check also rejects a short that is too small, so after HyperCore cuts the short the vault cannot sell the uncovered stock. With no margin left the re-short fails too, so the stock has no exit.

**Fix**

```diff
-        if (_abs(_target() - actual) > r.maxUnhedged) revert HedgeDrift();
-
         uint256 chunk = Math.min(inv, Units.fromCoreSize(r.maxUnhedged, szDecimals));
+        // block a sale only when it leaves the short too large; a sale while the short is too small lowers the risk
+        int64 targetAfter = -int64(Units.toCoreSize(inv - chunk, szDecimals));
+        if (targetAfter - actual > int64(r.maxUnhedged)) revert HedgeDrift();
     // the same one-sided check in onHookFill and Seiz3HookRemote._capacity; it also closes pre-sale-drift-check
```

---

Findings List

| # | Confidence | Title |
|---|---|---|
| 1 | [90] | The live gateway trusts a forwarder that checks no signature |
| 2 | [90] | A hook purchase blocks the vault's next liquidation |
| 3 | [90] | A caller takes the liquidation discount in one transaction |
| 4 | [88] | The share price counts USDC that the vault cannot pay |
| 5 | [85] | A very small liquidation blocks the vault |
| 6 | [85] | A late LP claims before earlier queued LPs |
| 7 | [85] | A very small hook purchase restarts the unwind cooldown |
| 8 | [85] | A hook sale leaves a short twice the allowed drift |
| 9 | [85] | Two sales leave a short twice the allowed drift |
| 10 | [80] | The gateway settles an order against an old position |
| 11 | [80] | The seed script trusts an existing pool price |
| 12 | [80] | The hook accepts a fill below the hedge minimum |
| 13 | [80] | Any caller initializes the hooked pool at any price |
| 14 | [80] | A liquidation at the margin limit pauses the vault |
| 15 | [80] | Activation adds the hedge margin to the share price in one step |
| 16 | [80] | A liquidation spends the USDC that queued LPs wait for |
| 17 | [80] | `syncHedge` clears the margin pause after HyperCore closes the short |
| 18 | [75] | RiskParams accepts market reports from any caller of the forwarder |
| 19 | [75] | The hook sells at a price up to 120 seconds old |
| 20 | [75] | Liquidation before activation leaves the short out of the share price |
| 21 | [75] | A depositor takes most of each HyperCore margin top-up |
| 22 | [75] | The margin view reports no shortfall while the vault is margin-paused |
| 23 | [75] | A stopped relayer blocks every LP exit |
| 24 | [75] | The hook ask sits below the buy-back price cap |
| 25 | [75] | A saturated retry counter reuses one order id |
| 26 | [75] | An LP exits at the old share price before a loss posts |
| 27 | [75] | A dust tail of stock cannot pass the unwind slippage check |
| 28 | [75] | The vault cannot sell stock after HyperCore shrinks the short |

---

## Leads

_Vulnerability trails with concrete code smells where the full exploit path could not be completed in one analysis pass. These are not false positives — they are high-signal leads for manual review. Not scored._

- **A future-dated relayer snapshot hides every true snapshot** — `HyperCoreGateway._post` · seen in 1/3 runs · NEW — Code smells: `_post` accepts an `observedAt` up to 60 seconds ahead and drops each later snapshot with a lower time — A faulty or stolen relayer key dates its snapshots ahead, and the gateway ignores the true ones. This needs the relayer key.
- **A DON snapshot can mix one node's time with another node's position** — `HyperCoreGateway._processReport` · seen in 1/3 runs · NEW — Code smells: the workflow takes a separate median of `observedAt` and of `szi`, and `_post` keeps any newer snapshot after the relayer acknowledgement — `syncHedge` can read an old position with a new time and send a filled order again. CRE is off on the live stack.
- **A large position wraps `rawUsd` negative** — `HyperCoreGateway.accountMarginSummary` · seen in 3/3 runs · NEW — Code smells: `int64(s.ntlPos)` has no range check, and the checked `accountValue ± int64(ntlPos)` can revert every margin read — Only a forged snapshot reaches it, and we found no in-scope caller that reads `rawUsd`.
- **The production forwarder path pins no workflow** — `HyperCoreGateway.onReport` · seen in 1/3 runs · NEW — Code smells: with `CRE_PRODUCTION` set, `DeployRemote` sets the production forwarder, but no script calls `setExpectedWorkflowId` or `setExpectedAuthor` — Any workflow owner on that network can then write snapshots. CRE is off on the live stack, and we did not verify who can deploy a workflow.
- **One relayer key sets the share price and signs the hedge orders** — `HyperCoreGateway.relay` · seen in 1/3 runs · NEW — Code smells: the same hot key posts every snapshot and trades the hedge account, and `relay` puts no bound on `accountValue` — A stolen relayer key sets `totalAssets` and redeems the idle USDC. This is a trusted role, so it is a lead and not a finding.
- **One capacity report applies to every liquidation in its window** — `RiskParams.get` · seen in 1/3 runs · NEW — Code smells: `get()` returns the full reported `hedgeCapacity` until the report is `maxReportAge` old, and no liquidation lowers it — Several liquidations in one window can exceed the capacity that the report gave. The feed is off on the live stack, because `maxReportAge` is 0.
- **The hook fill skips the swap's price limit** — `Seiz3HookRemote.beforeSwap` · seen in 2/3 runs · NEW — Code smells: `_fill` takes the whole amount, so `amountToSwap == 0` and `Pool.swap` returns before it checks `sqrtPriceLimitX96` — A buyer paid 2.86% above its limit in a test. The USDC goes to the vault and no attacker profits, so this stays a lead.
- **The hook ask ignores the mark price** — `Seiz3HookRemote.quote` · seen in 1/3 runs · NEW — Code smells: the ask uses `oraclePx`, while the buy-back fills near `markPx`, which is in the same snapshot — When the mark is above the ask, each fill lowers the true value while the share price rises. We did not measure how often this happens.
- **The margin check ignores isolated margin** — `Seiz3VaultRemote._checkMargin` · seen in 1/3 runs · NEW — Code smells: the check uses the whole xyz `accountValue`, the gateway reports `isIsolated: true`, and nothing sets the account leverage — HyperCore liquidates an isolated short on its own margin. We did not verify the hedge account's leverage on xyz:NVDA.
- **Dust stock keeps the withdrawal reserve locked** — `Seiz3VaultRemote._freeIdle` · seen in 1/3 runs · NEW — Code smells: `exposed` tests `inventory != 0` on the raw amount, but `_isHedged` and `_target` treat less than one Core unit as zero — LPs cannot withdraw the last `withdrawReserve` USDC until a caller sells the dust. The `dust-unwind-slippage-revert` finding shows a tail that `unwindStep` cannot sell.
- **A last short below $10 can keep the vault paused** — `Seiz3VaultRemote._isHedged` · seen in 3/3 runs · NEW — Code smells: `target == 0` needs `gap == 0`, `unpause` does not clear `pendingHedge`, and the buyer picks the size of the last hook fill — The keeper's own last unwind, or a buyer, can leave a final reduce-only buy below $10. Test one small close on HyperCore testnet before treating this as live.
- **A liquidation does not check the HyperCore mark price** — `Seiz3VaultRemote._preLiquidate` · seen in 1/3 runs · NEW — Code smells: `_preLiquidate` compares the Morpho oracle with the HyperCore oracle only, and the hedge IOC floor is 1% under the oracle — When the xyz:NVDA book trades more than 1% under the oracle, the vault buys stock that its short order cannot hedge. We did not measure that gap on testnet.
- **The liquidation path ignores a short that HyperCore closed** — `Seiz3VaultRemote._preLiquidate` · seen in 3/3 runs · NEW — Code smells: the margin check uses the stored `confirmedShort`, and the keeper's `riskCalc.ts` calls `syncHedge` only when an order is pending or a pause flag is set — After HyperCore liquidates the short, no on-chain step sees the gap until the next liquidation. We did not measure how long the vault stays unhedged.
- **A liquidation uses a HyperCore price up to two minutes old** — `Seiz3VaultRemote._preLiquidate` · seen in 1/3 runs · NEW — Code smells: the band check and `DiscountTooLow` value the seizure at `gateway.oraclePx`, which `maxStateAge` lets be 120 seconds old — A fast drop makes the vault pay too much for stock, and the 1% hedge floor then misses. We did not prove a Morpho oracle that lags with it.
- **The hedge order is public before it reaches HyperCore** — `Seiz3VaultRemote._sendHedge` · seen in 1/3 runs · NEW — Code smells: `OrderRequested` shows side, size and the 1% limit on Base before the relayer sends the IOC — A trader who triggers the order can fill it at the cap on the thin xyz:NVDA book. We did not check the book depth.
- **Two vaults can share one hedge account** — `Seiz3VaultRemote.activateCore` · seen in 1/3 runs · NEW — Code smells: `activateCore` checks only `coreUserExists` and does not require a flat account, and `base-stack.sh` reuses one `HEDGE` key — A second vault counts the first vault's margin, and any caller of its `syncHedge` closes the first vault's short. We did not confirm that operators reuse the account.
- **Spot USDC may be counted twice** — `Seiz3VaultRemote.coreUsdc` · seen in 2/3 runs · NEW — Code smells: `coreUsdc` adds the DEX `accountValue` to the spot USDC `total` — If HyperCore's `accountValue` already includes spot USDC, the same USDC counts twice. We did not verify how HyperCore reports it.
- **`maxDeposit` allows a deposit that reverts** — `Seiz3VaultRemote.maxDeposit` · seen in 2/3 runs · NEW — Code smells: `maxDeposit` and `maxMint` check only `pauseFlags`, while `totalAssets` reverts on an old snapshot — An integrator that trusts `maxDeposit` fails. No funds are lost.
- **The owner pause leaves redeem open** — `Seiz3VaultRemote.maxRedeem` · seen in 2/3 runs · NEW — Code smells: `maxWithdraw`, `maxRedeem`, `requestWithdraw` and `claimQueued` ignore `PAUSE_OWNER` — An attacker who forged the share price still redeems after the owner pauses. The README says a pause stops only liquidations and deposits, so open exits are intended.
- **A stock split changes the NVDAx balance but not `inventory`** — `Seiz3VaultRemote.onMorphoLiquidate` · seen in 1/3 runs · NEW — Code smells: `inventory` is a stored amount that sets the hedge size, the share price and `rescue` — Real xStocks change balances through a multiplier. We did not confirm the EVM xStocks `balanceOf`, and the live token is MockNVDAx.
- **No owner call clears a stuck pending hedge** — `Seiz3VaultRemote.syncHedge` · seen in 2/3 runs · NEW — Code smells: only a confirmed `syncHedge` deletes `pendingHedge`, `unpause` does not clear it, and `setRelayer(address(0))` is a documented mode in which no order is acknowledged — A buy-back that HyperCore always rejects blocks every liquidation and unwind, even after `unpause`. A mock with a $10 minimum shows it, but we did not verify that HyperCore rejects a reduce-only close under $10.
- **The owner pause does not stop `syncHedge`** — `Seiz3VaultRemote.syncHedge` · seen in 2/3 runs · NEW — Code smells: `unwindStep` and `onHookFill` check `PAUSE_OWNER`, and `syncHedge` checks no pause flag — Any caller queues new HyperCore orders after the owner calls `pause`. With a true snapshot the order restores the hedge, so the harm needs a wrong snapshot, such as one from the open forwarder.
- **`syncHedge` prices a new order from the gateway oracle alone** — `Seiz3VaultRemote.syncHedge` · seen in 1/3 runs · NEW — Code smells: the drift branch calls `_sendHedge(gap, _oraclePx(), …)` and compares that price with no second source — A wrong snapshot becomes a real HyperCore trade. We proved it only with a forged snapshot through the open forwarder.
- **The share price moves with the mark/oracle gap** — `Seiz3VaultRemote.totalAssets` · seen in 2/3 runs · NEW — Code smells: inventory is valued at `oraclePx`, while the short's uPnL inside `accountValue` follows the mark; each 1% of gap moves the share price by about 78 USDC — We did not prove that a caller can move the HIP-3 mark on the thin testnet book.
- **The share price ignores the cost of selling the stock** — `Seiz3VaultRemote.totalAssets` · seen in 1/3 runs · NEW — Code smells: `totalAssets` values `inventory` at the oracle, while `unwindStep` accepts 1% less and the buy-back pays up to 1% more — An LP who exits first leaves the whole unwind loss to the LPs who stay. We did not prove that unwinds sell under the oracle on average.
- **The share price ignores an NVDAx multiplier change** — `Seiz3VaultRemote.totalAssets` · seen in 1/3 runs · NEW — Code smells: the vault never reads its own NVDAx balance — A 10:1 split cuts the stock value to one tenth, and the extra tokens leave only through `rescue`. We did not verify the issuer's contract.
- **The oracle band is wider than the slippage limit** — `Seiz3VaultRemote.unwindStep` · seen in 1/3 runs · NEW — Code smells: `oracleBandBps` is 150, but `maxSlippageBps` is 100 and the pool fee takes 0.3% more — `unwindStep` reverts `Slippage` when the pool is 0.7% to 1.5% under the oracle. The owner sets these values, so this can be a setting and not a code defect.

---

> ⚠️ This review was performed by an AI assistant. AI analysis can never verify the complete absence of vulnerabilities and no guarantee of security is given. Team security reviews, bug bounty programs, and on-chain monitoring are strongly recommended. For a consultation regarding your projects' security, visit [https://www.pashov.com](https://www.pashov.com)
