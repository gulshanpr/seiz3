<img src="packages/web/public/brand/seiz3-mark.svg" alt="seiz3" width="64" height="64">

# Seiz3

A vault that buys seized stock collateral from Morpho, shorts the same stock on HyperCore, then sells the stock through Uniswap v4 while closing the short: buyers on the vault's pool are filled from its hedged stock by a v4 hook, and the keeper pushes whatever nobody buys. A market feed tells the contracts whether the stock market is open and how much HyperCore's book can hedge: on the live stack the bots set it as RiskParams' owner (`market` bot); a Chainlink CRE workflow that does the same, plus a DON-signed snapshot of the hedge account, is in [`packages/cre`](packages/cre) but no longer runs.

Live on Base Sepolia at [seiz3.xyz](https://seiz3.xyz) (API: [api.seiz3.xyz](https://api.seiz3.xyz)).

## Architecture

The vault lives where Morpho and Uniswap both have their own deployments: Base Sepolia. Morpho Blue `0xBBBB…FFCb` (no IRM and AdaptiveCurveIrm, 77% and 38.5% LLTVs enabled) and the v4 PoolManager `0x05E7…3408` are theirs; nothing of either is redeployed. The short lives on HyperCore testnet (xyz:NVDA), in a hedge account the relayer controls.

```
Base Sepolia                                              HyperCore testnet
Morpho (theirs) ─liquidate─► Seiz3VaultRemote ─placeOrder─► HyperCoreGateway ─► relayer ─IOC─► hedge account (short)
Uniswap v4 (theirs) ◄─ Seiz3HookRemote ─┘   ▲                     ▲   ◄── snapshot + ack ──┘          │
                                                └─ reads (precompile   └── Chainlink CRE: DON-signed snapshot ◄┘
                                                   shapes) ─────────        of the hedge account, + RiskParams
```

| Piece | What it is |
| --- | --- |
| [`Seiz3VaultRemote`](contracts/src/remote/Seiz3VaultRemote.sol) | ERC-4626 USDC vault: liquidates on Morpho, queues the matching short on the gateway, unwinds into Uniswap v4. `syncHedge` waits for the gateway's `settled()`; it can't move margin (the hedge account is funded on HyperCore) |
| [`Seiz3HookRemote`](contracts/src/remote/Seiz3HookRemote.sol) | The v4 hook on the vault's pool: fills buyers from the vault's stock and sets the fee by market hours; its HyperCore reads go through the gateway |
| [`HyperCoreGateway`](contracts/src/remote/HyperCoreGateway.sol) | HyperCore's precompiles + CoreWriter for a chain without them: stores the vault's orders for the relayer, serves the precompile-shaped reads from the last snapshot (newer of relayer / CRE wins; older than `maxStateAge` → reads revert, the vault fails closed, and only LPs can still leave), and `settled()` once every order is acknowledged and the last snapshot came with those acknowledgements or after them |
| [`RiskParams`](contracts/src/RiskParams.sol) | Owner-set caps and market flag (the `market` bot keeps them current), overridden by a CRE report while its feed is on (`maxReportAge` > 0) |
| [`packages/relayer`](packages/relayer) | Places each gateway order on HyperCore from the hedge account (vault's cloid; never twice), posts the account back with the acknowledgement, heartbeats in between (every 10 s or faster while the vault holds stock). `BACKEND=hyperliquid`, or `mock` (MockHyperCore on anvil) |
| [`packages/keeper`](packages/keeper) | Liquidates under-water market C borrowers, syncs the hedge, unwinds in chunks |
| [`packages/cre`](packages/cre) | The CRE workflow (`base-feed/`): market feed → RiskParams, plus every node's own read of the hedge account → one DON-signed snapshot to the gateway |
| [`packages/bots`](packages/bots) | Demo counterparties: oracle follower, pool rebalancer, HyperCore market maker, a buyer through the hook, utilization holder, alerts; and the `market` feed ([`marketFeed.ts`](packages/bots/src/marketFeed.ts)): RiskParams' market flag from the NYSE calendar and its liquidation cap from HyperCore's book |
| [`packages/api`](packages/api), [`packages/web`](packages/web) | Dashboard data (`/snapshot`, `/stream`, faucet relay) and the Next.js dashboard + `/try` tester page |

## Layout

```
seiz3/
├─ contracts/            Foundry (solc 0.8.28 for src/, cancun)
│  ├─ src/               remote/{Seiz3VaultRemote,Seiz3HookRemote,HyperCoreGateway}, RiskParams, interfaces/ISeiz3Vault,
│  │                     libs/{HedgeLib,UnwindLib,Units}, cre/ (Chainlink ReceiverTemplate),
│  │                     mocks/{MockNVDAx,MockUSDC,DemoOracle,NaiveLiquidator,PoolSeeder,Faucet}
│  ├─ script/            RemoteInfra, DeployRemote, CreateMarkets, SeedPool, RemoteExtras, RemoteActors (+ DeployHelpers)
│  └─ test/              unit/ · remote/ (gateway; the whole round on real Morpho + v4 bytecode, MockHyperCore behind a
│                        test relayer; NaiveLiquidator) · fork/ (the same round on Base Sepolia's own Morpho + PoolManager)
├─ packages/
│  ├─ shared/            wagmi-generated ABIs, deployment schema + loader, Snapshot types, unit converters, HL info client
│  ├─ keeper/            Node + viem tick loop (+ the risk-engine stub it asks for each decision)
│  ├─ relayer/           gateway orders → HyperCore, HyperCore state → gateway
│  ├─ api/               Hono: GET /snapshot, GET /stream (SSE), GET /history, POST /faucet, POST /watch
│  ├─ bots/              demo counterparties (see above)
│  ├─ cre/               Chainlink CRE workflow
│  └─ web/               Next.js 16 (App Router, Tailwind 4, TanStack Query, Recharts);
│                        logo SVGs in public/brand/ (mark, glyph, favicon), app icons in src/app/
├─ scripts/              base-stack.sh (deploy + run everything), check-api.sh, vps-deploy.sh
└─ deployments/          <network>.json written by the deploy scripts (git-ignored)
```

All addresses and ABIs reach the off-chain code through one path: `forge build` + `DeployRemote.s.sol` → `deployments/*.json` + `contracts/out` → `@seiz3/shared`.

## Uniswap v4 hook (Seiz3HookRemote)

The vault's NVDAx/USDC pool carries [`Seiz3HookRemote`](contracts/src/remote/Seiz3HookRemote.sol) with a dynamic fee. A buyer of NVDAx is filled from the vault's hedged inventory at the HyperCore oracle price plus a spread, off the curve, and each fill queues the matching reduce-only buy on HyperCore. Whatever the hook doesn't fill goes to the curve at a fee set by market hours.

| What | Where |
| --- | --- |
| Deployed on Base Sepolia | hook [`0x4fbe407b4320E7ADF1323e86509eaC7097052088`](https://sepolia.basescan.org/address/0x4fbe407b4320E7ADF1323e86509eaC7097052088) on Uniswap's PoolManager [`0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408`](https://sepolia.basescan.org/address/0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408) |
| Permissions: `beforeInitialize`, `beforeSwap`, `beforeSwapReturnDelta` | [`SEIZ3_HOOK_FLAGS`](contracts/src/remote/Seiz3HookRemote.sol#L32) |
| The fill: price, size, settle, return the delta | [`beforeSwap` 271–296](contracts/src/remote/Seiz3HookRemote.sol#L271-L296), [`_fill` 300–326](contracts/src/remote/Seiz3HookRemote.sol#L300-L326) |
| What one buy can take, at what ask (also the dashboard's quote) | [`quote` 178–188](contracts/src/remote/Seiz3HookRemote.sol#L178-L188), [`_ask` 192–197](contracts/src/remote/Seiz3HookRemote.sol#L192-L197), [`_capacity` 206–236](contracts/src/remote/Seiz3HookRemote.sol#L206-L236), [`_hedgeable` 241–251](contracts/src/remote/Seiz3HookRemote.sol#L241-L251) |
| The vault's side: send the stock, queue the buy-back | [`Seiz3VaultRemote.onHookFill` 464–481](contracts/src/remote/Seiz3VaultRemote.sol#L464-L481) |
| Address mining and deploy order (hook → vault → `setVault`) | [`DeployRemote.s.sol` 80–100](contracts/script/DeployRemote.s.sol#L80-L100), [`_deployHook` 123–129](contracts/script/DeployRemote.s.sol#L123-L129), [`DeployHelpers.mineHookSalt` 62–78](contracts/script/DeployHelpers.sol#L62-L78) |
| Tests | `test_hookFill_sellsToABuyerAndTheBuyBackIsRelayed` in [`RemoteFlow.t.sol`](contracts/test/remote/RemoteFlow.t.sol), and the same against Base Sepolia's PoolManager in [`BaseSepoliaFork.t.sol`](contracts/test/fork/BaseSepoliaFork.t.sol) |

Rules:

- **Who creates the pool.** Only the hook's owner, by calling the PoolManager directly (`SeedPool.s.sol` does, as the deployer); the hook refuses everyone else, and any router in between. Whoever creates a pool picks its first price, and could take the liquidity added there next.
- **When it fills.** A fill happens under the same rules as `unwindStep`: no owner pause, no hedge in flight, and the short at most `maxUnhedged` over the stock once the fill is out. One fill is at most `maxUnhedged`, on whole Core size units. A short already over the stock (HyperCore rejected or part-filled a buy-back) leaves room for less, and at the limit the hook sells nothing until an unwind buys it back. A short that is too small, or gone, doesn't stop a fill.
- **Smallest fill: 12 USDC** (`MIN_FILL`, at the Core oracle price). HyperCore rejects orders under $10, so the buy-back of a smaller sale would never fill, and `unwindStep` would still wait for it. Smaller purchases go to the curve. A fill also leaves the vault with either no stock or at least that much: the last buy-back has to close the whole short, and HyperCore would reject a smaller one. A buyer can still keep the unwind waiting, but only by buying at least 12 USDC of the vault's stock at the ask after every sync.
- **It leaves the unwind cooldown alone.** The cooldown paces the vault's own sells into the pool (`unwindStep`), and `lastUnwindAt` is the last of those. A fill doesn't wait for it and doesn't restart it: otherwise a small purchase every five minutes would keep the vault from ever unwinding.
- **When it passes.** The hook sells only when the pool trades at or above its ask, so a buyer never pays more than the curve's price. A fill sets the vault's pending hedge, so the next buyer goes to the curve until `syncHedge` confirms the buy-back. The vault's liquidations don't wait for it. Stock that has lost its short needs no buy-back; there the next buyer waits for the gateway's next snapshot.
- **Ask and fee.** Defaults (`setSettings`):
  - spread over the Core oracle: at least 0.10% while the market is open, at least 1% after the bell (see the next rule);
  - curve fee: 0.30% while open, 1% after the bell.
  - The vault's own `unwindStep` sells always pay the open fee.
- **The ask covers the buy-back.** The buy-back may pay up to `hedgeCapBps` (1%) over the oracle, and HyperCore fills an order at the price of whoever it meets. With a lower ask, a seller who holds the cheapest offer there could buy from the hook, sell to the buy-back, keep the difference, and do it again after every sync. So the ask is the spread or the buy-back's limit price, whichever is higher: about 1% at the default settings, also while the market is open. To sell closer to the oracle, lower `hedgeCapBps` (`RiskParams.setParams`); the short after a liquidation then fills only that close to it too. HyperCore's taker fee isn't in the ask: the vault pays it.
- **The buyer's price limit counts.** Uniswap compares a swap's `sqrtPriceLimitX96` with the curve's price only, and not at all when the hook fills the whole swap. So the hook compares it with its ask, and sells nothing to a buyer whose limit is lower. The swap then goes to the curve, which is at or above the ask whenever the hook sells, and reverts there.
- **No sale while the mark is over that limit.** HyperCore fills near its mark price, which a thin book can take far from the oracle. Over the buy-back's limit it would fill nothing, and the vault's short would stay bigger than its stock. The hook then sells only stock that has no short, and every other buyer gets the curve.
- **Only at a recent price.** The ask comes from the gateway's last snapshot, and HyperCore's price is public: whoever sees it rise past the ask first would buy under it, and the vault buys the short back at the new price. So the hook sells only while the snapshot is at most `maxFillAge` old (15 s, `setMaxFillAge`); after that buyers get the curve until the next one lands. The relayer posts every 10 s while the vault holds stock (`STOCK_HEARTBEAT_MS`), whatever its `HEARTBEAT_MS`, so the hook stays open; change the two together. Within those seconds a move is covered by what the ask is over the oracle, and one fill (`maxUnhedged`) is the most a buyer can take per snapshot.
- **Fails open.** If a gateway read fails (stale snapshot), swaps still go through the curve at the closed fee, and nothing is sold from the vault.
- **Market A's own pool.** Market A dumps into its own hookless pool (`thinPoolKey`), so the vault's pool stays near the oracle.

Deploying needs the CREATE2 deployer `0x4e59b44847b379578588920cA78FbF26c0B4956C`, which is on anvil and Base Sepolia. Uniswap's hackathon feedback is in [FEEDBACK.md](FEEDBACK.md).

## Chainlink CRE workflow

> **Not running on the live stack (since 2026-12-18).** CRE needs a paid plan to keep running, so RiskParams' CRE feed is off (`maxReportAge` 0) and the bots' `market` feed sets the same two facts as the owner: the market flag from the NYSE calendar, the liquidation cap from HyperCore's book ([`marketFeed.ts`](packages/bots/src/marketFeed.ts), rules in [`shared/src/market.ts`](packages/shared/src/market.ts)). Unlike a CRE report, the owner's values don't expire if the bot stops. The workflow below still simulates by hand (`scripts/base-stack.sh sepolia cre`), but its reports land only on a fork: the live RiskParams and gateway take no CRE reports (`cre-forwarder off`), because the simulation forwarder they would arrive through checks no signature (see [Contract notes](#contract-notes)). The bot stands by whenever the feed is on.

Three facts the contracts need but can't read on-chain come from a CRE workflow ([`packages/cre`](packages/cre), target `base-feed`):

1. **Is the US stock market open.** Chainlink Data Streams' `marketStatus` for NVDA (the regular-hours v11 stream on the testnet Data Engine; every node must agree). `marketStatus: "marketHours"` computes the exchange's regular session from the DON's clock instead, with session times and the holiday calendar in the config.
2. **How much NVDA HyperCore's xyz book can absorb:** bids within the vault's hedge band, from Hyperliquid's `l2Book`. Every node fetches the book; the DON takes the median.
3. **What the hedge account holds on HyperCore:** every node reads it from Hyperliquid's info API, and the DON signs one snapshot to the gateway. It keeps the vault's reads fresh if the relayer stops; only the relayer acknowledges orders.

The workflow also reads Chainlink's free **NVDA/USD Data Feed** on Ethereum and compares it with HyperCore's oracle: outside the vault's oracle band, the report carries zero capacity (`enforce`; off on testnet, where HyperCore's oracle isn't the real price).

| What | Where |
| --- | --- |
| The workflow: EVM read → book consensus → market status → Data Feed check → signed writes | [`workflow.ts` `onCronTrigger` 136–192](packages/cre/src/workflow.ts#L136-L192) |
| Market status source: Data Streams or market hours | [`workflow.ts` `readMarket` 100–130](packages/cre/src/workflow.ts#L100-L130), [`marketHours.ts`](packages/cre/src/marketHours.ts) |
| Data Streams: HMAC auth, v8/v11 `marketStatus` | [`datastreams.ts` 53–146](packages/cre/src/datastreams.ts#L53-L146) |
| Chainlink Data Feed price check | [`dataFeed.ts` 47–78](packages/cre/src/dataFeed.ts#L47-L78) |
| Hedge capacity from the book | [`hyperliquid.ts` `readHedgeCapacity` 54–69](packages/cre/src/hyperliquid.ts#L54-L69), [`book.ts` 37–45](packages/cre/src/book.ts#L37-L45) |
| The hedge account snapshot to the gateway | [`gateway.ts`](packages/cre/src/gateway.ts) |
| The receiver: report → state, ordering, future guard | [`RiskParams._processReport` 113–122](contracts/src/RiskParams.sol#L113-L122) |
| The vault's cap: `maxLiquidation` lowered to the capacity, 0 once stale | [`RiskParams.get` 68–75](contracts/src/RiskParams.sol#L68-L75), [`_report` 126–131](contracts/src/RiskParams.sol#L126-L131) |
| The hook's fee and the unwind cooldown | [`RiskParams.marketOpen` 83–86](contracts/src/RiskParams.sol#L83-L86) |
| Tests | [`workflow.test.ts`](packages/cre/test/workflow.test.ts), [`gateway.test.ts`](packages/cre/test/gateway.test.ts) (SDK test runtime), [`RiskParams.t.sol`](contracts/test/unit/RiskParams.t.sol), [`HyperCoreGateway.t.sol`](contracts/test/remote/HyperCoreGateway.t.sol) |

RiskParams is deployed with the feed off; `scripts/base-stack.sh <net> cre-on` turns it on (`maxReportAge` 300 s). From then on, a report older than that fails closed: no liquidations, and after-hours pricing. `setMaxReportAge(0)` hands control back to the owner's values. `scripts/base-stack.sh sepolia cre-loop` reports every minute, as a DON would; CRE reads RiskParams at the latest block, since Base Sepolia's finalized head trails by hours. How to run the CLI by hand is in [packages/cre/README.md](packages/cre/README.md).

**Simulated with the CRE CLI, not deployed to the DON.** Until 2026-12-18 the `cre` service ran `cre workflow simulate base-feed --target base-sepolia-settings --broadcast` every minute, and both reports landed on Base Sepolia through the simulation forwarder [`0x8230…f3e5`](https://sepolia.basescan.org/address/0x82300bd7c3958625581cc2F77bC6464dcEcDF3e5). That forwarder checks no signature, so anyone could post through it as well; the receivers no longer trust it. One run on 2026-11-07, as the CLI logs it:

```
Seiz3 market feed: market closed (status 5), hedge capacity $478.74 within 100 bps, observed 1794020128,
equity book $188.62 × 400 / $188.75 × 380, Chainlink gap 1331 bps, tx 0x7596afaf…c428;
hedge account szi 0 attested to the gateway (tx 0x6bd09bb4…c0b9)
```

| Report | Receiver | Transaction |
| --- | --- | --- |
| Market status + hedge capacity | RiskParams | [`0x7596afaf…c428`](https://sepolia.basescan.org/tx/0x7596afafe21017ae4fc49634f5628d036d440773a4394d0169ee9674a861c428) |
| Hedge account snapshot | HyperCoreGateway | [`0x6bd09bb4…c0b9`](https://sepolia.basescan.org/tx/0x6bd09bb4386dcf3fbbd87ad5850a25e91785789d47ba047dfd691e7a34fbc0b9) |
| Market open (status 2), on 2026-11-06 | RiskParams | [`0x69ae1b44…81ca`](https://sepolia.basescan.org/tx/0x69ae1b4405bba81d6e3cd019263712800edbe7d66e61be3a6b77049339eb81ca) |

## Setup

```bash
git submodule update --init --recursive   # Solidity libs
pnpm install
cp .env.example .env.local                # keys + RPC
pnpm codegen                              # forge build + wagmi ABIs → packages/shared/src/generated
```

## Common commands

| Command | What it does |
| --- | --- |
| `pnpm contracts:test` | Unit + remote tests, offline: real Morpho Blue and v4 PoolManager bytecode, MockHyperCore behind a test relayer |
| `pnpm contracts:test:fork` | The same round on Base Sepolia's own Morpho + PoolManager (`BASE_SEPOLIA_RPC_URL=https://sepolia.base.org`); skips without it |
| `pnpm codegen` | Rebuild contracts and regenerate TS ABIs |
| `pnpm typecheck` | Typecheck every package |
| `pnpm test` | Keeper unit tests (`pnpm --filter @seiz3/relayer test`, `pnpm --filter @seiz3/cre test` for the others) |
| `pnpm base:up` / `base:logs` / `base:ps` / `base:down` | The whole Base Sepolia stack in docker (below) |
| `pnpm vps:deploy` | Ship the working tree to the VPS behind seiz3.xyz |

## Running it

`scripts/base-stack.sh local|fork|sepolia <command>` deploys and runs everything (its header has the full list):

- **local**: plain anvil on :8546, Morpho/v4 bytecode set up like Base Sepolia's, MockHyperCore behind the relayer. `up`, `relayer`, `activate`, `keeper`, then `round`: weekend → borrow → crash → liquidate → relayed short → hook fill → relayed buy-back → Monday unwind → flat, each step checked.
- **fork**: anvil forking Base Sepolia on :8547 (`anvil --fork-url https://sepolia.base.org --port 8547`): the same, against Morpho's and Uniswap's real deployments and Chainlink's real CRE simulation forwarder, which the fork's deploy trusts (`CRE_SIMULATION`), so `cre --broadcast` lands both reports (RiskParams' counts once `cre-on` has turned its feed on).
- **sepolia**: `infra`, `deploy`, `markets`, `seed deep|thin`, `actors`, `extras`, fund the hedge account on HyperCore + `to-xyz`, `relayer`, `activate`, `keeper`, `bots`, `cre-loop`, then `crash` / `release` / `borrow` / `hook-fill` / `status`.

`pnpm base:up` runs every service in docker (`docker-compose.base.yml`: risk engine, relayer, keeper, bots (with the market feed), API on :8788, web on :3001; `pnpm base:down` also takes the market maker's quotes off HyperCore). Each container runs `scripts/base-stack.sh sepolia <service>` with keys from `.env.local`. Without docker, `scripts/base-stack.sh sepolia live` starts the same services in one terminal (logs in `deployments/base-logs/`). Run one or the other, never both: two relayers place every HyperCore order twice.

### Try it yourself

Open `http://localhost:3001/try` (or [seiz3.xyz/try](https://seiz3.xyz/try)) with a wallet on Base Sepolia:

1. **Get test tokens**: the faucet sends 1 NVDAx, 500 USDC and gas (the API pays the gas, so a new wallet works).
2. **Lend USDC** on Morpho market C.
3. **Deposit NVDAx** and **borrow Max**: right at the 77% LLTV. Market C runs on Morpho's AdaptiveCurveIrm at ~90% utilization (the bots' `util`), so interest tips it over ~15 s after the borrow lands. To keep a loan open, borrow less than Max.
4. **Get liquidated** live: the keeper liquidates you, the vault holds your NVDAx, and the relayer shorts it on HyperCore.
5. **Watch it unwind** on the dashboard: first to a buyer through the v4 hook at its ask, then into the pool, each sale bought back on HyperCore. The keeper waits up to 60 s for a buyer after each liquidation (`BUYER_WINDOW_SEC`), the bots' buyer takes the first fill, and the pool sits just over the hook's ask while the vault holds stock (`POOL_ABOVE_ASK_BPS`), so you can also buy from the vault on the Swap card yourself.

The hedge account's 115 USDC of HyperCore margin covers about 1.2 NVDA of short at the vault's 3× margin check: one faucet drip per liquidation fits, and the keeper takes a bigger position in parts, as the stock it already holds is sold. For more at a time, add margin on `0x6011…40cB`: run `scripts/base-stack.sh sepolia margin <usdc>`, send the USDC on HyperCore while it waits, then `to-xyz`.

### Live on Base Sepolia

`deployments/base-sepolia.json`: vault [`0x9557…6c20`](https://sepolia.basescan.org/address/0x9557cd78f2332fb661eBd0017eE057cD4A086c20), hook [`0x4fbe…2088`](https://sepolia.basescan.org/address/0x4fbe407b4320E7ADF1323e86509eaC7097052088), gateway [`0x6db0…d826`](https://sepolia.basescan.org/address/0x6db06845B210C69889022B1F83a2Ba17528Ed826), RiskParams [`0xce19…0990`](https://sepolia.basescan.org/address/0xce19e7C888D3b4c3a6E2e55e2C516b1A8e2d0990), on Morpho [`0xBBBB…FFCb`](https://sepolia.basescan.org/address/0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb) and PoolManager [`0x05E7…3408`](https://sepolia.basescan.org/address/0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408). Hedge account on HyperCore testnet `0x6011…40cB`. One full round on 2026-11-07:

| Step | Where | Transaction |
| --- | --- | --- |
| LP deposit 100 USDC | Base Sepolia | `0x066fab58…9882` |
| Borrow to 76.8% LTV, market C 1.4% under HyperCore | Base Sepolia | `scripts/base-stack.sh sepolia borrow` / `crash` |
| Keeper liquidates 1.054 NVDAx | Base Sepolia | `0xe14f8062…5bc9` |
| Relayer opens the short, 1.054 @ $212.23 (vault's cloid `0x6863…936f`) | HyperCore testnet | `0x64d435dd…e017` |
| `syncHedge` confirms −1054 through the gateway | Base Sepolia | `0x2a6bf640…5138` |
| 3 unwind chunks into Uniswap v4, each bought back on HyperCore (0.5 + 0.5 + 0.054 @ $213.51) | both | `0x624cf9fb…`, `0x32e4a03f…`, `0x526f57c6…` |
| Vault flat; CRE reports every minute (Data Streams status 2, equity book, HyperCore depth, hedge attestation) | Base Sepolia | via forwarder `0x8230…f3e5` |

What keeps a round clean (found by auditing the hedge account's HyperCore order history, `historicalOrders`):

- **Every buy-back clears HyperCore's $10 minimum.** An unwind chunk stops at `maxImpactBps` of pool price impact; on a thin pool that can be under $10, which HyperCore rejects (`minTradeNtlRejected`). Raise `maxImpactBps` / `maxSlippageBps` until a chunk clears it.
- **The market maker never leaves the vault without an ask.** While the vault holds stock it keeps an ask for min(stock, `maxUnhedged`) from the chain (a hook fill sends its buy-back with no warning), keeps any ask that still covers the next buy instead of churning it, and places a replacement before cancelling. Its bid (`MM_SIZE`) rests at full size: it is what a liquidation's hedge sells into, so it sets the CRE hedge capacity.
- **The keeper's breaker retries after a minute** (`BREAKER_COOLDOWN_MS`): RPC timeouts count as failed sends, and without it three in a row stopped the keeper until a restart.

## API (dashboard data)

`packages/api` reads everything the dashboard shows once a second and serves it as `GET /snapshot`, `GET /stream` (SSE) and `GET /history`:

- **Base Sepolia, in one Multicall3 `eth_call`:** the three Morpho markets and their borrowers, the vault, RiskParams' market-open flag, the v4 pool's `slot0`, and the gateway's HyperCore reads (position, xyz margin, mark and oracle price).
- **Hyperliquid's info API:** `clearinghouseState` (dex `xyz`) for the hedge account. On the local stack the panel comes from the gateway (MockHyperCore) instead.
- **Logs:** vault events and the hook's `InventoryFill` for the activity feed; Morpho's `Liquidate.badDebtAssets` and NaiveLiquidator's `Shortfall` for each market's bad debt. An unwind with an `InventoryFill` in the same transaction is `soldTo: "buyer"`, otherwise `"pool"`.
- **Hook:** `quote()` (ask, what one buy can take, the fee now) as the snapshot's `hook` block.

`scripts/check-api.sh deployments/local-base.json` checks every snapshot value against `cast call` at the same block. `/snapshot` answers 503 until the first poll lands. The hedge ratio is the confirmed short over the vault's own target (inventory in Core size units), so it reads exactly 100% when hedged and 0% while a hedge is in flight.

## Keeper notes

- **ABIs come from the contracts.** Every call goes through the wagmi-generated ABIs in `@seiz3/shared/abis`, so a renamed function or changed argument list is a type error. Run `pnpm codegen` after changing a contract.
- **It mirrors the vault's rules, the contract decides.** Pauses, cooldowns and Morpho's liquidation maths (seize no more than the debt and the idle USDC that isn't owed to queued LPs can repay) are checked before simulating; an `eth_call` that reverts anyway (pool or lending oracle out of band, mark under the short's limit, low HyperCore margin, stale gateway) is skipped and logged with its error name, not sent and not counted by the breaker.
- **Losing a race is not a failure.** Anyone may call `syncHedge`, `liquidate` and `unwindStep` or buy from the hook, so another transaction can land between the keeper's simulation and its own. When one of its transactions reverts, the keeper replays the call on the block that mined it: if the vault refuses it there, the result is logged as `overtaken` and the breaker doesn't count it. Otherwise a few dust purchases would be enough to stop the keeper.
- **A liquidation goes ahead of a buy-back or a smaller short.** With either in flight the keeper still liquidates, sized to what is left of `maxLiquidation`. Once the sync is due the two take turns, block by block: the sync may be held for an ask and the vault may refuse the liquidation, and neither may starve the other. A borrower with less than the vault's minimum to seize is passed over.
- **It seizes what the margin carries.** A borrower too big for the hedge account's margin is taken in part, at the vault's own rate (`marginTarget()`). With stock to sell as well, liquidations and unwinds take turns, block by block: the sale is what frees the margin, so a liquidation the vault refuses must not hold it up.
- **Block clock.** Order delays and cooldowns are compared against the latest block's timestamp, the clock the vault uses.
- **No margin moves.** The hedge account is funded on HyperCore; once its margin is back the keeper syncs to clear a margin pause. It also syncs, before anything else, when more stock than `maxUnhedged` has no short and nothing is in flight. HyperCore may have closed the short, which the vault itself only notices on its next sync or sale, so the keeper goes by the gateway's last snapshot and not by the vault's `confirmedShort`. Or `unpause` has cleared the flags after a top-up, and the short still has to be sent.

## Contract notes

What we know about and left as it is, with the reasons, is in [accepted risks](accepted-risks.md).

- **Two ids for one perp.** Orders take the asset id (`750002` for xyz:NVDA on HyperCore testnet); position / oracle reads take the perp index (`650002`). The vault derives the second from the first.
- **Pausing is three flags.** `PAUSE_HEDGE` (hedge unconfirmed after `maxTries`, or no margin to open it) and `PAUSE_MARGIN` clear themselves on a good `syncHedge`; `PAUSE_OWNER` only clears on `unpause`. (A fourth, `PAUSE_FUNDING`, marks an owner pause during which margin moves.) Paused stops liquidations and deposits. `unwindStep` still runs under `PAUSE_MARGIN`, which is how a margin-starved vault raises cash, but never under an owner pause or with a hedge in flight.
- **No short without the margin for it.** HyperCore can close the short, for lack of margin for example, and `syncHedge` then finds stock without one. It measures the margin against the short it is about to ask for, not against what HyperCore left: no short needs no margin, so any caller could have cleared the margin pause that way. Under the buffer (`marginBufferBps`) the vault pauses but still sends the short, since that beats bare stock. Under the short's notional over `leverage`, what HyperCore itself asks to open one, it sends nothing: that order would only be rejected, and every sale would wait for it. `syncHedge` sends the short once the margin is back, and `liquidate` reverts `HedgeDrift` until then, also after an `unpause`.
- **Stock without a short can be sold.** When HyperCore has closed the short and the account can't carry a new one, selling is the only way out, so `unwindStep` and the hook refuse only a short that is more than `maxUnhedged` over the stock, never one that is too small. Until the stock is down to what is left of the short, a sale needs no buy-back and works without HyperCore. Less stock also needs less margin: once the account has enough for the rest, a `syncHedge` sends that short and the vault opens again. The keeper does both, and doesn't wait for an offer on HyperCore when there is nothing to buy back.
- **A buy-back never holds up a liquidation.** Anyone can start one by buying a little stock through the hook, so `liquidate` doesn't wait for it; otherwise a buyer could keep the vault out and take the position on Morpho. The new short replaces the buy-back in `pendingHedge`, and one `syncHedge` settles both: it waits for every order to be acknowledged, then compares the whole position with the stock. Hook fills and `unwindStep` still wait for either.
- **A liquidation waits only for a bigger one.** Anyone may call `liquidate` and the vault pays for the stock, so a small liquidation costs its caller nothing. If its short held up every other liquidation, the caller could keep the vault out of a big position and take that on Morpho. So a liquidation may join the shorts in flight if it is at least as big as all of them together: keeping the vault out takes handing it a bigger position, or half the cap, first. A run shares one `maxLiquidation` and one margin check, `pendingHedge.delta` adds its shorts up, and one `syncHedge` settles it. Doubling each time, it reaches the default cap within 13 orders. A short that HyperCore didn't fill (`tries` > 1) holds up every liquidation until it is settled.
- **Every order has its own id.** An order's id (`cloid`) is made from the hedge cycle (`hedgeId`) and the attempt (`tries`), and the relayer never places an id twice. `tries` stops at 255, so every attempt after that takes its id from a new cycle; with the old id the relayer would skip it, and the hedge would never come back. The count itself stays at 255. Starting over at 1 would make an order that HyperCore keeps rejecting look like one just sent, and after an `unpause` the vault would buy more stock on top of it.
- **Smallest liquidation: 12 USDC** (`MIN_LIQUIDATION`, at the Core oracle price; `TooSmall` below it). HyperCore rejects orders under $10, so a smaller one couldn't be hedged. It would still hold up hook fills and `unwindStep`, which wait for any order in flight.
- **A liquidation needs more margin than the pause limit.** `syncHedge` sets `PAUSE_MARGIN` when the hedge account has less than the short's notional over `leverage`, plus `marginBufferBps`. A liquidation must find that and what its own order can cost on top: a fill `hedgeCapBps` under the oracle, HyperCore's highest taker fee on a builder-deployed perp (0.27%, counted as 0.3%), and a price up by `oracleBandBps`, since the lending oracle may be that far ahead already. With one limit for both, anyone could pause the vault with a liquidation of the right size. At the default settings it is 43.4% of the short against 40% for the pause. `marginTarget()` is the margin for one more liquidation at the cap; `marginShortfall()` is what is missing under the pause limit, for the short the next `syncHedge` will go by: the one on HyperCore, or all the stock needs if that sync would ask for more. So 0 means that a sync clears the margin pause, which is what the keeper takes it for. A price that keeps rising still pauses the vault.
- **Only allow-listed markets.** Anyone can create a Morpho market with any oracle, so `liquidate` only accepts markets the owner allow-listed (the deploy flow lists market C).
- **Gains vest.** Anyone may call `liquidate` or `unwindStep`, or buy through the hook, so what a liquidation or a sale earns over the Core oracle price doesn't enter the share price at once: it follows linearly over a day (`GAIN_VESTING`). Counted at once, it went to whoever held shares at that moment: a flash loan could deposit, liquidate or make the vault sell, and redeem in one transaction. A new gain merges with what is still locked, weighted by amount, so dust can't hold the rest back. A sale under the oracle price is paid for out of what is still locked, so an LP can't step out for it and back in; only a loss larger than that lowers the share price. `lockedGain()` is the part the share price doesn't show yet; an LP who exits early leaves its share of it to the LPs who stay. While more is locked than the share price counts (after a near-total loss), `maxDeposit` is 0, so nobody can buy the locked part for next to nothing.
- **The margin is the operator's, the hedge's result the LPs'.** Nothing can bring USDC back from HyperCore, so the share price must not promise it. `activateCore` books what the hedge account holds as `coreMargin`, and `totalAssets` leaves it out; until then the vault doesn't liquidate. The operator passes in what the account holds on HyperCore, and the call reverts (`LowMargin`) until the gateway shows just that. Margin missing from an older snapshot would come in with the next one as a gain, and whoever deposited in between would leave with a part of it; margin that has left since would be booked all the same, and the LPs would pay for it (`base-stack.sh activate` asks HyperCore and waits). Neither goes ahead while an earlier vault's short is still open on the hedge account (`HedgeDrift`), because the new LPs would carry it. Anyone can close it through the new vault with `syncHedge`. What the short earns or loses on top counts, since it offsets the stock. A gain (`hedgeGain()`) sits on HyperCore: the last LPs out wait for it until the owner pays it in with `payHedgeGain` (`base-stack.sh pay-gain`) and takes over as much on HyperCore. A loss is the other way round: the vault sold the stock for more, and that much of its idle USDC isn't in the share price. There is no function to pay it to the operator.
- **Moving margin.** Call `startMarginMove(amount, toCore)`, move the USDC on HyperCore, and `unpause` once the gateway shows it (`base-stack.sh margin <usdc>` does all but the transfer). In between, the vault is paused and the transfer is kept out of the share price. `unpause` reverts (`LowMargin`) until the gateway shows just that amount. On a snapshot from before the transfer, a top-up would come in with the next one as the hedge's gain, and whoever deposited in between would leave with a part of it; margin taken out would be charged to the LPs. The vault goes by the account's cash, without the open short's result (`usdcHeld` on the gateway), so it doesn't take a price move for a transfer. That result stays the LPs' all along, also for those who leave during the move. A fill, a fee or funding in between does change the cash. That part is the operator's: call `startMarginMove` again with what the gateway shows (or with 0 if nothing was sent after all). The contract can't see a transfer made without `startMarginMove`: that one does move the share price.
- **While the vault holds stock, an exit waits for the next snapshot.** The share price is as old as the gateway's last snapshot, and HyperCore is public. An LP could see a loss there, leave at the old price and have the others pay for it. So with stock in the vault or an order in flight, `maxRedeem` is 0 and every exit goes through the queue: `requestWithdraw`, then `claimQueued` once the gateway has a snapshot from after the request that also covers every order sent before it. That usually takes about 10 seconds, and orders sent later don't hold it up. The LP gets the share price at the request or at the claim, whichever is lower. At the claim's price alone, an LP could queue early, go on earning, and claim as soon as it sees a loss. What queued shares gain is left to the LPs who stay, and vests like any other gain. With no stock and no order in flight, exits are instant.
- **While an order is in flight, deposits are closed.** Until it fills, the stock and the short don't match, so a price move since the last snapshot can be a gain. Somebody who saw it on HyperCore could deposit at the old share price and take most of it without having risked anything. `maxDeposit` is 0 from the liquidation or sale until the sync that finds its order filled, a few seconds as a rule. Stock with its short in place takes deposits as usual.
- **The mark and the oracle can part.** HyperCore values the short and fills orders near its mark price, while the vault prices its stock at the oracle. On a thin book the two can be far apart: on 2027-01-02 testnet's xyz:NVDA had its mark 18% over its oracle. Three things follow:
  - *Share price.* The short counts at the oracle price too, or a gap that opens and closes would pay whoever came or left at the right moment. If the mark is more than `maxMarkGapBps` off (1%, `setMaxMarkGap` on the gateway; keep it at `hedgeCapBps`), the vault can't count on closing the short near the oracle. Then the lower of the two counts, and `maxDeposit` is 0 until the gap closes. LPs can still leave, but with the mark over the oracle they get less, and a request made then never pays more than its price at that moment, even if it is claimed after the gap has closed. Margin can be moved as always. With no short, or one under 12 USDC, a gap changes nothing.
  - *Liquidations.* `liquidate` reverts `MarkUnderLimit` while the mark is under the new short's limit price (`hedgeCapBps` under the oracle): the order wouldn't fill, and the vault would hold bare stock. A mark over the oracle is fine, since the short then sells high.
  - *Sales.* The hook stops (see [its rules](#uniswap-v4-hook-seiz3hookremote)). `unwindStep` doesn't look at the mark: during a gap it can sell at most one `maxUnhedged` that isn't bought back, and on the live stack the keeper waits for an offer within the limit before it calls it.
- **The hedge account has to stay in HyperCore's standard mode.** There each perp DEX and the spot balance hold their own USDC, and the vault adds the two up. In unified or portfolio-margin mode they share one balance, and the numbers the vault reads for a single DEX mean nothing. The account uses cross margin, so all its USDC on the xyz DEX backs the short.
- **Queued LPs are paid in order.** A withdrawal the vault can't pay at once joins a queue, and `claimQueued` pays an LP what the free USDC leaves after everyone who asked earlier. Paid in any order, an LP could join last, claim in the same transaction and take the USDC the others were waiting for. Each request keeps its own place ([`WithdrawQueueLib`](contracts/src/libs/WithdrawQueueLib.sol)): asking again adds one at the end and leaves the earlier ones where they are. LPs claim for themselves, so one who never does doesn't stop the line.
- **Queued LPs come before new stock.** A liquidation leaves the reserve and everything the queue is owed at the current share price; it reverts `ExceedsIdle` otherwise. Anyone may call `liquidate`, so without this a stranger could have the vault spend what queued LPs were waiting for. The other side of it: while the queue is owed more than the vault has, the vault buys nothing until it has sold stock or taken deposits, and the part of an LP who never claims stays set aside.
- **An unwind sells only what keeps the short within `maxUnhedged`.** Until its buy-back lands, a sale leaves the short bigger than the stock, on top of whatever HyperCore left unfilled of earlier buy-backs. So a step sells at most `maxUnhedged` less that leftover. With the leftover at the limit it sells nothing and buys the short back, whatever the pool's price: `syncHedge` calls a gap that size hedged and sends no order for it.
- **Unwind pricing.** Each chunk's swap stops at a `maxImpactBps` price limit, and `minOut` is checked against the Core oracle, the price the short is bought back at. The limit, `maxSlippageBps`, is 1.55%: the pool fee (0.30%), the average price impact (up to 0.25%) and 1% for a pool under the oracle. After the bell everyone else pays a 1% fee, so nobody earns anything by bringing the pool closer than that, and at the old limit of 1% the vault couldn't sell there. With the pool further off it waits. Change the limit together with the hook's fees and `maxImpactBps`, and no higher than they need: whoever controls the pool's liquidity can take up to that much per sale ([accepted risks](accepted-risks.md)). It is rounded down, as the pool's payout is: otherwise dust worth a few millionths of a USDC couldn't be sold at some prices.
- **Seeding a pool.** Moving an empty Uniswap pool to any price costs nothing, and anyone can create market A's pool first (only the hook's owner can create the vault's), so [`SeedPool.s.sol`](contracts/script/SeedPool.s.sol) goes by HyperCore's price (`PRICE_USD6`), never the pool's. It moves a pool that is more than 1.5% off back to the oracle, spending at most 1% of the seed, or stops. Its checks run before anything is sent; on chain, the exact token approvals stop the liquidity from going in if the price moved in between.
- **The gateway decides freshness.** Every HyperCore read the vault or hook makes goes through the gateway's last snapshot; one older than `maxStateAge` (60 s) reverts, so liquidations, sales and margin bookings fail closed, and deposits are shut. Only LPs who leave can do with an older one (next point). A liquidation pays by that price, so the limit is how long the stock can fall unseen: if it falls 10% in two minutes, 60 seconds cost 5%, less than the 6.9% that Morpho's bonus takes off. Keep the relayer's `HEARTBEAT_MS` at a third of it or less, so that one missed snapshot stops nothing.
- **LPs can leave while the relayer is down.** With no stock, no short and no order on its way, nothing the shares are made of moves with the market. The last snapshot still prices them, however old it is, and withdrawals go on as usual. With something open nobody can tell what the shares are worth, so `maxWithdraw` and `maxRedeem` are 0 until the relayer is back. If it stays away for a day (`GONE_AFTER`), LPs can leave through the queue, without waiting for a snapshot, at a floor price that counts the stock for nothing. The short gains what the stock loses and the other way round, so the floor is under the true price by about what the stock was worth, and the LPs who stay get that part. Two things can still cost them something: HyperCore closing the short after the price has more than doubled, with the price then falling by more than half; and a last buy-back that never filled, which leaves at most `maxUnhedged` of short without stock behind it. The rules are in [`HyperCoreGateway.valuation`](contracts/src/remote/HyperCoreGateway.sol).
- **CRE report.** `RiskParams` is the CRE receiver (`ReceiverTemplate`, forwarder pinned); with its feed off (`maxReportAge` 0, as deployed) the owner's values apply, which the `market` bot sets. A report counts only while the forwarder that delivered it is still trusted. Otherwise one that a stranger sent through the simulation forwarder would go on stopping every liquidation after the owner had taken that forwarder away. The vault reads its cap and market flag through `risk.get()` / `risk.marketOpen()`.
- **CRE forwarders.** RiskParams and the gateway take reports only from their forwarder, and a gateway report sets the vault's share price. Chainlink's simulation forwarder checks no signature, so a receiver that trusts it takes anyone's report, workflow pins or not: it passes on the metadata its caller wrote. `DeployRemote` trusts no forwarder unless asked (`DeployHelpers.CRE_OFF`, an address nobody sends from), and `scripts/base-stack.sh sepolia cre-forwarder off` moves a deployed stack there. Both receivers refuse every report while their forwarder is address(0), which `ReceiverTemplate` would read as anyone.
- **Code size.** `UnwindLib` and `WithdrawQueueLib` are linked libraries to keep the vault under 24 KB; forge links them in scripts and tests. `Seiz3VaultRemote` is 21,935 bytes, 2,641 under the limit.
- **Dust counts as flat.** Hook fills sell whole Core size units, and whoever calls `liquidate` picks the size, so less than one unit of stock can be left behind. `syncHedge` treats that dust as no stock and closes the short fully, as the keeper already assumes. It doesn't hold `withdrawReserve` back from the LPs either: no order can hedge it, and it can't be sold while the pool is out of band. The next `unwindStep` sells it.
- **A last short under 12 USDC counts as closed.** `unwindStep` sells whatever stock is left, so the last buy-back can be too small for HyperCore. The vault sends it once; if it isn't filled, `syncHedge` leaves the short open instead of retrying until the vault pauses. Otherwise anyone could pause it by picking the size of a liquidation. The next liquidation's buy-backs cover the rest too, so it never adds up, and it doesn't hold `withdrawReserve` back from the LPs.

## License

MIT, see [LICENSE](LICENSE). The libraries under `contracts/lib` (git submodules: Uniswap v4, Morpho Blue, OpenZeppelin, forge-std, hyper-evm-lib) keep their own licenses.
