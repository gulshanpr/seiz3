# Improvement notes

Design questions that are still open. None of them is urgent or puts deposits at risk. Bugs and redeploy steps are in [the follow-ups file](fixed-in-contract-need-to-fix-peripharals.md). Remove an entry once it is decided.

## Should anyone be able to trigger a queued LP's payout?

Came up with audit finding 16 (a liquidation spends the USDC that queued LPs wait for).

- **Today:** only the LP itself can call [`claimQueued`](contracts/src/remote/Seiz3VaultRemote.sol#L276). If it never does, its USDC sits idle in the vault while its shares keep taking a part of every gain.
- **The idea:** `claimQueued(address lp)`, which anyone can call and which still pays only that LP. The keeper would call it once there is USDC for the queue.
- **For it:** the other LPs no longer share their gains with someone whose USDC does no work.
- **Against it:** a stranger could then choose when a queued LP is paid. Paid early, the LP loses its part of the gains that haven't vested yet (they vest over a day); the LPs who stay get it.
- **Cost:** 53 bytes of the vault, which has 124 left with the fixes up to finding 16. The keeper and the web app's claim button change with it.
- **If the answer is yes:** the test numbers and the steps are in the follow-ups file, under "An LP who queues and never claims costs the others part of their gains".
