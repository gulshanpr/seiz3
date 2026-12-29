# Fixed in the contract, still to fix in the peripherals

Follow-ups outside the contracts (keeper, relayer, API, bots, web) that came up while fixing the audit findings. Remove an entry once it is fixed.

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
