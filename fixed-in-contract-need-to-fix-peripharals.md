# Fixed in the contract, still to fix in the peripherals

Follow-ups outside the contracts (keeper, relayer, API, bots, web) that came up while fixing the audit findings. Remove an entry once it is fixed.

## Before the redeploy

- [ ] Set `HEARTBEAT_MS` in `.env.local` to 20000 or less before the new gateway goes live ([why](#the-heartbeat-has-to-be-a-third-of-maxstateage-or-less)).
- [ ] Ship the new keeper and risk engine together, because the new engine refuses requests from the old keeper ([why](#the-new-vault-needs-the-new-keeper-and-risk-engine-first)).

The rest of what the redeploy needs is under [the audit fixes aren't live until the redeploy](#the-audit-fixes-arent-live-until-the-redeploy).

## The swap card promises vault stock for purchases the hook sends to the curve

Came up with audit finding 12 (the hook accepts a fill below the hedge minimum).

- **Problem:** the hook now sells at least 12 USDC of stock (`MIN_FILL`, at the Core oracle price) and leaves the vault with none or at least that much. [`SwapCard`](packages/web/src/components/try/SwapCard.tsx#L41) doesn't know either rule, so for a small purchase "From the vault" and "You get about" are worked out at the vault's ask, though the curve fills it. The swap itself goes through.
- **To do:** in `SwapCard`, count nothing from the vault when it would be worth less than `MIN_FILL`, and keep `MIN_FILL` back when the purchase would leave less. Hooks deployed before this fix don't have `MIN_FILL()`, so change it together with the redeploy.
- **Also then:** the demo buyer accepts `BUYER_USDC` from 12 ([`env.ts`](packages/bots/src/env.ts#L49)). At the ask that buys a little less than 12 USDC of stock at the oracle price, so it would go to the curve. Raise the lower bound to 15. The default of 20 is fine.

## Nothing tells the operator that LPs are waiting for the hedge's gain

Came up with audit finding 04 (the share price counts USDC that the vault cannot pay).

- **Problem:** what the hedge earns stays on HyperCore until the operator pays it in (`scripts/base-stack.sh <net> pay-gain`). Until then the last LPs out wait in the queue. Only `base-stack.sh status` shows it.
- **To do:** in [`alerts.ts`](packages/bots/src/alerts.ts), alert when `queuedShares()` and `hedgeGain()` are both above zero. Vaults deployed before finding 04's fix don't have `hedgeGain()`, so add it together with the redeploy.

## A hedge that HyperCore keeps rejecting is retried at full speed, and nobody is told

Came up with audit finding 25 (retries past the 255th reused one order id). The vault now recovers after any number of rejections, so this costs gas and time, not funds.

- **Problem:** while HyperCore rejects the vault's order, the keeper syncs again as soon as the last one is acknowledged ([`riskCalc.ts`](packages/keeper/src/riskCalc.ts#L439)), every few seconds for as long as it takes. Each round costs the keeper about 161,000 gas, the relayer one more transaction, and the hedge account one order. Hyperliquid gives an address 10,000 requests plus one for every USDC it has traded, and then one every 10 seconds; its docs don't say whether rejected orders count.
- **Nobody is told:** the vault pauses after `maxTries`, and the web's feed says "Hedge stuck". The bots send alerts for low margin and a silent gateway ([`alerts.ts`](packages/bots/src/alerts.ts#L37)), but none for this, though the vault may hold stock without a short all that time.
- **To do first:** an alert when `pauseFlags` has `PAUSE_HEDGE` (1), with the size of the gap and the relayer's last `reason`.
- **Then:** let the keeper wait longer between retries once the vault is paused, 30 seconds for example. Not more: that is also how long the stock stays without its short after HyperCore takes orders again.
- **Also then:** past the 255th attempt `tries` no longer goes up, so the keeper logs a retry as "pending cleared, then hedge … sent" ([`executor.ts`](packages/keeper/src/executor.ts#L177)). Only the log line is wrong.

## The vault card doesn't say when a queued withdrawal can be claimed

Came up with audit finding 06 (a late LP claims before earlier queued LPs) and again with 26 (an LP leaves before a loss is posted).

- **Problem:** the queue is now paid in order, so an LP can have a queued withdrawal, see USDC in the vault and still have to wait for the LPs in front. [`VaultCard`](packages/web/src/components/try/VaultCard.tsx#L58) shows "Claim queued" all the same, and pressing it only says "This would fail on-chain (NothingToClaim)". Nothing is sent, so it costs no gas.
- **Since finding 26 also:** while the vault holds stock every withdrawal is queued, and a claim fails the same way until the next snapshot is in, about 10 seconds. The card's note is wrong too: it says a queued withdrawal "is paid at the share price of the day you claim", but it is paid that price or the one at the request, whichever is lower. And while an order is on its way to HyperCore, "Deposit" fails with `ERC4626ExceededMaxDeposit`.
- **To do:** simulate `claimQueued` for the connected wallet. While it reverts with `NothingToClaim`, disable the button and say that the payout waits for the next price update and for earlier requests. Change the note to say that the price can only go down from the request on, and that the shares stop earning. "Vault cash for withdrawals" shows 0 while there is stock: say why. Disable "Deposit" while `maxDeposit` is 0, and say that the vault is placing its hedge.

## The pool bot can't refill itself while the vault holds stock

Came up with audit finding 26 (an LP leaves before a loss is posted).

- **Problem:** when the deployer runs low on USDC, the pool bot redeems some of its vault shares. The vault now pays nothing at once while it holds stock or has an order in flight. The bot reads `instantLiquidity()` as 0 then, logs "refill the deployer by hand" and tries again next round. It works again once the stock is sold. No funds at risk.
- **Cause:** [`recycleFromVault`](packages/bots/src/evmBots.ts#L86) only knows withdrawals that are paid at once.
- **To do:** say in the log that it waits for the vault to sell its stock. If that takes too long in practice, let the bot queue the shares and call `claimQueued` in a later round.

## The keeper and the relayer count dust as stock

Came up with audit finding 27 (a dust tail of stock cannot pass the unwind slippage check). Minor, no funds at risk.

- **Problem:** less than one Core size unit of stock (0.001 NVDA) counts as none in the vault, but not in the services. While dust is left, the relayer posts snapshots as often as with real stock, which costs it up to three times the gas. The keeper tries to sell the dust, and lets a liquidation go only on every other block meanwhile.
- **How long:** until the next unwind, which now sells it. It takes longer only while the pool's price is outside the vault's oracle band.
- **Cause:** the relayer's [`vaultHoldsStock`](packages/relayer/src/relayer.ts#L106) and the keeper's [`evaluate`](packages/keeper/src/riskCalc.ts#L463) check for `inventory > 0`.
- **To do:** count whole Core size units in the relayer. In the keeper, put a liquidation ahead of selling dust, but keep selling it.

## The operations list misses a buy-back that sells nothing

Came up with audit finding 09 (two sales leave a short twice the allowed drift).

- **Problem:** at the drift limit, `unwindStep` only buys the short back. That order shows in the activity feed but is missing from the operations list. Display only, no funds at risk.
- **Cause:** [`buildOperations`](packages/api/src/operations.ts#L17) starts an operation only on `LiquidationTaken` or `Unwound`. This step emits only `HedgeSent`, and [an order is left out](packages/api/src/operations.ts#L96) once the operation before it is confirmed.
- **Checked:** reproduced in an API unit test on 2026-12-30.
- **To do:** when a `HedgeSent` arrives after the last operation is confirmed, give it its own operation or add it to the last one. Start with a failing test in `operations.test.ts`.

## The operations list waits for an order that was never sent

Came up with audit finding 28 (the vault cannot sell stock after HyperCore shrinks the short). Display only, no funds at risk.

- **Problem:** stock that has lost its short is sold without a buy-back. The operation for such a sale has no order, and nothing ever confirms it by itself, so its card says "Waiting for HyperCore to confirm the order…" until some later order is confirmed.
- **Cause:** [`OperationCard`](packages/web/src/components/OperationCard.tsx#L199) shows that line for every operation that isn't confirmed. It doesn't look at whether an order was sent.
- **Not checked:** read from the code only, not seen on a page.
- **To do:** when an unwind has no `orders`, say that there was nothing to buy back.

## With Chainlink CRE on, a late report can still send the short twice

Came up with audit finding 10 (the gateway settles an order against an old position). That fix didn't cause it: the old gateway does the same. Unlike most other entries, the fix belongs in the contracts. It can't happen while CRE is off, as on the live stack. Fix it before turning CRE on.

- **Problem:** CRE reads the position before HyperCore fills the short, but its report lands after the relayer's acknowledgement. If the relayer's HyperCore clock is also a second or more behind CRE's, the gateway takes the old position as the newer one, and `syncHedge` sends the short again.
- **Cause:** [`_post`](contracts/src/remote/HyperCoreGateway.sol#L211) compares the two sources by time alone, and their clocks can differ. [`syncHedge`](contracts/src/remote/Seiz3VaultRemote.sol#L381) checks `settled()` only while an order is pending, so a report that lands after the short is confirmed does the same harm.
- **Checked:** in Foundry tests on 2026-12-30, with the relayer's clock one second behind, a liquidation of 40 NVDA ended with a short of 80, whether the report landed before or after the sync. With equal clocks it stayed at 40.
- **To do:** in `_post`, ignore a CRE report unless its time is at least a few seconds after the last acknowledgement (`executedAt`). A trial with 10 seconds stopped both cases, and the other contract tests still passed. The margin has to be larger than the clocks can differ, so measure that first. Letting only the relayer's snapshots settle orders is not enough: it misses the report that lands after the sync. Check that the margin also covers the audit's lead "A DON snapshot can mix one node's time with another node's position". Start with a failing test for both cases.
- **Until then:** keep CRE off for the gateway (`scripts/base-stack.sh sepolia cre-forwarder off`).

## With Chainlink CRE on, any workflow can report until ours is pinned

Came up with audit finding 18 (RiskParams accepts market reports from any caller of the forwarder), and is a lead in the audit report ("The production forwarder path pins no workflow"). It can't happen while CRE is off, as on the live stack. Fix it before turning CRE on.

- **Problem:** Chainlink's production forwarder checks that a report is signed, not whose workflow it comes from. Without a pinned workflow, somebody else's could stop every liquidation through RiskParams, or set the vault's share price through the gateway.
- **Cause:** nothing in the repository calls `setExpectedWorkflowId` or `setExpectedAuthor`. [`DeployRemote`](contracts/script/DeployRemote.s.sol#L75) with `CRE_PRODUCTION=true` trusts the forwarder and stops there, and [`cre-on`](scripts/base-stack.sh#L847) doesn't check for a pin.
- **Not checked:** who can deploy a workflow that writes to our contracts. Chainlink's guide for consumer contracts tells you to pin the workflow id either way.
- **To do:** pin the workflow id on both contracts when the production forwarder is set, and have `cre-on` refuse that forwarder without a pin. The gateway takes reports as soon as it trusts a forwarder, so for it the pin has to come first.
- **Until then:** keep CRE off (`scripts/base-stack.sh sepolia cre-forwarder off`).

## With Chainlink CRE on, USDC moved between spot and xyz can go missing for a moment

Came up with audit finding 21, which fixed the same in the relayer. It can't happen while CRE is off, as on the live stack. Fix it before turning CRE on.

- **Problem:** `scripts/base-stack.sh sepolia to-xyz <usdc>` on a running vault can fall between the workflow's reading of the perp account and its reading of the spot balance. Its report then shows the USDC in neither, or in both, and the share price is off by as much until the next snapshot. Whoever deposits or leaves at that price gains what the other LPs lose.
- **Cause:** each node asks for the [two balances](packages/cre/src/gateway.ts#L112-L113) one after the other, and the workflow takes the [median of each field](packages/cre/src/workflow.ts#L201) by itself. So the two can also come from different nodes.
- **Not checked:** read from the code only, not tried with a report.
- **To do:** in each node, read the spot balance before and after the perp account, and start over if it changed. Then have the nodes agree on both balances together, not on each by itself.
- **Until then:** keep CRE off for the gateway (`scripts/base-stack.sh sepolia cre-forwarder off`).

## With the market feed on, nobody updates the owner's cap and market flag

Came up with audit finding 18. It can't happen while the feed is off, as on the live stack.

- **Problem:** RiskParams uses the owner's values until a report counts: before the first one, and after the forwarder was replaced. The market bot stands by all that time, so the cap and the flag can be out of date. The API meanwhile calls the feed fresh or stale by the last report's age, even if that report no longer counts.
- **Cause:** the [market bot](packages/bots/src/marketFeed.ts#L93) and the API's [`freshnessOf`](packages/api/src/collector.ts#L281) only look at `maxReportAge` and `lastReport()`. Neither says whether a report counts.
- **To do:** give RiskParams a view that does, and use it in both: the bot stands by only while a report counts.
- **Until then:** replace a forwarder with the feed off (`cre-off`), and turn it on once the new one is ready to report.

## Seeding a pool stops the pool bot until it is restarted

Came up with audit finding 11 (the seed script trusts an existing pool price). That fix didn't cause it: the old script does the same.

- **Problem:** if `scripts/base-stack.sh <net> seed deep|thin` runs while the bots are running, the pool bot can't move the pool any more. Once the pool is more than 1.5% off HyperCore's oracle, the vault can't unwind either (`OracleBand`). The bots log an error every round but don't recover by themselves.
- **Cause:** both use the deployer's account and the same `PoolSeeder`. The bot approves it without limit once and [remembers that](packages/bots/src/evmBots.ts#L51). [`SeedPool`](contracts/script/SeedPool.s.sol#L162) then replaces the approval with exactly what the seed takes, on purpose, and the seed uses all of it up. The bot never checks again. Its error also [ends the round](packages/bots/src/index.ts#L45), so the demo buyer and the utilization bot, which come after it, don't run.
- **Checked:** in a Foundry test on 2026-12-30: unlimited approval, a top-up of the seed, then `swapToPrice` as the bot calls it. It reverts with `ERC20InsufficientAllowance` in both directions, on both pools, with the old script and the new one.
- **To do:** in `rebalancePool` and `approveOnce`, read the allowance every time instead of remembering it, and approve again when it is too low. Don't loosen the approvals in `SeedPool`: they are what protects the seed. For the same reason the bot must not renew its unlimited approval halfway through a seeding: until pools are seeded in one transaction (next entry), let `seed` refuse to run while the bots do.
- **Until then:** stop the bots before seeding a pool and start them again afterwards.

## A stranger can hold up the seeding of a new pool

Came up with audit finding 11 too. No funds at risk: the seed goes in at the oracle price or not at all. It matters when new pools are seeded, for example after a redeploy.

- **Problem:** two ways to block it, both cheap on a testnet. A stranger can move the empty pool between the script's transactions, which costs only gas, and the last one reverts. Or they can leave liquidity at a wrong price, and the script stops with `PoolOffOracle` when moving through it takes more than 1% of the seed ([`MOVE_BUDGET_BPS`](contracts/script/SeedPool.s.sol#L40)).
- **Cause:** the script moves the pool and adds the liquidity in separate transactions, and its budget is fixed.
- **Checked:** both are in `SeedPoolPrice.t.sol`. The budget protects less than it seems to: in a fuzz test on 2026-12-30, moving the pool to the oracle through a stranger's liquidity left the operator better off every time, because each trade on the way is at a better price than the oracle's.
- **To do:** give [`PoolSeeder`](contracts/src/mocks/PoolSeeder.sol#L56) one owner-only function that moves the pool to a given price and adds the liquidity in the same transaction, with a maximum for each token, and let the script use it. Let the operator raise the budget for one run with an environment variable. This needs a new `PoolSeeder`, so do it together with the redeploy.
- **Until then:** run the script again when the last transaction fails. For `PoolOffOracle`, raise `MOVE_BUDGET_BPS` for that run.

## The seed script doesn't read the vault's oracle band

Came up with audit finding 11 too. Minor: nothing is wrong while the vault keeps the default band of 1.5%.

- **Problem:** if the owner tightens the band with `setParams`, the script still leaves a pool alone that is up to 1.5% off. The vault then can't unwind into it until the pool bot has moved it.
- **Cause:** the script takes the band from [`DeployHelpers.defaultRisk()`](contracts/script/SeedPool.s.sol#L117), not from the deployed `RiskParams`.
- **Checked:** in a Foundry test on 2026-12-30, with the vault's band at 0.5%, a pool 1% off was seeded where it was.
- **To do:** read `params().oracleBandBps` from the `riskParams` address in the deployment file.

## The redeployed vault needs more margin for the same liquidation

Came up with audit finding 14 (a liquidation at the margin limit pauses the vault). No funds at risk: with too little margin the vault takes smaller liquidations.

- **Problem:** a liquidation now needs 43.4% of its short as margin instead of 40%. The live hedge account's 115 USDC carries about 1.2 NVDA at a time instead of 1.3, and a liquidation at the 50,000 USDC cap needs 21,700 USDC instead of 20,000.
- **The alert comes too late:** the bots report low margin under [`ALERT_CORE_USDC`](packages/bots/src/env.ts#L69), 60 by default. One faucet drip (1 NVDAx at $217) needs 94 USDC, and needed 87 before, so the default was already too low.
- **To do with the redeploy:** start the new keeper before the new vault, or together with it. It works with the old vault too, but the old keeper gets stuck on a borrower the margin can't carry and stops selling stock. Two faucet drips at once need about 190 USDC on the hedge account: add it before `activate`, or later with `scripts/base-stack.sh sepolia margin <usdc>`.
- **To do in the bots:** raise the default of `ALERT_CORE_USDC` to 100.

## Margin sent without `startMarginMove` still raises the share price

What is left of audit finding 21 (a depositor takes a part of a margin top-up). It can't happen with `scripts/base-stack.sh <net> margin <usdc>`, which announces the amount and waits.

- **Problem:** if the operator sends margin to the hedge account without a word, the next snapshot counts it as the hedge's gain, and whoever deposited just before takes a part. When margin is taken out that way, the LPs pay for it. Only the operator can cause it, by skipping a step.
- **Cause:** all the vault sees is a balance that has changed. It can't tell who changed it.
- **Checked:** `test_topUp_withoutStartMarginMove_isTheLps` in `MarginTopUpCapture.t.sol`.
- **To do:** let the bots raise an alert when [`usdcHeld`](contracts/src/remote/HyperCoreGateway.sol#L361)'s cash changes by more than a few USDC while the position stays the same and no margin move is under way.
- **Until then:** move margin only with the script. It needs the new vault: the one that is live has no `startMarginMove`.

## The new `activate` hasn't run on Base Sepolia yet

Came up with audit finding 15 too. The live vault was activated with the old code and can't be upgraded, so the fix arrives with the redeploy.

- **What changed:** `scripts/base-stack.sh sepolia activate` now reads the hedge account's balance from HyperCore, passes it to `activateCore` and waits until the gateway shows the same. `activateCore` reverts with `LowMargin` on any other amount, and on 0: also when the gateway still shows margin that has left the account, which the LPs used to pay for (found while checking finding 20). It also refuses while the account has 12 USDC or more of NVDA open, and says how to close it. Called by hand, `activateCore` itself refuses that too since the small audit leads (`HedgeDrift`).
- **Checked:** the whole command on a local stack with the real relayer, and reading a balance from HyperCore's testnet. Not the two together.
- **To do with the redeploy:** fund the hedge account, start the relayer, run `activate`, and check that the "operator margin" it prints is all that the hedge account holds. Do this before LPs deposit.

## The new vault needs the new keeper and risk engine first

Came up with audit finding 16 (a liquidation spends the USDC that queued LPs wait for). The code is done; this is about the order of the redeploy.

- **Problem:** the new vault refuses a liquidation that would spend what the withdrawal queue is owed. The keeper that runs today doesn't know about the queue: it tries that liquidation again and again, and stops selling the stock that would pay the queue.
- **The two go together:** the keeper now sends `queueOwed` to the risk engine, which refuses a request without it. With a new risk engine and an old keeper, the keeper does nothing at all, not even `syncHedge`.
- **Checked:** on a local stack on 2026-12-30, the old keeper on the new vault sold stock once, then had 86 liquidations refused in 90 seconds, and the queued LP wasn't paid. With the new keeper the LP was paid after 16 seconds.
- **Finding 17 needs the new keeper too:** after a margin top-up, only the keeper's next sync sends a short that HyperCore closed. The old keeper never sends that sync. On a local stack on 2026-12-30 it left the stock without a short and deposits open until the run ended. With the new keeper the short was sent within 5 seconds. If it happens, anyone can call `syncHedge()` on the vault.
- **Finding 28 needs the new keeper too:** after HyperCore closed the short, the old keeper waits for an offer there before it sells, though that sale buys nothing back. On a local stack on 2026-12-31 with nobody offering, it held all the stock until the run ended. The new keeper sold everything within 60 seconds.
- **The closed-short lead needs both too:** the keeper now also sends `shortOnCore`, the position in the gateway's last snapshot, and the new risk engine refuses a request without it. With the old keeper a short that HyperCore closes goes unnoticed until the next sale or sync.
- **The running keeper can also stop for good:** after three failed sends in a row its breaker opens and never tries again. That is fixed with finding 22, and the rebuild brings it. Until then, restart the keeper when its `/health` endpoint says `breaker-open`.
- **Start the relayer first:** without a fresh snapshot on the gateway, the vault's margin views revert and the keeper stops at its startup check. `base-stack.sh sepolia live` waits for the relayer, and in docker the keeper restarts until the first snapshot is there.
- **To do with the redeploy:** update both before the new vault goes live, or together with it. They work with the old vault too. `pnpm base:up` rebuilds the image they share. On the VPS, add `--build` to the command in [`docker-compose.vps.yml`](docker-compose.vps.yml#L3), or the old image keeps running.

## `marginTarget` is a little low while the short is over the stock

Came up with audit finding 22 (the margin view reports no shortfall while the vault is paused). The report's fix mentions it in a comment. It belongs in the contracts and the keeper. No funds at risk.

- **Problem:** `marginTarget()` is the margin for one more liquidation at the cap, on top of the stock. A liquidation counts the short instead. With the short up to `maxUnhedged` over the stock, an account funded to exactly `marginTarget()` is refused a liquidation at the cap (`LowMargin`).
- **Checked:** in a Foundry test on 2026-12-31 at the default settings, 170 USDC were missing, for a short 2 NVDA over the stock. It ends with the next unwind, which buys that part back.
- **Why it isn't in 22:** the keeper's [`carriedShort`](packages/keeper/src/riskCalc.ts#L270) divides by `marginTarget` and counts the stock itself. With only the vault changed, it would size liquidations too small.
- **To do:** price [`marginTarget`](contracts/src/remote/Seiz3VaultRemote.sol#L513) by the vault's `_shortToCarry`, as `marginShortfall` is, and make `carriedShort` use the same short. The two have to go live together.

## An LP who queues and never claims costs the others part of their gains

Came up with audit finding 16 too. This one belongs in the contracts, with a small change in the keeper and the web app. No deposits at risk.

- **Problem:** what a queued LP is owed is set aside until it claims. If it never claims, its USDC buys no stock, but its shares still take their part of every gain. Since finding 26's fix that part goes to the other LPs, but only once the LP claims.
- **Cause:** only the LP itself can call [`claimQueued`](contracts/src/remote/Seiz3VaultRemote.sol#L304).
- **Checked:** in Foundry tests on 2026-12-30, with half of the shares queued and enough USDC to pay them. The other LPs earned 539 USDC from two liquidations, and 1,079 from the same two when the queued LP claimed first. It isn't worth doing on purpose: since finding 26's fix a queued LP earns nothing, and it would have earned 1,618 if it hadn't queued at all, because the vault could then take six. While the vault holds stock any LP can join the queue, also with USDC to spare.
- **To do:** let anyone claim for an LP, `claimQueued(address lp)`, which still pays only that LP, and have the keeper call it once there is USDC for the queue. The web app's [claim button](packages/web/src/components/try/VaultCard.tsx#L62) then passes the wallet's address. It takes 53 bytes of the vault (see the next entry).
- **Decide first:** whether a stranger may choose when a queued LP is paid. See [the improvement notes](improvement-notes.md).

## The vault is close to the contract size limit

Came up with audit finding 14. This one belongs in the contracts. It doesn't block anything now.

- **Problem:** a contract can have at most 24,576 bytes. `Seiz3VaultRemote` has 143 left with the fixes up to 28 and all the audit leads, measured on 2027-01-02. That is without five functions that only reverted (`topUpMargin`, `withdrawMargin`, `sweepSpotToDex`, `setMarginDepositDex`, `addApiWallet`): finding 23 didn't fit on top of 21 and 22 with them.
- **To do when a fix doesn't fit:** `optimizer_runs = 1` in `foundry.toml` saves about 350 bytes more, but every call then costs a little more gas.
- **Also then:** the README's contract notes still give an old size. Measure it once all fixes are merged.

## A price jump within the hook's 15 seconds still goes to the buyer

Came up with audit finding 19 (the hook sells at a price up to 120 seconds old). The fix stops sales at an older price; this is what it leaves open.

- **Problem:** the hook sells on a snapshot of up to 15 seconds (`maxFillAge`). If HyperCore's price rises by more than the ask is over the oracle in that time, a buyer can still buy under it. Since finding 24's fix that is at least `hedgeCapBps`, 1% by default. The most it can take is one fill per snapshot, 2 NVDA with the default `maxUnhedged`: a jump of 2% costs the vault about $4.
- **To do:** let the [relayer](packages/relayer/src/relayer.ts#L71) also post as soon as the oracle has moved by about half of that while the vault holds stock. Use HyperCore's websocket for the price: a snapshot counts about 24 towards the 1,200 a minute that one IP address may request, so asking every second is too much.
- **Until then:** a `spreadOpenBps` over `hedgeCapBps` (`setSettings` on the hook) covers bigger moves, at a worse price for every buyer.

## The new hook needs the new relayer

Came up with audit finding 19 too. The code is done; this is about the redeploy.

- **Problem:** the hook sells only at a price of at most 15 seconds, and the relayer that ran until now posts every 30 (`HEARTBEAT_MS=30000` in `.env.local`, to save gas). With that relayer the new hook is closed about half the time and buyers get the curve. No funds at risk.
- **Checked:** the live gateway's snapshots over two separate hours in December 2026: one every 31 seconds, 1 second old when it lands (2 at most). A limit of 15 seconds is closed 52% of that time.
- **To do with the redeploy:** update the relayer before the new hook goes live, or together with it. It works with the old contracts too. For the hook alone `HEARTBEAT_MS` could stay at 30000, since the new relayer posts every 10 seconds by itself while the vault holds stock. The new gateway needs it lower (next entry).

## The heartbeat has to be a third of `maxStateAge` or less

Came up with the audit lead on old prices. The code is done; this is about the redeploy.

- **Why:** the new gateway's `maxStateAge` is 60 seconds, not 120, so that a liquidation doesn't pay by a price the stock has long left. Past it the vault takes no liquidations or deposits, and LPs can't leave while something is open. At a third, one snapshot can go missing and nothing stops. At 30000 the next one lands after 62 seconds or so, just too late.
- **To do with the redeploy:** set `HEARTBEAT_MS` in `.env.local` to 20000 or less (it was 30000), before the new gateway goes live. It costs half as much gas again while the vault holds no stock. With stock the relayer posts every 10 seconds anyway.
- **Whenever either one changes:** `setMaxStateAge` on the gateway and `HEARTBEAT_MS` go together, and so does `STOCK_HEARTBEAT_MS` if it is ever the longer one. `MAX_STATE_AGE` sets the first in `DeployRemote.s.sol`; don't set it to 120 out of habit.

## The live relayer has run out of gas

Found while checking finding 19 on 2026-12-31. Nothing to fix in the code.

- **Problem:** the last snapshot on Base Sepolia is from 2026-12-26 19:02 UTC. The relayer's account `0x6011da83A1E548ea07bf842c85F4dAFe607F40cB` holds 0.0000003 ETH, about one snapshot's worth. Until it posts again, the live vault takes no liquidations, deposits or withdrawals. Finding 23's fix lets LPs leave without the relayer, but only from a vault deployed after it.
- **To do:** send it Base Sepolia ETH. A snapshot costs about 0.00000027 ETH, so a day takes 0.0011 ETH at one every 21 seconds (`HEARTBEAT_MS` 20000), and 0.0021 ETH if the vault holds stock all day. 0.05 ETH lasts at least three weeks at that gas price.
- **So that it doesn't go unnoticed again:** the bots warn about a relayer low on ETH and about a silent gateway, but without `ALERT_WEBHOOK_URL` only in their own log. Set it. With stock in the vault, LPs of the redeployed vault can leave at a lower price after a day without the relayer.
- **Then check:** `scripts/base-stack.sh sepolia status` shows the snapshot's age. If it stays old, the relayer itself is down too: restart it.

## The web app doesn't say that LPs can't leave, or that they leave at a lower price

Came up with audit finding 23 (a stopped relayer blocks every LP exit). The contracts are fixed; this is about what an LP sees during an outage while the vault holds stock.

- **Problem:** for the first day the vault has no share price then. The `/try` page [reads everything in one call](packages/web/src/lib/me.ts#L103) that fails as a whole, so it shows nothing, not even the wallet's balances. The dashboard shows a TVL and a share price of 0, because the API [turns a missing `totalAssets` into 0](packages/api/src/collector.ts#L171). After a day the vault has a price again, but one without the stock, and [`VaultCard`](packages/web/src/components/try/VaultCard.tsx#L54) sells at it without a word: "Withdraw all" then leaves the LP's part of the stock to the others. Since finding 26 it only queues the shares, and "Claim queued" pays them. But the request alone settles it: the LP gets no more than the price at the request, even if the relayer is back before it claims.
- **To do:** read `valuation(stock)` on the gateway, with the vault's `inventory()` in Core size units. On `None` (0), say that withdrawals are closed until the relayer is back, and for a day at most. On `Floor` (3), say what the LP would leave behind and ask before sending. In the API, send no share price instead of 0. Gateways deployed before this fix don't have `valuation`, so change it together with the redeploy, and before anyone else's money goes in: without the warning an LP can lose its part of the stock with one click.
- **Until then:** while the relayer is down and the vault holds stock, don't withdraw on `/try`. Wait for the relayer.

## The web app doesn't say why deposits are closed, or that leaving during a price gap pays less

Came up with the audit leads on the mark price. The contracts are fixed; this is about what an LP sees while HyperCore's mark is more than `maxMarkGapBps` (1%) off its oracle and the vault has a short.

- **Problem, deposits:** they are closed then, but [`VaultCard`](packages/web/src/components/try/VaultCard.tsx#L46) still offers "Deposit", which fails with `ERC4626ExceededMaxDeposit`. At the gap testnet had on 2027-01-02 (18%), that would be all the time the vault holds stock.
- **Problem, withdrawals:** with the mark over the oracle the share price counts the short at the mark, so an LP who leaves gets less. ["Withdraw all"](packages/web/src/components/try/VaultCard.tsx#L54) doesn't say so. The request alone settles it: the LP gets no more than the price at the request, even if the gap closes before it claims.
- **To do:** read `valuation(stock)` on the gateway, with the vault's `inventory()` in Core size units. On `Apart` (4), disable "Deposit" and say that HyperCore's mark and oracle prices are too far apart and that deposits open again by themselves. Before a withdrawal, show both prices, say that leaving now pays less than waiting for the gap to close, and ask. This is the same read and the same place as the entry above, so do them together, with the redeploy: older gateways don't have `valuation`.

## Nobody is told when the mark is far off the oracle

Came up with the audit leads on the mark price.

- **Problem:** during a gap deposits are closed, the hook doesn't sell, the vault's buy-backs don't fill (mark too high) or it takes no liquidations (mark too low). All of that is on purpose and ends with the gap, but on a thin book a gap can last, and nothing says that there is one.
- **To do:** in [`alerts.ts`](packages/bots/src/alerts.ts#L27), compare the gateway's `markPx` and `oraclePx` and alert when they are more than `maxMarkGapBps` apart for a few minutes, with both prices and what has stopped. Alert also with no stock in the vault: with the mark too low, liquidations stop then too. The gateway that is live has both prices but not `maxMarkGapBps`; use 1% there.
- **What helps:** the market maker bot. Its quotes around the oracle give the vault's orders something to fill against.

## The hedge account must stay out of Hyperliquid's unified mode

Came up with the audit leads on spot USDC and isolated margin. Nothing is wrong today.

- **Why:** the vault counts the account's USDC on the xyz DEX plus its spot USDC. In the standard mode those are two balances. In unified or portfolio-margin mode they are one, and [Hyperliquid's docs](https://hyperliquid.gitbook.io/hyperliquid-docs/trading/account-abstraction-modes) say that the numbers for a single DEX are not meaningful then. The share price and every margin check would be wrong.
- **Checked on 2027-01-02, read only:** the account `0x6011…40cB` has cross margin on xyz:NVDA, 100.98 USDC on xyz and 1.00 in spot, each counted once. The info API's `userAbstraction` answers `default` for it.
- **Until then:** don't switch the mode, although Hyperliquid recommends the unified one to most users. The account's key can do it, and the relayer has that key. Use a standard-mode account for the redeploy as well.
- **To do:** let the relayer ask for `userAbstraction` when it starts and now and then, and post nothing while it is `unifiedAccount`, `portfolioMargin` or `dexAbstraction`. Without snapshots the vault fails closed.

## The demo buyer moves the pool when the hook has nothing to sell

Came up with audit finding 19 too. Demo only, and rare with the new relayer.

- **Problem:** when the hook offers nothing, the bots' buyer [pushes the pool up to the ask](packages/bots/src/evmBots.ts#L168) first. That used to mean the pool was too low. It can now also mean the snapshot is too old, and then the push costs gas and pool fees for nothing.
- **To do:** skip the round when the gateway's last snapshot is older than the hook's `maxFillAge()`. Hooks deployed before this fix don't have it, so change it together with the redeploy.

## Choose `hedgeCapBps` and the hook's spreads for the redeploy

Came up with audit finding 24 (the hook ask sits below the buy-back price cap). That is fixed in the hook. What is left are settings, not code, and nothing has to be decided before the redeploy.

- **The hook asks 1% at any hour.** Its ask is now at least the buy-back's limit, `hedgeCapBps` over the oracle, and that is 1% by default. The 0.10% spread for market hours has no effect until `hedgeCapBps` is lower.
- **An unwind can still pay 1% too much.** `unwindStep` sells into the pool and sends the same kind of buy-back. Anyone can call it, and whoever has the cheapest offer on HyperCore then can ask for the full limit. The hook can refuse to sell too low, but the pool's price is what it is, so only a lower limit helps. The keeper checks that there are offers under the limit, not how good they are.
- **The taker fee isn't in the ask.** If a hook buy-back fills right at its limit, the vault pays HyperCore's fee (0.27% at most) on top. Nobody earns from it.
- **Checked:** in a Foundry test on 2026-12-31, one unwind of 2 NVDA (391 USDC) with the cheapest offer right at the limit:

  | `hedgeCapBps` | The seller earns | The vault loses, 1.18 USDC of it to the pool |
  | --- | --- | --- |
  | 100 | 2.75 USDC | 5.10 USDC |
  | 50 | 0.79 USDC | 3.14 USDC |
  | 30 | 0.01 USDC | 2.36 USDC |

  The highest taker fee costs up to 1.07 USDC per 2 NVDA sold through the hook, and nothing with the hook's spread at `hedgeCapBps` + 30.
- **To do with the redeploy:** set `hedgeCapBps` to 50 (from [`defaultRisk`](contracts/script/DeployHelpers.sol#L39), which [`RemoteActors.s.sol`](contracts/script/RemoteActors.s.sol#L45) sets again) and `spreadOpenBps` to 80 (`setSettings` on the hook); `spreadClosedBps` can stay at 100. The hook then sells at 0.80% while the market is open and covers the fee.
- **The mark gap limit goes with it:** set `setMaxMarkGap` on the gateway to the same value as `hedgeCapBps`. It starts at 100.
- **Not lower than 50 with the demo's market maker:** it quotes 30 bps from the oracle (`MM_SPREAD_BPS`) and leaves a quote alone until it is 15 bps off. The limit also applies to the short after a liquidation: with too few bids that close to the oracle, less of it fills, and the market feed lowers the liquidation cap. Watch the first liquidation after the change.

## Choose how fast stock without a short is sold

Came up with audit finding 28 (the vault cannot sell stock after HyperCore shrinks the short). That is fixed: such stock can be sold now. What is left is a setting. It doesn't matter for the demo's amounts, but it does for bigger ones.

- **Today:** stock without a short is sold like any other, at most one `maxUnhedged` per cooldown. Until it is gone or has a short again, the LPs carry its price.
- **How long that takes,** worked out from the settings, for a liquidation at the default cap of 50,000 USDC (about 230 NVDA):

  | Settings | Market open | After the bell |
  | --- | --- | --- |
  | [`defaultRisk`](contracts/script/DeployHelpers.sol#L31): 2 NVDA every 10 s, or 300 s after the bell | 20 minutes | almost 10 hours |
  | The same with `cooldownClosedSec` at 60 | 20 minutes | 2 hours |

  [`RemoteActors.s.sol`](contracts/script/RemoteActors.s.sol#L45) sets 0.5 NVDA every 10 or 30 seconds. The demo's 200 USDC deposit buys less than 1 NVDA, which is sold in about a minute.
- **Faster for now:** more margin. With enough for the short, the next `syncHedge` sends it, and the LPs no longer carry the price (`scripts/base-stack.sh <net> margin <usdc>`).
- **To do before the vault holds bigger amounts:** lower `cooldownClosedSec` (`RiskParams.setParams`, by the owner, at any time). It paces every sale after the bell, so check that the pool gets refilled as fast: each step may move its price by `maxImpactBps`.
- **If that isn't enough:** let [`_saleLimit`](contracts/src/remote/Seiz3VaultRemote.sol#L705) sell all the stock that has no short in one step. The chunk is small so that the short is never far over the stock before its buy-back lands, and this stock needs no buy-back. `maxImpactBps` still limits the step. Leave the hook at one `maxUnhedged` per snapshot: its price is public before it changes.

## "How it works" shows a lower ask than the new hook's

Came up with audit finding 24 (the hook ask sits below the buy-back price cap). Display only, no funds at risk.

- **Problem:** the hook's ask is now the spread or the buy-back's limit (`hedgeCapBps` over the oracle), whichever is higher. The [price line](packages/web/src/components/HowItWorks.tsx#L395) shows only the spreads, so after the redeploy it says 0.10% while the market is open, and the hook asks 1%. The live quote on the same page and on the swap card comes from the hook and is right.
- **To do with the redeploy:** show the higher of the two. The hook that is live now still sells at the spread alone, so don't change it earlier. The comment on [`ask`](packages/shared/src/types.ts#L141) needs the same.

## The audit fixes aren't live until the redeploy

Applies to every finding, not just 19. Nothing to fix in the code.

- **Problem:** the vault, the hook, the gateway and `RiskParams` on Base Sepolia can't be upgraded, so they keep the audit's bugs whatever is merged. Sending the relayer ETH gets the live stack running again, but on the old contracts. It is fine for a testnet demo; don't put real money in.
- **When:** redeploy once, after the audit's fixes are merged, up to finding 28 and the two pull requests for the leads on top of it. An earlier redeploy would have to be repeated.
- **From where:** the top branch of the stack, or after merging all of its pull requests. `main` and `improve-contract` don't have the fixes yet.
- **Before the new contracts, or together with them:** the new relayer, keeper and risk engine, and ETH for the relayer. The new stack uses the same relayer account unless `BASE_RELAYER_PRIVATE_KEY` changes. The other entries that mention the redeploy have the details.
- **Until the new relayer runs:** don't use `to-xyz` or `from-xyz` while LPs have money in the vault. The old relayer can miss USDC on its way between the two balances, and the share price is off by as much until its next snapshot.
