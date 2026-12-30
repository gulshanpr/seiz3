# Fixed in the contract, still to fix in the peripherals

Follow-ups outside the contracts (keeper, relayer, API, bots, web) that came up while fixing the audit findings. Remove an entry once it is fixed.

## The swap card promises vault stock for purchases the hook sends to the curve

Came up with audit finding 12 (the hook accepts a fill below the hedge minimum).

- **Problem:** the hook now sells at least 12 USDC of stock (`MIN_FILL`, at the Core oracle price) and leaves the vault with none or at least that much. [`SwapCard`](packages/web/src/components/try/SwapCard.tsx#L41) doesn't know either rule, so for a small purchase "From the vault" and "You get about" are worked out at the vault's ask, though the curve fills it. The swap itself goes through.
- **To do:** in `SwapCard`, count nothing from the vault when it would be worth less than `MIN_FILL`, and keep `MIN_FILL` back when the purchase would leave less. Hooks deployed before this fix don't have `MIN_FILL()`, so change it together with the redeploy.
- **Also then:** the demo buyer accepts `BUYER_USDC` from 12 ([`env.ts`](packages/bots/src/env.ts#L49)). At the ask that buys a little less than 12 USDC of stock at the oracle price, so it would go to the curve. Raise the lower bound to 15. The default of 20 is fine.

## The keeper's breaker never recovers once it opens

Came up with audit finding 02 (a hook purchase blocks the vault's next liquidation). It is a separate bug and not part of that fix.

- **Problem:** three failures in a row (failed sends, RPC timeouts) open the breaker. The README says the keeper retries after a minute (`BREAKER_COOLDOWN_MS`, 60000 in `docker-compose.base.yml`), but it never does. Until someone restarts it, it sends no liquidations, syncs or unwinds.
- **Cause:** `tick()` returns as soon as [`breaker.isOpen()`](packages/keeper/src/index.ts#L146) is true. The rule that lets one trial send through after the cooldown is in [`Breaker.canSend()`](packages/keeper/src/breaker.ts#L45), which comes later in the same tick and is never reached.
- **Checked:** on a local stack on 2026-12-29 with a 10-second cooldown, the breaker stayed open for 149 seconds, until the run was stopped, and the keeper tried nothing.
- **To do:** while the breaker is open and the cooldown is running, do nothing. After that, let one send through: success closes the breaker, failure starts another cooldown. With a cooldown of 0 it should still wait for a restart. Start with a failing test for the check in the tick loop; the `Breaker` class itself already has tests.
- **Until then:** restart the keeper when its `/health` endpoint says `breaker-open`.

## Nothing tells the operator that LPs are waiting for the hedge's gain

Came up with audit finding 04 (the share price counts USDC that the vault cannot pay).

- **Problem:** what the hedge earns stays on HyperCore until the operator pays it in (`scripts/base-stack.sh <net> pay-gain`). Until then the last LPs out wait in the queue. Only `base-stack.sh status` shows it.
- **To do:** in [`alerts.ts`](packages/bots/src/alerts.ts), alert when `queuedShares()` and `hedgeGain()` are both above zero. Vaults deployed before finding 04's fix don't have `hedgeGain()`, so add it together with the redeploy.

## The vault card doesn't say when a queued withdrawal can be claimed

Came up with audit finding 06 (a late LP claims before earlier queued LPs).

- **Problem:** the queue is now paid in order, so an LP can have a queued withdrawal, see USDC in the vault and still have to wait for the LPs in front. [`VaultCard`](packages/web/src/components/try/VaultCard.tsx#L58) shows "Claim queued" all the same, and pressing it only says "This would fail on-chain (NothingToClaim)". Nothing is sent, so it costs no gas.
- **To do:** simulate `claimQueued` for the connected wallet. While it reverts with `NothingToClaim`, disable the button and say that earlier requests are paid first.

## The operations list misses a buy-back that sells nothing

Came up with audit finding 09 (two sales leave a short twice the allowed drift).

- **Problem:** at the drift limit, `unwindStep` only buys the short back. That order shows in the activity feed but is missing from the operations list. Display only, no funds at risk.
- **Cause:** [`buildOperations`](packages/api/src/operations.ts#L17) starts an operation only on `LiquidationTaken` or `Unwound`. This step emits only `HedgeSent`, and [an order is left out](packages/api/src/operations.ts#L96) once the operation before it is confirmed.
- **Checked:** reproduced in an API unit test on 2026-12-30.
- **To do:** when a `HedgeSent` arrives after the last operation is confirmed, give it its own operation or add it to the last one. Start with a failing test in `operations.test.ts`.

## With Chainlink CRE on, a late report can still send the short twice

Came up with audit finding 10 (the gateway settles an order against an old position). That fix didn't cause it: the old gateway does the same. Unlike most other entries, the fix belongs in the contracts. It can't happen while CRE is off, as on the live stack. Fix it before turning CRE on.

- **Problem:** CRE reads the position before HyperCore fills the short, but its report lands after the relayer's acknowledgement. If the relayer's HyperCore clock is also a second or more behind CRE's, the gateway takes the old position as the newer one, and `syncHedge` sends the short again.
- **Cause:** [`_post`](contracts/src/remote/HyperCoreGateway.sol#L177) compares the two sources by time alone, and their clocks can differ. [`syncHedge`](contracts/src/remote/Seiz3VaultRemote.sol#L344) checks `settled()` only while an order is pending, so a report that lands after the short is confirmed does the same harm.
- **Checked:** in Foundry tests on 2026-12-30, with the relayer's clock one second behind, a liquidation of 40 NVDA ended with a short of 80, whether the report landed before or after the sync. With equal clocks it stayed at 40.
- **To do:** in `_post`, ignore a CRE report unless its time is at least a few seconds after the last acknowledgement (`executedAt`). A trial with 10 seconds stopped both cases, and the other contract tests still passed. The margin has to be larger than the clocks can differ, so measure that first. Letting only the relayer's snapshots settle orders is not enough: it misses the report that lands after the sync. Check that the margin also covers the audit's lead "A DON snapshot can mix one node's time with another node's position". Start with a failing test for both cases.
- **Until then:** keep CRE off for the gateway (`scripts/base-stack.sh sepolia cre-forwarder off`).

## With Chainlink CRE on, any workflow can report until ours is pinned

Came up with audit finding 18 (RiskParams accepts market reports from any caller of the forwarder), and is a lead in the audit report ("The production forwarder path pins no workflow"). It can't happen while CRE is off, as on the live stack. Fix it before turning CRE on.

- **Problem:** Chainlink's production forwarder checks that a report is signed, not whose workflow it comes from. Without a pinned workflow, somebody else's could stop every liquidation through RiskParams, or set the vault's share price through the gateway.
- **Cause:** nothing in the repository calls `setExpectedWorkflowId` or `setExpectedAuthor`. [`DeployRemote`](contracts/script/DeployRemote.s.sol#L75) with `CRE_PRODUCTION=true` trusts the forwarder and stops there, and [`cre-on`](scripts/base-stack.sh#L812) doesn't check for a pin.
- **Not checked:** who can deploy a workflow that writes to our contracts. Chainlink's guide for consumer contracts tells you to pin the workflow id either way.
- **To do:** pin the workflow id on both contracts when the production forwarder is set, and have `cre-on` refuse that forwarder without a pin. The gateway takes reports as soon as it trusts a forwarder, so for it the pin has to come first.
- **Until then:** keep CRE off (`scripts/base-stack.sh sepolia cre-forwarder off`).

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

## Margin moved by hand can still raise the share price

Came up with audit finding 15 (activation adds the hedge margin to the share price) and belongs to finding 21. This one is in the contracts. It can't happen with `scripts/base-stack.sh <net> margin <usdc>`, which does the steps in order and waits.

- **Problem:** there are two ways to get it wrong by hand. The operator sends margin without [`startMarginMove`](contracts/src/remote/Seiz3VaultRemote.sol#L555), or calls [`unpause`](contracts/src/remote/Seiz3VaultRemote.sol#L585) before the gateway shows the transfer. Either way the next snapshot counts the top-up as the hedge's gain, and whoever deposited just before it takes a part. When margin is taken out it is the other way round: the LPs pay for it.
- **Cause:** `unpause` books what the gateway shows, which can be up to `maxStateAge` (120 seconds) old. It isn't told how much was sent.
- **Checked:** in Foundry tests on 2026-12-30, a depositor as large as the only other LP left with half of the top-up both ways, paid with the other LP's USDC. With the steps in order it gained nothing. On 2026-12-31, half of 20,000 USDC of margin taken out and `unpause` called too early cost the only LP 10,000 of its 100,000 USDC; in order, nothing.
- **To do:** give `startMarginMove` the amount, as `activateCore` has now, and let `unpause` revert until the gateway shows it. An open short's result and the fees blur the amount, so allow for that (the script counts half of it as shown). The contract can't see margin sent without `startMarginMove`: the bots could raise an alert for it.
- **Until then:** move margin only with the script.

## The new `activate` hasn't run on Base Sepolia yet

Came up with audit finding 15 too. The live vault was activated with the old code and can't be upgraded, so the fix arrives with the redeploy.

- **What changed:** `scripts/base-stack.sh sepolia activate` now reads the hedge account's balance from HyperCore, passes it to `activateCore` and waits until the gateway shows the same. `activateCore` reverts with `LowMargin` on any other amount, and on 0: also when the gateway still shows margin that has left the account, which the LPs used to pay for (found while checking finding 20). It also refuses while the account has 12 USDC or more of NVDA open (next entry), and says how to close it.
- **Checked:** the whole command on a local stack with the real relayer, and reading a balance from HyperCore's testnet. Not the two together.
- **To do with the redeploy:** fund the hedge account, start the relayer, run `activate`, and check that the "operator margin" it prints is all that the hedge account holds. Do this before LPs deposit.

## Activated by hand, a new vault can take over an old vault's short

Came up with audit finding 20 (liquidation before activation), and is a lead in the audit report ("Two vaults can share one hedge account"). Fixed in `scripts/base-stack.sh <net> activate`, which refuses. What is left is in the contracts: `activateCore` called by hand doesn't check.

- **Problem:** every deploy uses the same hedge account. If an earlier vault's short is still open there at activation, the new LPs carry what it earns or loses, without any stock against it, until somebody calls `syncHedge`.
- **Cause:** [`activateCore`](contracts/src/remote/Seiz3VaultRemote.sol#L542) checks the account's balance, not its position.
- **Checked:** in a Foundry test on 2026-12-31, with 40 NVDA left short, a price drop of 10% raised `totalAssets` from 100,000 to 100,782 USDC. A rise costs the LPs as much. The script was checked on a local stack with the real relayer: it refused, a stranger closed the short through the new vault, and then it activated. The live hedge account had no position on 2026-12-31.
- **To do:** in `activateCore`, `if (_shortNotional(_shortOnCore(), _corePxUsdc(_oraclePx())) >= MIN_LIQUIDATION) revert HedgeDrift();`. It takes 56 of the 80 bytes left, and findings 22 and 28 need 26, so make room first (see "The vault is close to the contract size limit").
- **Until then:** activate only with the script.

## The price moves during a margin move are the operator's

Came up while checking finding 20, and belongs to finding 21. By design since finding 04 and in the README, but it can cost either side real money. It needs a vault with stock.

- **Problem:** between `startMarginMove` and `unpause` the share price follows the stock but not the short. The LPs keep the stock's price move, and the operator gets the opposite one on its margin.
- **Cause:** [`_countedCoreUsdc`](contracts/src/remote/Seiz3VaultRemote.sol#L192) holds the HyperCore part still, and [`unpause`](contracts/src/remote/Seiz3VaultRemote.sol#L585) books everything that changed as margin, the short's result included.
- **Checked:** in a Foundry test on 2026-12-31 with 40 NVDA hedged. The price rose 9% during a move: the LPs gained 704 USDC and the operator's margin lost 704.
- **To do:** once `startMarginMove` knows the amount (see "Margin moved by hand can still raise the share price"), let `unpause` book only that and leave the short's result to the LPs. An LP who leaves during the move would then still take a price move from the others, so decide whether exits wait too.
- **Until then:** move margin while the vault holds no stock, or keep the move to a minute or two.

## The new vault needs the new keeper and risk engine first

Came up with audit finding 16 (a liquidation spends the USDC that queued LPs wait for). The code is done; this is about the order of the redeploy.

- **Problem:** the new vault refuses a liquidation that would spend what the withdrawal queue is owed. The keeper that runs today doesn't know about the queue: it tries that liquidation again and again, and stops selling the stock that would pay the queue.
- **The two go together:** the keeper now sends `queueOwed` to the risk engine, which refuses a request without it. With a new risk engine and an old keeper, the keeper does nothing at all, not even `syncHedge`.
- **Checked:** on a local stack on 2026-12-30, the old keeper on the new vault sold stock once, then had 86 liquidations refused in 90 seconds, and the queued LP wasn't paid. With the new keeper the LP was paid after 16 seconds.
- **Finding 17 needs the new keeper too:** after a margin top-up, only the keeper's next sync sends a short that HyperCore closed. The old keeper never sends that sync. On a local stack on 2026-12-30 it left the stock without a short and deposits open until the run ended. With the new keeper the short was sent within 5 seconds. If it happens, anyone can call `syncHedge()` on the vault.
- **To do with the redeploy:** update both before the new vault goes live, or together with it. They work with the old vault too. `pnpm base:up` rebuilds the image they share. On the VPS, add `--build` to the command in [`docker-compose.vps.yml`](docker-compose.vps.yml#L3), or the old image keeps running.

## Stock without a short can't be sold until finding 28 is fixed

Came up with audit finding 17 (`syncHedge` clears the margin pause by itself). It belongs in the contracts: the open findings 28 and 22. What is below is what they have to keep of 17's fix.

- **Problem:** when HyperCore closes the short for lack of margin and the account can't carry a new one, the vault now stays paused with nothing in flight. Selling the stock would be the way out, but `unwindStep` and the hook refuse it. The only way out today is more margin.
- **Cause:** [`_saleLimit`](contracts/src/remote/Seiz3VaultRemote.sol#L693) and the hook's [`_capacity`](contracts/src/remote/Seiz3HookRemote.sol#L203) refuse a short that is too small as well as one that is too big. The keeper simulates `unwindStep` on every tick meanwhile. It reverts, nothing is sent, and the breaker doesn't count it.
- **For 28:** make both checks one-sided, `if (gap > int64(room)) revert HedgeDrift();` in the vault and the same in the hook. Five tests expect the old rule and have to change: `test_unwind_neverSellsStockTheShortDoesNotCover`, two in `UnwindDrift.t.sol` and two in `HookFillDrift.t.sol`.
- **For 22:** the report's diff takes the shortfall from the short alone. For stock without a short that is 0, and the keeper [syncs a paused vault with no shortfall](packages/keeper/src/riskCalc.ts#L450), so it would send a useless sync on every tick until its breaker opens. Take the larger of the short and the stock in [`marginShortfall`](contracts/src/remote/Seiz3VaultRemote.sol#L504).
- **Checked:** in a Foundry test on 2026-12-30 with both changes on top of 17, `unwindStep` sold all 40 NVDA in 20 steps without an order to HyperCore, and the vault opened again. With the report's diff for 22 the shortfall was 0 instead of 10,177 USDC. Both changes together leave 55 bytes of the vault.
- **Until then:** top up with `scripts/base-stack.sh <net> margin <usdc>`. The bots' low-margin alert says how much is missing. Send at least that: with less, the vault may still send the short, but it stays paused.

## An LP who queues and never claims costs the others part of their gains

Came up with audit finding 16 too. This one belongs in the contracts, with a small change in the keeper and the web app. No deposits at risk.

- **Problem:** what a queued LP is owed is set aside until it claims, and its shares keep earning meanwhile. If it never claims, its USDC buys no stock, but it still takes its part of every gain.
- **Cause:** only the LP itself can call [`claimQueued`](contracts/src/remote/Seiz3VaultRemote.sol#L276).
- **Checked:** in Foundry tests on 2026-12-30, with half of the shares queued and enough USDC to pay them. The other LPs earned 539 USDC from two liquidations, and 1,079 from the same two when the queued LP claimed first. It isn't worth doing on purpose: the LP earned 539 too, and 1,618 if it hadn't queued at all, because the vault could then take six. Nobody can join the queue while the vault has USDC to spare.
- **To do:** let anyone claim for an LP, `claimQueued(address lp)`, which still pays only that LP, and have the keeper call it once there is USDC for the queue. The web app's [claim button](packages/web/src/components/try/VaultCard.tsx#L62) then passes the wallet's address. It takes 53 bytes of the vault (see the next entry).
- **Decide first:** whether a stranger may choose when a queued LP is paid. See [the improvement notes](improvement-notes.md).

## The vault is close to the contract size limit

Came up with audit finding 14. This one belongs in the contracts. It doesn't block anything yet: the fixes up to 17 fit, and so do 22 and 28.

- **Problem:** a contract can have at most 24,576 bytes. `Seiz3VaultRemote` has 81 left with the fixes up to 17, and 80 with 20. Measured on 2026-12-30 with a trial of 28 and 22 on top: 55 left. Findings 18 and 19 don't change the vault, 20 takes one byte. 27 still might.
- **To do when a fix doesn't fit:** remove the five functions that only revert with [`NoBridge`](contracts/src/remote/Seiz3VaultRemote.sol#L134) (`topUpMargin`, `withdrawMargin`, `sweepSpotToDex`, `setMarginDepositDex`, `addApiWallet`), three of them also from [`ISeiz3Vault`](contracts/src/interfaces/ISeiz3Vault.sol). Only `test_marginMoves_haveNoBridge` calls them. That leaves 311 bytes instead of 81.
- **If that isn't enough:** `optimizer_runs = 1` in `foundry.toml` saves about 350 bytes more, but every call then costs a little more gas.
- **Also then:** the README's contract notes still give an old size. Measure it once all fixes are merged.

## A price jump within the hook's 15 seconds still goes to the buyer

Came up with audit finding 19 (the hook sells at a price up to 120 seconds old). The fix stops sales at an older price; this is what it leaves open.

- **Problem:** the hook sells on a snapshot of up to 15 seconds (`maxFillAge`). If HyperCore's price rises by more than the spread (0.10% while the market is open) in that time, a buyer can still buy under it. The most it can take is one fill per snapshot, 2 NVDA with the default `maxUnhedged`: a jump of 1% costs the vault about $4.
- **To do:** let the [relayer](packages/relayer/src/relayer.ts#L71) also post as soon as the oracle has moved by about half the open spread while the vault holds stock. Use HyperCore's websocket for the price: a snapshot counts about 24 towards the 1,200 a minute that one IP address may request, so asking every second is too much.
- **Until then:** a wider `spreadOpenBps` (`setSettings` on the hook) covers bigger moves, at a worse price for every buyer.

## The new hook needs the new relayer

Came up with audit finding 19 too. The code is done; this is about the redeploy.

- **Problem:** the hook sells only at a price of at most 15 seconds, and the relayer that ran until now posts every 30 (`HEARTBEAT_MS=30000` in `.env.local`, to save gas). With that relayer the new hook is closed about half the time and buyers get the curve. No funds at risk.
- **Checked:** the live gateway's snapshots over two separate hours in December 2026: one every 31 seconds, 1 second old when it lands (2 at most). A limit of 15 seconds is closed 52% of that time.
- **To do with the redeploy:** update the relayer before the new hook goes live, or together with it. It works with the old contracts too. `HEARTBEAT_MS` can stay at 30000: the new relayer posts every 10 seconds by itself while the vault holds stock.

## The live relayer has run out of gas

Found while checking finding 19 on 2026-12-31. Nothing to fix in the code.

- **Problem:** the last snapshot on Base Sepolia is from 2026-12-26 19:02 UTC. The relayer's account `0x6011da83A1E548ea07bf842c85F4dAFe607F40cB` holds 0.0000003 ETH, about one snapshot's worth. Until it posts again, the live vault takes no liquidations, deposits or withdrawals.
- **To do:** send it Base Sepolia ETH. A snapshot costs about 0.00000027 ETH, so a day takes 0.00075 ETH at one every 31 seconds, and 0.0021 ETH if the vault holds stock all day. 0.05 ETH lasts at least three weeks at that gas price.
- **Then check:** `scripts/base-stack.sh sepolia status` shows the snapshot's age. If it stays old, the relayer itself is down too: restart it.

## The demo buyer moves the pool when the hook has nothing to sell

Came up with audit finding 19 too. Demo only, and rare with the new relayer.

- **Problem:** when the hook offers nothing, the bots' buyer [pushes the pool up to the ask](packages/bots/src/evmBots.ts#L168) first. That used to mean the pool was too low. It can now also mean the snapshot is too old, and then the push costs gas and pool fees for nothing.
- **To do:** skip the round when the gateway's last snapshot is older than the hook's `maxFillAge()`. Hooks deployed before this fix don't have it, so change it together with the redeploy.

## The audit fixes aren't live until the redeploy

Applies to every finding, not just 19. Nothing to fix in the code.

- **Problem:** the vault, the hook, the gateway and `RiskParams` on Base Sepolia can't be upgraded, so they keep the audit's bugs whatever is merged. Sending the relayer ETH gets the live stack running again, but on the old contracts. It is fine for a testnet demo; don't put real money in.
- **When:** redeploy once, after the audit is done. Findings 22 and 28 still change the vault, and 28 the hook too, so an earlier redeploy would have to be repeated.
- **From where:** the top branch of the stack, or after merging all of its pull requests. `main` and `improve-contract` don't have the fixes yet.
- **Before the new contracts, or together with them:** the new relayer, keeper and risk engine, and ETH for the relayer. The new stack uses the same relayer account unless `BASE_RELAYER_PRIVATE_KEY` changes. The other entries that mention the redeploy have the details.
