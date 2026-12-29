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
