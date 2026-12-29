# Run 1 — solidity-auditor

<!--RUN pass=1 of=3 stamp=20261223-030250 sha=515033f agents=12/12-->

Pass 1 of 3 · 2026-12-23 · `515033f` · 12/12 agents returned.

## Findings

<!--F key=seiz3vaultremote|liquidate|jit-share-dilution conf=90 kind=FINDING agents=12-->

[90] **A caller takes the liquidation discount in one transaction**

`Seiz3VaultRemote.liquidate` · Confidence: 90

**Description**
The vault adds the full discount to the share price at once, so a caller who deposits, liquidates and redeems in one transaction takes it from the LPs.

**Fix**

```diff
+    uint256 public constant SHARE_LOCK = 1 days;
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

<!--/F-->

<!--F key=hypercoregateway|onreport|unauthenticated-forwarder conf=88 kind=FINDING agents=10-->

[88] **The live gateway trusts a forwarder that checks no signature**

`HyperCoreGateway.onReport` · Confidence: 88

**Description**
The gateway pins only the simulation forwarder and no workflow identity, so a report the forwarder relays sets the price and account value the vault reads.

**Fix**

```diff
     // deploy-time, on the gateway and on RiskParams:
+    gateway.setExpectedAuthor(DON_WORKFLOW_OWNER);
+    gateway.setExpectedWorkflowId(WORKFLOW_ID);
     // while CRE is off, point the forwarder at an address the owner controls (never address(0)):
+    gateway.setForwarderAddress(OWNER_CONTROLLED);
```

<!--/F-->

<!--F key=seiz3vaultremote|totalassets|unredeemable-assets-in-nav conf=88 kind=FINDING agents=12-->

[88] **The share price counts USDC that the vault cannot pay**

`Seiz3VaultRemote.totalAssets` · Confidence: 88

**Description**
The share price includes HyperCore USDC that no function returns, so early LPs take the idle USDC and the last LPs cannot redeem.

**Fix**

```diff
+    uint256 public coreBaseline; // operator margin on HyperCore, never owed to LPs
     function totalAssets() public view override returns (uint256 assets) {
         assets = usdc.balanceOf(address(this)) + coreUsdc();
         uint256 inv = inventory;
         if (inv != 0) assets += Units.value(inv, _corePxUsdc(_oraclePx()));
+        assets = assets > coreBaseline ? assets - coreBaseline : 0;
     }
```

<!--/F-->

<!--F key=seiz3vaultremote|-preliquidate|dust-liquidation-blocks-vault conf=85 kind=FINDING agents=9-->

[85] **A very small liquidation blocks the vault**

`Seiz3VaultRemote._preLiquidate` · Confidence: 85

**Description**
The only size floor is `sz != 0`, so any caller liquidates 0.001 NVDAx to fill the one hedge slot, and every larger liquidation and sale reverts until the next sync.

**Fix**

```diff
         uint256 notional = Units.value(seized, pxUsdc);
+        if (notional < MIN_HEDGE_NOTIONAL) revert ZeroSize(); // e.g. 12e6, above HyperCore's $10 minimum
         if (notional > r.maxLiquidation) revert OverCap();
```

<!--/F-->

<!--F key=seiz3vaultremote|onhookfill|dust-fill-cooldown-reset conf=85 kind=FINDING agents=9-->

[85] **A very small hook purchase restarts the unwind cooldown**

`Seiz3VaultRemote.onHookFill` · Confidence: 85

**Description**
Any buyer of 0.001 NVDAx restarts the cooldown and fills the hedge slot, so `unwindStep` and `liquidate` revert for every caller.

**Fix**

```diff
+        uint64 previousUnwind = lastUnwindAt;
         _afterSale(inv, sold, actual, corePx, r);
+        lastUnwindAt = previousUnwind; // only unwindStep starts the cooldown
         emit Unwound(sold, usdcIn);
```

<!--/F-->

<!--F key=seiz3vaultremote|unwindstep|pre-sale-drift-check conf=82 kind=FINDING agents=1-->

[82] **Two sales leave a short twice the allowed drift**

`Seiz3VaultRemote.unwindStep` · Confidence: 82

**Description**
The vault checks the hedge gap before a sale, not after, so two sales of `maxUnhedged` each leave a short two times `maxUnhedged` over the inventory.

**Fix**

```diff
-        uint256 chunk = Math.min(inv, Units.fromCoreSize(r.maxUnhedged, szDecimals));
+        uint256 chunk = Math.min(inv, Units.fromCoreSize(r.maxUnhedged / 2, szDecimals));
```

<!--/F-->

<!--F key=seiz3vaultremote|activatecore|nav-step-on-activation conf=80 kind=FINDING agents=9-->

[80] **Activation adds the hedge margin to the share price in one step**

`Seiz3VaultRemote.activateCore` · Confidence: 80

**Description**
An LP who deposits before `activateCore` or a margin top-up takes part of that margin from the idle USDC of other LPs.

**Fix**

```diff
         coreFunded = true;
+        coreBaseline = coreUsdc(); // activation must not move the share price; update on every top-up
```

<!--/F-->

<!--F key=seiz3hookremote|-fill|dust-fill-blocks-vault conf=80 kind=FINDING agents=5-->

[80] **The hook accepts a fill below the hedge minimum**

`Seiz3HookRemote._fill` · Confidence: 80

**Description**
The hook rejects only a zero amount, so a buyer of one size unit makes the vault queue a buy-back that HyperCore rejects and sets the pending hedge.

**Fix**

```diff
         uint256 usdcIn = Math.mulDiv(nvdaxOut, ask, 1e18, Math.Rounding.Ceil);
+        if (usdcIn < MIN_FILL_USDC) return BeforeSwapDeltaLibrary.ZERO_DELTA; // e.g. 12e6; the curve serves the rest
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

<!--F key=hypercoregateway|-post|same-second-ack conf=78 kind=FINDING agents=11-->

[78] **The gateway settles an order against an old position**

`HyperCoreGateway._post` · Confidence: 78

**Description**
The gateway keeps the acknowledgement but drops its snapshot when two snapshots share one second, so `syncHedge` reads the old position and sends the same short twice.

**Fix**

```diff
+        bool newAck = fromRelayer && s.executedNonce > executedNonce; // before executedNonce is updated
         if (fromRelayer && s.executedNonce > executedNonce) {
@@
-        if (s.observedAt <= latest) {
+        if (s.observedAt < latest || (s.observedAt == latest && !newAck)) {
```

<!--/F-->

<!--F key=seiz3vaultremote|synchedge|cloid-reuse-after-saturation conf=75 kind=FINDING agents=3-->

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

<!--F key=seedpool|-ensureinitialized|unchecked-pool-init-price conf=60 kind=FINDING agents=3-->

[60] **The seed script trusts an existing pool price**

`SeedPool._ensureInitialized` · Confidence: 60

**Description**
The script adds liquidity at any existing pool price, so a caller who initializes the pool first could pair the seed against a false price; one agent showed the attacker only round-trips its own tokens, so no net drain was proven.

<!--/F-->

## Leads

<!--F key=seiz3vaultremote|-ishedged|sub-minimum-final-hedge kind=LEAD agents=4-->

- **A last short below $10 can keep the vault paused** — `Seiz3VaultRemote._isHedged` — Code smells: `target == 0` needs `gap == 0`, and `unpause` does not clear `pendingHedge` — A final close under HyperCore's $10 minimum may be rejected. Third-party docs say a reduce-only order that fully closes a position is exempt, so test one small close on HyperCore testnet before treating this as live.

<!--/F-->

<!--F key=seiz3vaultremote|totalassets|mark-oracle-basis kind=LEAD agents=2-->

- **The share price moves with the mark/oracle gap** — `Seiz3VaultRemote.totalAssets` — Code smells: inventory is valued at `oraclePx`, while the short's uPnL inside `accountValue` follows `markPx`, which the vault never reads — A gap between the two moves a hedged vault's share price. We did not measure the cost to move the mark price.

<!--/F-->

<!--F key=seiz3hookremote|quote|old-oracle-fill kind=LEAD agents=7-->

- **The hook sells at a price up to 120 seconds old** — `Seiz3HookRemote.quote` — Code smells: `maxStateAge` is 120 s and the open spread is 10 bps — A buyer can take stock at an old price after the market rises. We did not prove profit after pool fees.

<!--/F-->

<!--F key=seiz3vaultremote|onmorpholiquidate|queued-withdrawals-not-reserved kind=LEAD agents=6-->

- **A liquidation can spend the USDC of queued LPs** — `Seiz3VaultRemote.onMorphoLiquidate` — Code smells: the idle check subtracts only `withdrawReserve`, while `instantLiquidity` subtracts what queued LPs are owed — Queued LPs wait longer for payment. We did not prove a permanent loss, since later sales return the USDC.

<!--/F-->

<!--F key=seiz3vaultremote|-preliquidate|missing-hedge-drift-check kind=LEAD agents=3-->

- **The liquidation margin check ignores unhedged stock** — `Seiz3VaultRemote._preLiquidate` — Code smells: the margin check uses `confirmedShort + notional`, not `inventory + notional` — The check can accept too little margin while a short has not landed. `maxUnhedged` bounds the amount, so we did not prove a loss.

<!--/F-->

<!--F key=seiz3vaultremote|coreusdc|spot-perp-double-count kind=LEAD agents=1-->

- **Spot USDC may be counted twice** — `Seiz3VaultRemote.coreUsdc` — Code smells: `coreUsdc` adds the DEX `accountValue` to the spot USDC `total`, and the relayer sends `total`, not `total − hold` — In a HyperCore mode that shares spot USDC as perp margin the same USDC is counted twice. We did not verify the account mode.

<!--/F-->

<!--F key=hypercoregateway|accountmarginsummary|unsafe-int-cast kind=LEAD agents=1-->

- **A large position wraps `rawUsd` negative** — `HyperCoreGateway.accountMarginSummary` — Code smells: `int64(s.ntlPos)` casts a uint64 with no bound — Above int64 max the field wraps. No in-scope caller reads `rawUsd` today, so it is dead unless a future consumer reads it.

<!--/F-->

<!--F key=riskparams|onreport|unpinned-report-author kind=LEAD agents=3-->

- **RiskParams trusts the same unpinned forwarder** — `RiskParams.onReport` — Code smells: the forwarder is the simulation one, with no expected author or workflow id — A false report could set the caps, but the live `maxReportAge` is 0, so RiskParams ignores every report today. Pin it before re-enabling the feed.

<!--/F-->

<!--F key=seiz3vaultremote|maxwithdraw|stale-gateway-blocks-exit kind=LEAD agents=2-->

- **A stopped relayer blocks every LP exit** — `Seiz3VaultRemote.maxWithdraw` — Code smells: `totalAssets` reverts on an old snapshot, and `coreFunded` has no off switch — Every exit reverts 120 seconds after the last snapshot, even for idle USDC. The owner can raise `maxStateAge` or set a new relayer, so the lock is not permanent.

<!--/F-->
