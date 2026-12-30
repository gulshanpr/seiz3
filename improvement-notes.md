# Improvement notes

Design questions that are still open. None of them is urgent or puts deposits at risk. Bugs and redeploy steps are in [the follow-ups file](fixed-in-contract-need-to-fix-peripharals.md). Remove an entry once it is decided.

## Should anyone be able to trigger a queued LP's payout?

Came up with audit finding 16 (a liquidation spends the USDC that queued LPs wait for).

- **Today:** only the LP itself can call [`claimQueued`](contracts/src/remote/Seiz3VaultRemote.sol#L307). If it never does, its USDC sits idle in the vault while its shares keep taking a part of every gain, which the others only get once it claims.
- **The idea:** `claimQueued(address lp)`, which anyone can call and which still pays only that LP. The keeper would call it once there is USDC for the queue.
- **For it:** the other LPs get their gains in full, without waiting for someone whose USDC does no work.
- **Against it:** a stranger could then choose when a queued LP is paid, for example while the share price is low. The LP might rather wait for it to recover, up to the price at its request. The older argument, that an LP paid early loses gains that haven't vested yet, is gone since finding 26's fix: a queued LP no longer gets them.
- **Cost:** 53 bytes of the vault, which has 77 left with the fixes up to finding 26. The keeper and the web app's claim button change with it.
- **If the answer is yes:** the test numbers and the steps are in the follow-ups file, under "An LP who queues and never claims costs the others part of their gains".
