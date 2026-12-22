import {
  HL_INFO_API,
  PERP_COIN,
  PERP_DEX,
  hedgeCapacityUsd6,
  isMarketOpen,
  parseDecimal,
  type BookLevel,
} from "@seiz3/shared";
import { riskParamsAbi } from "@seiz3/shared/abis";
import { dep, log, read, send, usd } from "./chain.js";
import { env } from "./env.js";

/**
 * The market feed without Chainlink CRE: the owner (deployer) sets RiskParams' two off-chain facts itself.
 *
 *   market open   the NYSE calendar (shared/market.ts) → setMarketOpen, when it flips (twice a trading day)
 *   hedge cap     bids on HyperCore's xyz:NVDA book within hedgeCapBps of the oracle → setParams(maxLiquidation),
 *                 never above MARKET_MAX_LIQUIDATION_USD, when it moves past a threshold
 *
 * It only acts while RiskParams' CRE feed is off (maxReportAge 0, `scripts/base-stack.sh sepolia cre-off`): with the
 * feed on, the contract ignores the owner's values, so the bot stands by. Unlike a CRE report, the owner's values
 * don't expire: if this bot stops, the last flag and cap stay in force.
 */

/** RiskParams.Params as viem decodes `params()`: uint8–uint32 as number, wider as bigint. */
interface Params {
  maxLiquidation: bigint;
  maxUnhedged: bigint;
  leverage: number;
  marginBufferBps: number;
  minDiscountBps: number;
  oracleBandBps: number;
  hedgeCapBps: number;
  maxSlippageBps: number;
  maxTries: number;
  orderDelaySec: number;
  cooldownOpenSec: number;
  cooldownClosedSec: number;
  withdrawReserve: bigint;
  maxImpactBps: number;
  transitBlocks: number;
}

let lastRunMs = 0;
let standingBy = false;

async function info<T>(body: Record<string, unknown>): Promise<T> {
  const res = await fetch(HL_INFO_API[env.NETWORK], {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(10_000),
  });
  if (!res.ok) throw new Error(`HL info ${String(body.type)} → ${res.status}`);
  return (await res.json()) as T;
}

/** USDC (6 dec) one hedge can sell into now, and the oracle it's valued at. */
async function hedgeCapacity(hedgeCapBps: number): Promise<{ capacity: bigint; oracle: bigint }> {
  const [book, [meta, ctxs]] = await Promise.all([
    info<{ coin: string; levels: [BookLevel[], BookLevel[]] }>({ type: "l2Book", coin: PERP_COIN }),
    info<[{ universe: { name: string }[] }, { oraclePx: string }[]]>({ type: "metaAndAssetCtxs", dex: PERP_DEX }),
  ]);
  if (book.coin !== PERP_COIN) throw new Error(`l2Book: asked for ${PERP_COIN}, got ${book.coin}`);
  const px = ctxs[meta.universe.findIndex((u) => u.name === PERP_COIN)]?.oraclePx;
  if (px === undefined) throw new Error(`no oracle price for ${PERP_COIN}`);
  const oracle = parseDecimal(px, 6);
  if (oracle === 0n) throw new Error(`zero oracle price for ${PERP_COIN}`);
  return {
    capacity: hedgeCapacityUsd6(book.levels[0], oracle, BigInt(hedgeCapBps), BigInt(env.MARKET_BOOK_SHARE_BPS)),
    oracle,
  };
}

/** A cut goes out at once (a cap over the book risks a partial hedge); a raise waits until it's worth a transaction. */
function capChanged(current: bigint, target: bigint): boolean {
  if (target < current) return current - target > current / 100n; // > 1% lower
  return target - current > (current * BigInt(env.MARKET_CAP_RAISE_BPS)) / 10_000n || (current === 0n && target > 0n);
}

/** Runs from the EVM loop (it sends from the deployer, like the other EVM bots); acts every MARKET_FEED_INTERVAL_MS. */
export async function feedMarket(): Promise<void> {
  const now = Date.now();
  if (now - lastRunMs < env.MARKET_FEED_INTERVAL_MS) return;
  lastRunMs = now;

  const [maxReportAge, flag, params] = await Promise.all([
    read<number>(dep.riskParams, riskParamsAbi, "maxReportAge"),
    read<boolean>(dep.riskParams, riskParamsAbi, "marketOpen"),
    read<Params>(dep.riskParams, riskParamsAbi, "params"),
  ]);
  if (maxReportAge !== 0) {
    if (!standingBy) {
      log("market", `CRE feed is on (maxReportAge ${maxReportAge}s): standing by; cre-off hands RiskParams to this bot`);
    }
    standingBy = true;
    return;
  }
  standingBy = false;

  const open = isMarketOpen(now);
  if (open !== flag) {
    const tx = await send(dep.riskParams, riskParamsAbi, "setMarketOpen", [open]);
    log("market", `market ${open ? "open" : "closed"} (NYSE calendar)`, { tx });
  }

  const { capacity, oracle } = await hedgeCapacity(params.hedgeCapBps);
  const ceiling = BigInt(Math.round(env.MARKET_MAX_LIQUIDATION_USD * 1e6));
  const target = capacity < ceiling ? capacity : ceiling;
  if (capChanged(params.maxLiquidation, target)) {
    const tx = await send(dep.riskParams, riskParamsAbi, "setParams", [{ ...params, maxLiquidation: target }]);
    log("market", `max liquidation ${usd(params.maxLiquidation)} → ${usd(target)}`, {
      capacity: usd(capacity),
      oracle: usd(oracle),
      hedgeCapBps: params.hedgeCapBps,
      tx,
    });
  }
}
