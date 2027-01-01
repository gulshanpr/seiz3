# Accepted risks

Audit leads we looked at and decided not to fix in code, with the reason for each and what would change our mind. They come from the 27 leads in [the audit report](.solidity-auditor/runs/20261223-030250/full-report.md#leads), checked on 2027-01-02. The last entry isn't from the report: it is what one of the lead fixes leaves open.

The other leads are fixed, except three about Chainlink CRE. CRE is off, so those three wait until somebody turns it on.

Work that is still to do is in [the follow-ups file](fixed-in-contract-need-to-fix-peripharals.md), and open design questions are in [the improvement notes](improvement-notes.md).

## The relayer and its key

### 1. A snapshot dated ahead hides the true ones for up to a minute

- **Risk:** the gateway takes a snapshot dated up to 60 seconds ahead and ignores every older one until that time has passed.
- **Why accepted:** HyperCore's clock can run a little ahead of the block's, so some room is needed. Only the relayer's key can post one, and with that key there is worse to do (next entry). In a test the next true snapshot was back within the minute.
- **Look again if:** a second source of snapshots is turned on.

### 2. One relayer key sets the share price and places the orders

- **Risk:** the relayer posts every snapshot, and nothing on chain can check what it says about the account. Whoever steals its key can set the share price and redeem the vault's idle USDC. By default the same key also trades the hedge account.
- **Why accepted:** it is a trusted role. Base has no other source for the account's state while CRE is off. The owner can replace the key with `setRelayer`.
- **Look again if:** real money goes in. Then at least use a separate key for posting (`BASE_RELAYER_PRIVATE_KEY`) and limit how far one snapshot may move the account's value.

### 3. An order is public before it reaches HyperCore

- **Risk:** `OrderRequested` shows side, size and limit price on Base a few seconds before the relayer places the order. A trader can put an offer right at the limit.
- **Why accepted:** the vault and HyperCore are on different chains, so the order has to be written down first. The limit caps the cost at `hedgeCapBps` (1%) off the oracle. The hook's ask covers that for its buy-backs, and a liquidation's discount covers it for the short.
- **Look again if:** fills are regularly at the limit. A lower `hedgeCapBps` is the way to make it cheaper.

## What a pause doesn't stop

### 4. LPs can leave while the owner has paused the vault

- **Risk:** somebody who got in through a wrong share price can still redeem after the owner pauses.
- **Why accepted:** on purpose. A pause stops liquidations, sales and deposits, but the owner must not be able to lock LPs in. While the vault holds stock, every exit waits for the next snapshot and pays the lower of two prices.

### 5. Anyone can call `syncHedge` under an owner pause

- **Risk:** the vault can send new orders to HyperCore after the owner paused it.
- **Why accepted:** a sync only moves the short towards the stock. Without it, a pause in the middle of a hedge would leave the LPs with bare stock until somebody unpauses. In a test a sync under a pause restored the hedge and the vault stayed paused. Harm needs a wrong snapshot (entry 2).

### 6. `syncHedge` prices its orders from the gateway alone

- **Risk:** a wrong snapshot becomes a real order on HyperCore, with no second price to compare it with.
- **Why accepted:** the price only sets the order's limit, and HyperCore fills near its own price or not at all. Liquidations and sales do compare the oracle with a second price, but a sync belongs to no market or pool, and refusing one would leave stock without its short. Harm needs the relayer's key (entry 2).

## The share price

### 7. It doesn't include what selling the stock costs

- **Risk:** the stock counts at the oracle price, but a sale brings up to `maxSlippageBps` less and its buy-back can cost up to `hedgeCapBps` more. An LP who leaves early leaves that cost to the others.
- **Why accepted:** the gain of a liquidation is locked for a day and pays for these costs first, and the vault usually sells within that day. In a test with everything vested and the pool 0.5% under the oracle, an LP with a third of the vault left 67 USDC of cost to the others, on 40 NVDA. That was with `maxSlippageBps` at 1%.
- **Look again if:** the vault often holds stock for more than a day.

### 8. A stock split changes the NVDAx balance but not `inventory`

- **Risk:** the vault keeps its own count of the stock. After a split or a dividend, real xStocks change every balance, and the vault's hedge and share price would go by the old count.
- **Why accepted:** the live token is `MockNVDAx`, which has no splits.
- **Look again if:** the vault is to hold real xStocks. This has to be solved first, together with the next entry.

### 9. The vault doesn't see a change of the NVDAx multiplier

- **Risk:** the same cause from the other side: the oracle price would change with a 10:1 split, the count wouldn't, and the stock would count for a tenth. The extra tokens could only leave through `rescue`.
- **Why accepted:** as above, `MockNVDAx` has no multiplier.
- **Look again if:** as above. Until then, don't point a deploy at a token with a multiplier.

## The hedge account

### 10. The margin check assumes cross margin

- **Risk:** the vault counts the whole account on the xyz DEX as margin for its short. HyperCore would close an isolated short on that position's own margin, much earlier.
- **Why accepted:** the account uses cross margin, checked on 2027-01-02. The gateway's `isIsolated: true` is a fixed value that nothing reads.
- **Look again if:** the vault gets another hedge account, or anybody changes its margin mode.

### 11. Spot USDC is added to the DEX balance

- **Risk:** if HyperCore's account value already included the spot balance, the same USDC would count twice.
- **Why accepted:** it doesn't in HyperCore's standard mode, which the account is in. On 2027-01-02 it had 100.98 USDC on xyz and 1.00 in spot, each counted once.
- **Look again if:** the account is ever switched to unified or portfolio-margin mode. There the two are one balance. The follow-ups file has a check for the relayer to do.

### 12. A huge position turns `rawUsd` negative

- **Risk:** `accountMarginSummary` converts the position's value to a signed number without a range check, so a big enough one wraps or reverts.
- **Why accepted:** it takes a position of over 9 trillion USDC, so only a forged snapshot gets there. Nothing of ours reads `rawUsd`, and the vault's own margin reads no longer go through that function. Only the dashboard's API still calls it, for the account's value.

## The pool

### 13. Whoever controls the pool's liquidity can take up to `maxSlippageBps` per sale

- **Risk:** somebody can move the pool under the oracle, let the vault sell there (anyone may call `unwindStep`), and move it back. With most of the liquidity their own, the pool's fees come back to them, so it costs them next to nothing. They can take up to 1.55% of what is sold: about 6 USDC on a sale of 2 NVDA at 195 USDC.
- **Why accepted:** the limit has to be that high for the vault to sell after the bell, when the pool may rest up to 1% under the oracle. Before the small leads were fixed it was 1%, and the vault couldn't sell from about 0.7% under. One sale is at most `maxUnhedged`, with a cooldown in between, and the vault bought the stock at about 6.9% under the oracle.
- **The demo script stays at 1.5%** (`MAX_SLIPPAGE_BPS` in `RemoteActors.s.sol`). On its thin pool with `maxImpactBps` at 120, a sandwich earned 1.37 USDC per sale at 1.5% and 1.76 at 1.9%. Raise it only if a demo sale gets stuck.
- **Look again if:** the hook's fees or `maxImpactBps` change. The limit should never be higher than they need; a test holds the defaults to that.
