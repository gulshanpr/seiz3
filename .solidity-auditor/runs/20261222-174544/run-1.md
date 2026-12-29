# Run 1 — solidity-auditor

<!--RUN pass=1 of=1 stamp=20261222-174544 sha=552022b agents=12/12-->

Pass 1 of 1 · 2026-12-22 · `552022b` · 12/12 agents returned.

## Findings

<!--F key=hypercoregateway|onreport|unauthenticated-forwarder conf=95 kind=FINDING agents=10-->

[95] **The gateway accepts snapshots that nobody signed**

`HyperCoreGateway.onReport` · Confidence: 95

**Description**
The gateway trusts a simulation forwarder that checks no signature, so any caller sets the share price and takes idle USDC from LPs.

**Fix**

```diff
+    bool public reportsEnabled; // off until a production forwarder is set
+    error ReportsDisabled();
+    function setReportsEnabled(bool on) external onlyOwner { reportsEnabled = on; }
     function _processReport(bytes calldata report) internal override {
+        if (!reportsEnabled) revert ReportsDisabled();
         _post(abi.decode(report, (Snapshot)), false);
     }
```

<!--/F-->

<!--F key=deployremote|-forwarder|unauthenticated-forwarder conf=95 kind=FINDING agents=2-->

[95] **The deploy script selects the simulation forwarder by default**

`DeployRemote._forwarder` · Confidence: 95

**Description**
The script gives both receivers a forwarder that checks no signature, unless the deployer sets `CRE_PRODUCTION`.

**Fix**

```diff
         if (block.chainid == 84_532) {
-            return vm.envOr("CRE_PRODUCTION", false) ? BASE_SEPOLIA_FORWARDER : BASE_SEPOLIA_SIM_FORWARDER;
+            require(vm.envOr("CRE_PRODUCTION", false), "set CRE_FORWARDER to an address you control, or CRE_PRODUCTION=true");
+            return BASE_SEPOLIA_FORWARDER;
         }
```

<!--/F-->

<!--F key=seiz3vaultremote|liquidate|jit-share-dilution conf=95 kind=FINDING agents=12-->

[95] **A short-term depositor takes the liquidation discount**

`Seiz3VaultRemote.liquidate` · Confidence: 95

**Description**
The vault adds the full discount to the share price at once, so a caller who deposits, liquidates and redeems takes it from the LPs.

**Fix**

```diff
+    uint256 public constant SHARE_LOCK = 1 days;
+    mapping(address => uint256) public sharesLockedUntil;
+    error SharesLocked();
+    error ReceiverNotCaller();
+    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
+        if (caller != receiver) revert ReceiverNotCaller(); // nobody can extend another holder's lock
+        super._deposit(caller, receiver, assets, shares);
+        sharesLockedUntil[receiver] = block.timestamp + SHARE_LOCK;
+    }
+    function _update(address from, address to, uint256 value) internal override {
+        if (from != address(0) && from != address(this) && block.timestamp < sharesLockedUntil[from]) revert SharesLocked();
+        super._update(from, to, value);
+    }
```

<!--/F-->

<!--F key=seiz3vaultremote|totalassets|unredeemable-assets-in-nav conf=90 kind=FINDING agents=12-->

[90] **The share price counts USDC that the vault cannot pay**

`Seiz3VaultRemote.totalAssets` · Confidence: 90

**Description**
The share price includes HyperCore USDC that no function returns, so early LPs take the idle USDC and the last LPs cannot redeem.

**Fix**

```diff
+    uint256 public coreBaseline; // operator margin, never owed to LPs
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
Any caller can liquidate 0.001 NVDAx to fill the one hedge slot, so every larger liquidation and every sale reverts until the next sync.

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
-        _afterSale(inv, sold, actual, corePx, r);
+        uint64 previousUnwind = lastUnwindAt;
+        _afterSale(inv, sold, actual, corePx, r);
+        lastUnwindAt = previousUnwind; // only unwindStep starts the cooldown
```

<!--/F-->

<!--F key=seiz3hookremote|-fill|dust-fill-blocks-vault conf=80 kind=FINDING agents=5-->

[80] **The hook accepts a fill below the hedge minimum**

`Seiz3HookRemote._fill` · Confidence: 80

**Description**
The hook rejects only a zero amount, so a buyer of one size unit makes the vault queue an order that HyperCore rejects.

**Fix**

```diff
         uint256 usdcIn = Math.mulDiv(nvdaxOut, ask, 1e18, Math.Rounding.Ceil); // ≤ the exact-in amount by construction
+        if (usdcIn < MIN_FILL_USDC) return BeforeSwapDeltaLibrary.ZERO_DELTA; // e.g. 12e6; the curve serves the rest
```

<!--/F-->

<!--F key=seiz3vaultremote|activatecore|share-price-jump conf=80 kind=FINDING agents=9-->

[80] **Activation adds the hedge margin to the share price in one step**

`Seiz3VaultRemote.activateCore` · Confidence: 80

**Description**
An LP who deposits before `activateCore` or a margin increase takes part of that margin from the idle USDC of other LPs.

**Fix**

```diff
         coreFunded = true;
+        coreBaseline = coreUsdc(); // margin at activation belongs to the operator; update it on every top-up
```

<!--/F-->

<!--F key=seiz3vaultremote|claimqueued|withdrawal-queue-bypass conf=80 kind=FINDING agents=5-->

[80] **A late LP can claim before earlier queued LPs**

`Seiz3VaultRemote.claimQueued` · Confidence: 80

**Description**
The claim keeps no order, so a late LP who queues and claims in one transaction takes the USDC that earlier LPs wait for.

**Fix**

```diff
+    uint256 public queuedEver;
+    uint256 public claimedEver;
+    mapping(address => uint256) public queueStart;
     // requestWithdraw, before `queued[msg.sender] += shares`
+        if (queued[msg.sender] != 0) revert HedgePending(); // use a new AlreadyQueued error
+        queueStart[msg.sender] = queuedEver;
+        queuedEver += shares;
     // claimQueued, after `uint256 free = _freeIdle();`
+        uint256 reach = claimedEver + _convertToShares(free, Math.Rounding.Floor);
+        uint256 start = queueStart[msg.sender];
+        shares = Math.min(shares, reach > start ? reach - start : 0);
     // claimQueued, with the other queue writes
+        queueStart[msg.sender] = start + shares;
+        claimedEver += shares;
```

<!--/F-->

<!--F key=seiz3hookremote|beforeinitialize|unprotected-pool-initialization conf=80 kind=FINDING agents=3-->

[80] **Any caller can set the first pool price**

`Seiz3HookRemote.beforeInitialize` · Confidence: 80

**Description**
The hook ignores the sender and the price, so any caller can initialize the vault's pool at a false price.

**Fix**

```diff
-    function beforeInitialize(address, PoolKey calldata key, uint160) external view onlyPoolManager returns (bytes4) {
+    function beforeInitialize(address sender, PoolKey calldata key, uint160) external view onlyPoolManager returns (bytes4) {
+        if (sender != initializer) revert NotInitializer(); // owner-set address, the PoolSeeder
```

<!--/F-->

<!--F key=seedpool|-ensureinitialized|unprotected-pool-initialization conf=80 kind=FINDING agents=3-->

[80] **The seed script accepts a false pool price**

`SeedPool._ensureInitialized` · Confidence: 80

**Description**
The script adds liquidity at any existing pool price, so a caller who sets a false price first buys the deployer's tokens cheaply.

**Fix**

```diff
         if (sqrtPriceX96 == 0) {
             sqrtPriceX96 = UnwindLib.sqrtPriceAt(c.initPrice, c.nvdax0);
             c.seeder.initialize(c.key, sqrtPriceX96);
         }
+        uint256 price = UnwindLib.usdcPerNvdaxAt(sqrtPriceX96, c.nvdax0);
+        uint256 gap = price > c.initPrice ? price - c.initPrice : c.initPrice - price;
+        require(gap * BPS <= c.initPrice * 200, "pool price is not PRICE_USD6");
```

<!--/F-->

<!--F key=hypercoregateway|-post|same-second-ack conf=75 kind=FINDING agents=11-->

[75] **The gateway settles an order against an old position**

`HyperCoreGateway._post` · Confidence: 75

**Description**
The gateway keeps the acknowledgement but drops its snapshot when two snapshots share one second, so `syncHedge` can send the same short twice.

**Fix**

```diff
+        bool newAck = fromRelayer && s.executedNonce > executedNonce; // before executedNonce is updated
         if (fromRelayer && s.executedNonce > executedNonce) {
@@
-        if (s.observedAt <= latest) {
+        if (s.observedAt < latest || (s.observedAt == latest && !newAck)) {
```

<!--/F-->

## Leads

<!--F key=seiz3vaultremote|synchedge|sub-minimum-final-hedge kind=LEAD agents=10-->

- **A last short below $10 can keep the vault paused** — `Seiz3VaultRemote.syncHedge` — Code smells: `_isHedged` needs `gap == 0` when the target is 0, and `unpause` does not clear `pendingHedge` — A small last sale leaves an order below the HyperCore minimum. We did not verify if HyperCore accepts a small order that closes the full position.

<!--/F-->

<!--F key=seiz3vaultremote|-preliquidate|missing-hedge-drift-check kind=LEAD agents=2-->

- **The liquidation does not read the live short** — `Seiz3VaultRemote._preLiquidate` — Code smells: `unwindStep` and `onHookFill` check `HedgeDrift`, and `_preLiquidate` uses the stored `confirmedShort` — The vault can buy more stock while the old stock has no hedge. `syncHedge` corrects the gap later, so we did not prove a loss.

<!--/F-->

<!--F key=seiz3vaultremote|onmorpholiquidate|queued-withdrawals-not-reserved kind=LEAD agents=6-->

- **A liquidation can spend the USDC of queued LPs** — `Seiz3VaultRemote.onMorphoLiquidate` — Code smells: the idle check ignores `queuedShares`, and `instantLiquidity` subtracts them — Queued LPs can wait longer for payment. We did not prove a permanent loss.

<!--/F-->

<!--F key=seiz3hookremote|quote|old-oracle-fill kind=LEAD agents=7-->

- **The hook sells at a price up to 120 seconds old** — `Seiz3HookRemote.quote` — Code smells: `maxStateAge` is 120 s and the open spread is 10 bps — A buyer can take stock at an old price after the market rises. We did not prove profit after pool fees.

<!--/F-->

<!--F key=seiz3vaultremote|totalassets|old-snapshot-share-price kind=LEAD agents=2-->

- **LPs can trade shares at an old price** — `Seiz3VaultRemote.totalAssets` — Code smells: deposits and withdrawals use a snapshot up to 120 s old and stay open while a hedge is pending — An LP can exit before new inventory has a hedge. We did not measure the real relayer delay.

<!--/F-->

<!--F key=seiz3vaultremote|unwindstep|sandwich-within-slippage kind=LEAD agents=2-->

- **A caller can move the pool before an unwind** — `Seiz3VaultRemote.unwindStep` — Code smells: any caller picks the time, and the checks allow a 150 bps pool gap — The caller can buy the stock back below the oracle price. We did not prove that the gain exceeds the pool fees.

<!--/F-->

<!--F key=seiz3vaultremote|-freeidle|dust-inventory-holds-reserve kind=LEAD agents=2-->

- **Stock below one size unit holds the reserve** — `Seiz3VaultRemote._freeIdle` — Code smells: `_freeIdle` tests `inventory != 0`, and the slippage check compares two rounded values — A very small remainder can keep `withdrawReserve` from LPs. The effect depends on the pool price.

<!--/F-->

<!--F key=seiz3vaultremote|maxwithdraw|stale-gateway-blocks-exit kind=LEAD agents=1-->

- **A stopped relayer blocks every LP exit** — `Seiz3VaultRemote.maxWithdraw` — Code smells: `totalAssets` reverts on an old snapshot, and `coreFunded` has no off switch — Every exit reverts after 120 seconds without a snapshot. The source documents this choice.

<!--/F-->

<!--F key=seiz3vaultremote|pause|incomplete-pause kind=LEAD agents=1-->

- **The owner pause does not stop redemptions** — `Seiz3VaultRemote.pause` — Code smells: `PAUSE_OWNER` does not reach `withdraw`, `redeem`, `claimQueued` or `syncHedge` — The pause cannot stop a withdrawal at a false price. We did not confirm if this is intended.

<!--/F-->

<!--F key=hedgelib|makecloid|cloid-reuse-after-saturation kind=LEAD agents=1-->

- **Retries reuse one order id after 255 attempts** — `HedgeLib.makeCloid` — Code smells: `syncHedge` holds `tries` at 255 with the same `hedgeId` — The relayer can skip an order with a known id. We did not trace how it treats a rejected id.

<!--/F-->

<!--F key=hypercoregateway|sethedgeaccount|hedge-account-change-with-open-short kind=LEAD agents=1-->

- **The owner can change the hedge account during a short** — `HyperCoreGateway.setHedgeAccount` — Code smells: there is no check for an open short, and a snapshot does not name its account — The vault can lose count of the old short. We did not verify how the relayer selects the account.

<!--/F-->

<!--F key=deployremote|run|missing-workflow-pin kind=LEAD agents=1-->

- **The deploy script sets no workflow identity** — `DeployRemote.run` — Code smells: `run` never calls `setExpectedWorkflowId` or `setExpectedAuthor` — With the production forwarder, a report from another workflow can pass. We did not verify that another CRE user can target these contracts.

<!--/F-->

<!--F key=riskparams|onreport|unauthenticated-forwarder kind=LEAD agents=6-->

- **RiskParams trusts the same simulation forwarder** — `RiskParams.onReport` — Code smells: `onReport` checks only the forwarder address — A false report can block liquidations while `maxReportAge` is more than 0. The live value is 0, so the live contract ignores reports today.

<!--/F-->
