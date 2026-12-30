import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { HyperliquidBackend } from "../src/hyperliquid.js";

const ACCOUNT = "0x00000000000000000000000000000000000000aa";
const KEY = `0x${"11".repeat(32)}` as const;
const PERP = 120;
const SPOT = 50;
/** How long a request is on its way to HyperCore, and its answer back. */
const LATENCY: Record<string, number> = { clearinghouseState: 20, spotClearinghouseState: 30, metaAndAssetCtxs: 25, userRole: 10 };

/** HyperCore's info API: every answer is the account as it is when the request gets there. */
class FakeHyperCore {
  perp = PERP;
  spot = SPOT;
  requests = 0;

  /** spot → xyz, or back with a negative amount: one step on HyperCore, whatever is being read meanwhile. */
  move(usdc: number): void {
    this.spot -= usdc;
    this.perp += usdc;
  }

  readonly fetch = async (_url: unknown, init: { body: string }): Promise<Response> => {
    const { type } = JSON.parse(init.body) as { type: string };
    this.requests++;
    await sleep(LATENCY[type]!);
    const answer = this.answer(type);
    await sleep(LATENCY[type]!);
    return new Response(JSON.stringify(answer), { headers: { "content-type": "application/json" } });
  };

  private answer(type: string): unknown {
    switch (type) {
      case "clearinghouseState":
        return {
          time: Date.now(),
          marginSummary: { accountValue: String(this.perp), totalNtlPos: "0", totalMarginUsed: "0" },
          assetPositions: [],
        };
      case "spotClearinghouseState":
        return { balances: [{ coin: "USDC", total: String(this.spot) }] };
      case "metaAndAssetCtxs":
        return [{ universe: [{ name: "xyz:NVDA" }] }, [{ oraclePx: "210", markPx: "210" }]];
      case "userRole":
        return { role: "user" };
      default:
        throw new Error(`unexpected request ${type}`);
    }
  }
}

const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

/** The next snapshot, with `during` happening `at` ms after the relayer starts reading. USDC in all, on both sides. */
async function read(backend: HyperliquidBackend, at?: number, during?: () => void): Promise<number> {
  if (at !== undefined && during) setTimeout(during, at);
  const snapshot = backend.snapshot();
  await vi.runAllTimersAsync();
  const { accountValue, spotUsdcWei } = await snapshot;
  return Number(accountValue) / 1e6 + Number(spotUsdcWei) / 1e8;
}

describe("HyperliquidBackend.snapshot", () => {
  let core: FakeHyperCore;
  let backend: HyperliquidBackend;

  beforeEach(() => {
    vi.useFakeTimers();
    core = new FakeHyperCore();
    vi.stubGlobal("fetch", core.fetch);
    backend = new HyperliquidBackend(KEY, ACCOUNT, { testnet: true, dex: "xyz", coin: "xyz:NVDA", szDecimals: 3 });
  });
  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  it("misses USDC that moves to xyz between its two requests, and counts it twice on the way back", async () => {
    const between = (LATENCY.clearinghouseState! + LATENCY.spotClearinghouseState!) / 2;
    expect(await read(backend, between, () => core.move(SPOT))).toBe(PERP); // the vault's share price drops by SPOT
    expect(await read(backend)).toBe(PERP + SPOT);
    expect(await read(backend, between, () => core.move(-SPOT))).toBe(PERP + 2 * SPOT);
  });
});
