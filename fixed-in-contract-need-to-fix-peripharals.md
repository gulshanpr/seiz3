# Fixed in the contract, still to fix in the peripherals

Follow-ups outside the contracts (keeper, relayer, API, bots, web) that came up while fixing the audit findings. Remove an entry once it is fixed.

## A buyer who returns after every sync still blocks the unwind

Came up with audit finding 07 (a very small hook purchase restarts the unwind cooldown). Unlike most other entries, the fix belongs in the contracts: it is audit finding 12 (the hook accepts a fill below the hedge minimum). Don't treat unwind blocking as solved until that one is fixed.

- **Problem:** finding 07's fix stops a purchase from restarting the cooldown, but a buyer who takes 0.001 NVDA after every sync still keeps the vault from unwinding. `unwindStep` now reverts with `HedgePending` instead of `Cooldown`.
- **Cause:** every hook sale queues a buy-back, whatever its size, and [`unwindStep`](contracts/src/remote/Seiz3VaultRemote.sol#L402) waits until it is confirmed. The hook has no minimum: [`_fill`](contracts/src/remote/Seiz3HookRemote.sol#L234) only turns down a sale of zero.
- **Checked:** in a Foundry test on the fixed vault on 2026-12-30, 150 purchases blocked every unwind for 15 minutes, three cooldowns in a row. They cost the buyer about $30, and the buyer keeps the stock.
- **To do:** fix finding 12: give the hook a minimum sale, and send anything smaller to the curve. A buyer can still block the unwind after that, but has to buy real amounts of the vault's stock at the ask to do it.
- **Until then:** if it happens, the owner can turn hook sales off (`fillsEnabled: false` in the hook's `setSettings`, with the other settings unchanged). Purchases then go to the curve and unwinds run again.

## A last short under $10 keeps the vault paused

A lead in the audit report ("A last short below $10 can keep the vault paused"), confirmed while checking finding 09, which didn't cause it. This fix belongs in the contracts too, next to finding 12.

- **Problem:** if the last piece of stock sold is worth under $10, HyperCore rejects its buy-back. The vault retries until `maxTries`, then pauses, and takes no liquidations or deposits.
- **Cause:** with no stock left, [`_isHedged`](contracts/src/remote/Seiz3VaultRemote.sol#L735) accepts only a fully closed short, however small the rest is.
- **Checked:** in a Foundry test on 2026-12-30, with a mock that rejects orders under $10, 0.04 NVDA of short stayed open and the vault stayed paused. `unpause` alone doesn't help: the next sync pauses it again. [`MockHyperCore`](contracts/test/utils/MockHyperCore.sol#L137) doesn't enforce the minimum, so the normal tests miss this.
- **To do:** don't let a sale leave a last piece worth under $10, in `unwindStep` as well as in the hook. Make `MockHyperCore` reject orders under $10. Confirm on testnet that HyperCore also rejects a small order that closes a short completely.
- **Until then:** `unpause`, then liquidate before the next `syncHedge`. That worked in the test, but the keeper may sync first.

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
- **Cause:** [`_post`](contracts/src/remote/HyperCoreGateway.sol#L177) compares the two sources by time alone, and their clocks can differ. [`syncHedge`](contracts/src/remote/Seiz3VaultRemote.sol#L339) checks `settled()` only while an order is pending, so a report that lands after the short is confirmed does the same harm.
- **Checked:** in Foundry tests on 2026-12-30, with the relayer's clock one second behind, a liquidation of 40 NVDA ended with a short of 80, whether the report landed before or after the sync. With equal clocks it stayed at 40.
- **To do:** in `_post`, ignore a CRE report unless its time is at least a few seconds after the last acknowledgement (`executedAt`). A trial with 10 seconds stopped both cases, and the other contract tests still passed. The margin has to be larger than the clocks can differ, so measure that first. Letting only the relayer's snapshots settle orders is not enough: it misses the report that lands after the sync. Check that the margin also covers the audit's lead "A DON snapshot can mix one node's time with another node's position". Start with a failing test for both cases.
- **Until then:** keep CRE off for the gateway (`scripts/base-stack.sh sepolia cre-forwarder off`).

## Seeding a pool stops the pool bot until it is restarted

Came up with audit finding 11 (the seed script trusts an existing pool price). That fix didn't cause it: the old script does the same.

- **Problem:** if `scripts/base-stack.sh <net> seed deep|thin` runs while the bots are running, the pool bot can't move the pool any more. Once the pool is more than 1.5% off HyperCore's oracle, the vault can't unwind either (`OracleBand`). The bots log an error every round but don't recover by themselves.
- **Cause:** both use the deployer's account and the same `PoolSeeder`. The bot approves it without limit once and [remembers that](packages/bots/src/evmBots.ts#L51). [`SeedPool`](contracts/script/SeedPool.s.sol#L161) then replaces the approval with exactly what the seed takes, on purpose, and the seed uses all of it up. The bot never checks again. Its error also [ends the round](packages/bots/src/index.ts#L45), so the demo buyer and the utilization bot, which come after it, don't run.
- **Checked:** in a Foundry test on 2026-12-30: unlimited approval, a top-up of the seed, then `swapToPrice` as the bot calls it. It reverts with `ERC20InsufficientAllowance` in both directions, on both pools, with the old script and the new one.
- **To do:** in `rebalancePool` and `approveOnce`, read the allowance every time instead of remembering it, and approve again when it is too low. Don't loosen the approvals in `SeedPool`: they are what protects the seed. For the same reason the bot must not renew its unlimited approval halfway through a seeding: until pools are seeded in one transaction (next entry), let `seed` refuse to run while the bots do.
- **Until then:** stop the bots before seeding a pool and start them again afterwards.

## A stranger can hold up the seeding of a new pool

Came up with audit finding 11 too. No funds at risk: the seed goes in at the oracle price or not at all. It matters when new pools are seeded, for example after a redeploy.

- **Problem:** two ways to block it, both cheap on a testnet. A stranger can move the empty pool between the script's transactions, which costs only gas, and the last one reverts. Or they can leave liquidity at a wrong price, and the script stops with `PoolOffOracle` when moving through it takes more than 1% of the seed ([`MOVE_BUDGET_BPS`](contracts/script/SeedPool.s.sol#L40)).
- **Cause:** the script moves the pool and adds the liquidity in separate transactions, and its budget is fixed.
- **Checked:** both are in `SeedPoolPrice.t.sol`. The budget protects less than it seems to: in a fuzz test on 2026-12-30, moving the pool to the oracle through a stranger's liquidity left the operator better off every time, because each trade on the way is at a better price than the oracle's.
- **To do:** give [`PoolSeeder`](contracts/src/mocks/PoolSeeder.sol#L54) one owner-only function that moves the pool to a given price and adds the liquidity in the same transaction, with a maximum for each token, and let the script use it. Let the operator raise the budget for one run with an environment variable. This needs a new `PoolSeeder`, so do it together with the redeploy.
- **Until then:** run the script again when the last transaction fails. For `PoolOffOracle`, raise `MOVE_BUDGET_BPS` for that run.

## The seed script doesn't read the vault's oracle band

Came up with audit finding 11 too. Minor: nothing is wrong while the vault keeps the default band of 1.5%.

- **Problem:** if the owner tightens the band with `setParams`, the script still leaves a pool alone that is up to 1.5% off. The vault then can't unwind into it until the pool bot has moved it.
- **Cause:** the script takes the band from [`DeployHelpers.defaultRisk()`](contracts/script/SeedPool.s.sol#L116), not from the deployed `RiskParams`.
- **Checked:** in a Foundry test on 2026-12-30, with the vault's band at 0.5%, a pool 1% off was seeded where it was.
- **To do:** read `params().oracleBandBps` from the `riskParams` address in the deployment file.
