# Run 2 — solidity-auditor

<!--RUN pass=2 of=3 stamp=20261223-030250 sha=515033f agents=12/12-->

Pass 2 of 3 · 2026-12-23 · `515033f` · 12/12 agents returned.

## Findings

<!--F key=seiz3vaultremote|liquidate|jit-share-dilution conf=90 kind=FINDING agents=7-->

[90] **A caller takes the liquidation discount in one transaction**

`Seiz3VaultRemote.liquidate` · Confidence: 90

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

<!--/F-->

<!--F key=hypercoregateway|onreport|unauthenticated-forwarder conf=90 kind=FINDING agents=8-->

[90] **The live gateway trusts a forwarder that checks no signature**

`HyperCoreGateway.onReport` · Confidence: 90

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

<!--/F-->

<!--F key=seiz3vaultremote|totalassets|unredeemable-assets-in-nav conf=88 kind=FINDING agents=2-->

[88] **The share price counts USDC that the vault cannot pay**

`Seiz3VaultRemote.totalAssets` · Confidence: 88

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

<!--/F-->

<!--F key=seiz3vaultremote|-preliquidate|dust-liquidation-blocks-vault conf=85 kind=FINDING agents=1-->

[85] **A very small liquidation blocks the vault**

`Seiz3VaultRemote._preLiquidate` · Confidence: 85

**Description**
Any caller makes the vault liquidate 0.001 NVDAx to fill the one hedge slot, so the keeper's liquidation reverts and the caller keeps the bonus.

**Fix**

```diff
         uint256 notional = Units.value(seized, pxUsdc);
+        if (notional < MIN_HEDGE_NOTIONAL) revert ZeroSize(); // e.g. 12e6, above HyperCore's $10 minimum
         if (notional > r.maxLiquidation) revert OverCap();
```

<!--/F-->

<!--F key=seiz3vaultremote|onhookfill|dust-fill-cooldown-reset conf=85 kind=FINDING agents=2-->

[85] **A very small hook purchase restarts the unwind cooldown**

`Seiz3VaultRemote.onHookFill` · Confidence: 85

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

<!--/F-->

<!--F key=seiz3vaultremote|unwindstep|pre-sale-drift-check conf=82 kind=FINDING agents=6-->

[82] **Two sales leave a short twice the allowed drift**

`Seiz3VaultRemote.unwindStep` · Confidence: 82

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

<!--/F-->

<!--F key=seiz3vaultremote|onhookfill|pre-sale-drift-check conf=80 kind=FINDING agents=7-->

[80] **A hook sale leaves a short twice the allowed drift**

`Seiz3VaultRemote.onHookFill` · Confidence: 80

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

<!--/F-->

<!--F key=seiz3vaultremote|activatecore|nav-step-on-activation conf=80 kind=FINDING agents=4-->

[80] **Activation adds the hedge margin to the share price in one step**

`Seiz3VaultRemote.activateCore` · Confidence: 80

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

<!--/F-->

<!--F key=seiz3hookremote|-fill|dust-fill-blocks-vault conf=80 kind=FINDING agents=2-->

[80] **The hook accepts a fill below the hedge minimum**

`Seiz3HookRemote._fill` · Confidence: 80

**Description**
The hook rejects only a zero amount, so a buyer of one size unit makes the vault queue a buy-back that HyperCore rejects and sets the pending hedge.

**Fix**

```diff
         uint256 usdcIn = Math.mulDiv(nvdaxOut, ask, 1e18, Math.Rounding.Ceil);
+        if (usdcIn < MIN_FILL_USDC) return BeforeSwapDeltaLibrary.ZERO_DELTA; // e.g. 12e6; the curve serves the rest
+        // also refuse a fill that leaves a final short below the HyperCore minimum
```

<!--/F-->

<!--F key=seiz3vaultremote|claimqueued|withdrawal-queue-bypass conf=80 kind=FINDING agents=5-->

[80] **A late LP claims before earlier queued LPs**

`Seiz3VaultRemote.claimQueued` · Confidence: 80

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

<!--/F-->

<!--F key=hypercoregateway|-post|same-second-ack conf=80 kind=FINDING agents=4-->

[80] **The gateway settles an order against an old position**

`HyperCoreGateway._post` · Confidence: 80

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

<!--/F-->

<!--F key=seedpool|-ensureinitialized|unchecked-pool-init-price conf=80 kind=FINDING agents=4-->

[80] **The seed script trusts an existing pool price**

`SeedPool._ensureInitialized` · Confidence: 80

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

<!--/F-->

<!--F key=seiz3vaultremote|-preliquidate|fill-blocks-liquidation conf=80 kind=FINDING agents=1-->

[80] **A hook purchase blocks the vault's next liquidation**

`Seiz3VaultRemote._preLiquidate` · Confidence: 80

**Description**
Any buyer buys 0.001 NVDAx through the hook to set a pending buy-back, so the vault's liquidation reverts and the buyer keeps the Morpho bonus.

**Fix**

```diff
-        if (pendingHedge.delta != 0) revert HedgePending();
+        // a pending reduce-only buy-back (delta > 0) does not block a liquidation; syncHedge hedges to target
+        // a minimum fill size does not fix this: the buyer pays $10 for $9.9 of stock to block a 270 USDC bonus
+        if (pendingHedge.delta < 0) revert HedgePending();
```

<!--/F-->

<!--F key=seiz3vaultremote|-preliquidate|entry-equals-maintenance-margin conf=78 kind=FINDING agents=1-->

[78] **A liquidation at the margin limit pauses the vault**

`Seiz3VaultRemote._preLiquidate` · Confidence: 78

**Description**
The entry check and the sync check use the same margin limit, so a caller liquidates up to it and the order's trade fee sets `PAUSE_MARGIN`.

**Fix**

```diff
-        if (margin < _requiredMargin(_shortNotional(confirmedShort, pxUsdc) + notional, r)) revert LowMargin();
+        // require more margin at entry than maintenance, so a fee or price tick does not pause the vault
+        if (margin < _requiredMargin(_shortNotional(confirmedShort, pxUsdc) + notional, r) * (BPS + r.marginBufferBps) / BPS) revert LowMargin();
```

<!--/F-->

<!--F key=seiz3vaultremote|synchedge|cloid-reuse-after-saturation conf=75 kind=FINDING agents=1-->

[75] **A saturated retry counter reuses one order id**

`Seiz3VaultRemote.syncHedge` · Confidence: 75

**Description**
After 255 attempts `tries` stops and every retry reuses one `cloid`, so the relayer skips the order as a duplicate and the hedge never recovers.

**Fix**

```diff
-            tries = p.tries == type(uint8).max ? p.tries : p.tries + 1;
+            if (p.tries == type(uint8).max) { hedgeId = _newHedgeId(); tries = 1; }
+            else { tries = p.tries + 1; }
```

<!--/F-->

<!--F key=seiz3vaultremote|-preliquidate|liquidation-before-activation conf=75 kind=FINDING agents=8-->

[75] **Liquidation before activation leaves the short out of the share price**

`Seiz3VaultRemote._preLiquidate` · Confidence: 75

**Description**
Any caller can liquidate before `activateCore`, so the share price counts the seized stock but not its short, and early LPs take the price move.

**Fix**

```diff
+        if (!coreFunded) revert CoreAccountMissing(); // the share price counts the hedge account only after activateCore
```

<!--/F-->

<!--F key=riskparams|onreport|unpinned-report-author conf=75 kind=FINDING agents=8-->

[75] **RiskParams accepts market reports from any caller of the forwarder**

`RiskParams.onReport` · Confidence: 75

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

<!--/F-->

<!--F key=seiz3vaultremote|onmorpholiquidate|queued-withdrawals-not-reserved conf=75 kind=FINDING agents=4-->

[75] **A liquidation spends the USDC that queued LPs wait for**

`Seiz3VaultRemote.onMorphoLiquidate` · Confidence: 75

**Description**
Any caller of `liquidate` spends idle USDC that queued LPs are owed, because the check reserves only `withdrawReserve`.

**Fix**

```diff
-        if (usdc.balanceOf(address(this)) < repaidAssets + r.withdrawReserve) revert ExceedsIdle();
+        uint256 owedToQueue = _convertToAssets(queuedShares, Math.Rounding.Ceil);
+        if (usdc.balanceOf(address(this)) < repaidAssets + r.withdrawReserve + owedToQueue) revert ExceedsIdle();
```

<!--/F-->

<!--F key=seiz3vaultremote|onhookfill|hook-spread-below-buyback-cap conf=75 kind=FINDING agents=2-->

[75] **The hook ask sits below the buy-back price cap**

`Seiz3VaultRemote.onHookFill` · Confidence: 75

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

<!--/F-->

<!--F key=seiz3vaultremote|marginshortfall|margin-view-mismatch conf=75 kind=FINDING agents=3-->

[75] **The margin view reports no shortfall while the vault is margin-paused**

`Seiz3VaultRemote.marginShortfall` · Confidence: 75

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

<!--/F-->

<!--F key=seiz3hookremote|quote|old-oracle-fill conf=75 kind=FINDING agents=1-->

[75] **The hook sells at a price up to 120 seconds old**

`Seiz3HookRemote.quote` · Confidence: 75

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

<!--/F-->

<!--F key=seiz3vaultremote|maxwithdraw|stale-gateway-blocks-exit conf=75 kind=FINDING agents=4-->

[75] **A stopped relayer blocks every LP exit**

`Seiz3VaultRemote.maxWithdraw` · Confidence: 75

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

<!--/F-->

## Leads

<!--F key=seiz3vaultremote|synchedge|owner-pause-bypass kind=LEAD agents=3-->

- **The owner pause does not stop `syncHedge`** — `Seiz3VaultRemote.syncHedge` — Code smells: `unwindStep` and `onHookFill` check `PAUSE_OWNER`, and `syncHedge` checks no pause flag — Any caller queues new HyperCore orders after the owner calls `pause`. With a true snapshot the order restores the hedge, so the harm needs a wrong snapshot, such as one from the open forwarder.

<!--/F-->

<!--F key=seiz3vaultremote|maxredeem|owner-pause-not-enforced kind=LEAD agents=2-->

- **The owner pause leaves redeem open** — `Seiz3VaultRemote.maxRedeem` — Code smells: `maxWithdraw`, `maxRedeem`, `requestWithdraw` and `claimQueued` ignore `PAUSE_OWNER` — An attacker who forged the share price still redeems after the owner pauses. The README says a pause stops only liquidations and deposits, so open exits are intended.

<!--/F-->

<!--F key=seiz3vaultremote|maxdeposit|erc4626-max-mismatch kind=LEAD agents=3-->

- **`maxDeposit` allows a deposit that reverts** — `Seiz3VaultRemote.maxDeposit` — Code smells: `maxDeposit` and `maxMint` check only `pauseFlags`, while `totalAssets` reverts on an old snapshot — An integrator that trusts `maxDeposit` fails. No funds are lost.

<!--/F-->

<!--F key=seiz3vaultremote|synchedge|no-pending-hedge-escape kind=LEAD agents=2-->

- **No owner call clears a stuck pending hedge** — `Seiz3VaultRemote.syncHedge` — Code smells: only a confirmed `syncHedge` deletes `pendingHedge`, `unpause` does not clear it, and `setRelayer(address(0))` is a documented mode in which no order is acknowledged — A buy-back that HyperCore always rejects blocks every liquidation and unwind, even after `unpause`. A mock with a $10 minimum shows it, but we did not verify that HyperCore rejects a reduce-only close under $10.

<!--/F-->

<!--F key=seiz3vaultremote|synchedge|resync-without-margin kind=LEAD agents=2-->

- **`syncHedge` sends a larger short after it flags low margin** — `Seiz3VaultRemote.syncHedge` — Code smells: `_checkMargin` sets `PAUSE_MARGIN`, then the same call runs `_sendHedge(gap)` with `gap < 0` — The order aims at 7,817 USDC of notional on 1,000 USDC of margin. We did not prove that HyperCore accepts it.

<!--/F-->

<!--F key=seiz3vaultremote|-checkmargin|isolated-margin-not-modelled kind=LEAD agents=1-->

- **The margin check ignores isolated margin** — `Seiz3VaultRemote._checkMargin` — Code smells: the check uses the whole xyz `accountValue`, the gateway reports `isIsolated: true`, and nothing sets the account leverage — HyperCore liquidates an isolated short on its own margin. We did not verify the hedge account's leverage on xyz:NVDA.

<!--/F-->

<!--F key=seiz3vaultremote|unwindstep|dust-unwind-slippage-revert kind=LEAD agents=1-->

- **Stock dust makes `unwindStep` revert** — `Seiz3VaultRemote.unwindStep` — Code smells: `usdcOut` rounds down to whole USDC units, so a sale worth 1 to 50 units fails `maxSlippageBps` — Hook fills leave stock below one Core unit, and the vault then holds back `withdrawReserve` from LPs. A later sale or price move clears it.

<!--/F-->

<!--F key=seiz3vaultremote|-ishedged|sub-minimum-final-hedge kind=LEAD agents=2-->

- **A last short below $10 can keep the vault paused** — `Seiz3VaultRemote._isHedged` — Code smells: `target == 0` needs `gap == 0`, `unpause` does not clear `pendingHedge`, and the buyer picks the size of the last hook fill — The keeper's own last unwind, or a buyer, can leave a final reduce-only buy below $10. Test one small close on HyperCore testnet before treating this as live.

<!--/F-->

<!--F key=seiz3vaultremote|activatecore|shared-hedge-account kind=LEAD agents=1-->

- **Two vaults can share one hedge account** — `Seiz3VaultRemote.activateCore` — Code smells: `activateCore` checks only `coreUserExists` and does not require a flat account, and `base-stack.sh` reuses one `HEDGE` key — A second vault counts the first vault's margin, and any caller of its `syncHedge` closes the first vault's short. We did not confirm that operators reuse the account.

<!--/F-->

<!--F key=seiz3vaultremote|onmorpholiquidate|rebasing-collateral-cached-inventory kind=LEAD agents=1-->

- **A stock split changes the NVDAx balance but not `inventory`** — `Seiz3VaultRemote.onMorphoLiquidate` — Code smells: `inventory` is a stored amount that sets the hedge size, the share price and `rescue` — Real xStocks change balances through a multiplier. We did not confirm the EVM xStocks `balanceOf`, and the live token is MockNVDAx.

<!--/F-->

<!--F key=seiz3vaultremote|totalassets|rebasing-inventory kind=LEAD agents=1-->

- **The share price ignores an NVDAx multiplier change** — `Seiz3VaultRemote.totalAssets` — Code smells: the vault never reads its own NVDAx balance — A 10:1 split cuts the stock value to one tenth, and the extra tokens leave only through `rescue`. We did not verify the issuer's contract.

<!--/F-->

<!--F key=seiz3vaultremote|totalassets|mark-oracle-basis kind=LEAD agents=2-->

- **The share price moves with the mark/oracle gap** — `Seiz3VaultRemote.totalAssets` — Code smells: inventory is valued at `oraclePx`, while the short's uPnL inside `accountValue` follows the mark; each 1% of gap moves the share price by about 78 USDC — We did not prove that a caller can move the HIP-3 mark on the thin testnet book.

<!--/F-->

<!--F key=seiz3hookremote|beforeswap|ignored-price-limit kind=LEAD agents=2-->

- **The hook fill skips the swap's price limit** — `Seiz3HookRemote.beforeSwap` — Code smells: `_fill` takes the whole amount, so `amountToSwap == 0` and `Pool.swap` returns before it checks `sqrtPriceLimitX96` — A buyer paid 2.86% above its limit in a test. The USDC goes to the vault and no attacker profits, so this stays a lead.

<!--/F-->

<!--F key=seiz3hookremote|quote|ask-ignores-mark kind=LEAD agents=1-->

- **The hook ask ignores the mark price** — `Seiz3HookRemote.quote` — Code smells: the ask uses `oraclePx`, while the buy-back fills near `markPx`, which is in the same snapshot — When the mark is above the ask, each fill lowers the true value while the share price rises. We did not measure how often this happens.

<!--/F-->

<!--F key=hypercoregateway|accountmarginsummary|unsafe-int-cast kind=LEAD agents=2-->

- **A large position wraps `rawUsd` negative** — `HyperCoreGateway.accountMarginSummary` — Code smells: `int64(s.ntlPos)` has no range check, and the checked `accountValue ± int64(ntlPos)` can revert every margin read — Only a forged snapshot reaches it, and we found no in-scope caller that reads `rawUsd`.

<!--/F-->

<!--F key=seiz3vaultremote|-sendhedge|public-order-front-run kind=LEAD agents=1-->

- **The hedge order is public before it reaches HyperCore** — `Seiz3VaultRemote._sendHedge` — Code smells: `OrderRequested` shows side, size and the 1% limit on Base before the relayer sends the IOC — A trader who triggers the order can fill it at the cap on the thin xyz:NVDA book. We did not check the book depth.

<!--/F-->

<!--F key=seiz3vaultremote|-preliquidate|missing-hedge-drift-check kind=LEAD agents=1-->

- **The liquidation margin check ignores unhedged stock** — `Seiz3VaultRemote._preLiquidate` — Code smells: the margin check uses `confirmedShort + notional`, not `target + notional` — We did not find a size at which the error stops a needed liquidation or passes an unsafe one.

<!--/F-->

<!--F key=seiz3vaultremote|coreusdc|spot-perp-double-count kind=LEAD agents=1-->

- **Spot USDC may be counted twice** — `Seiz3VaultRemote.coreUsdc` — Code smells: `coreUsdc` adds the DEX `accountValue` to the spot USDC `total` — If HyperCore's `accountValue` already includes spot USDC, the same USDC counts twice. We did not verify how HyperCore reports it.

<!--/F-->
