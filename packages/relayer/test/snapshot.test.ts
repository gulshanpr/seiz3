import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { HyperliquidBackend } from "../src/hyperliquid.js";

const ACCOUNT = "0x00000000000000000000000000000000000000aa";
const KEY = `0x${"11".repeat(32)}` as const;
const PERP = 120;
const SPOT = 50;
/** How long a request is on its way to HyperCore, and its answer back. */
const LATENCY: Record<string, number> = {
  clearinghouseState: 20,
  spotClearinghouseState: 30,
  metaAndAssetCtxs: 25,
  userRole: 10,
};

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
    return new Response(JSON.stringify(answer), {
      headers: { "content-type": "application/json" },
    });
  };

  private answer(type: string): unknown {
    switch (type) {
      case "clearinghouseState":
        return {
          time: Date.now(),
          marginSummary: {
            accountValue: String(this.perp),
            totalNtlPos: "0",
            totalMarginUsed: "0",
          },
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
async function read(
  backend: HyperliquidBackend,
  at?: number,
  during?: () => void,
): Promise<number> {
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
    backend = new HyperliquidBackend(KEY, ACCOUNT, {
      testnet: true,
      dex: "xyz",
      coin: "xyz:NVDA",
      szDecimals: 3,
    });
  });
  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  // audit finding 21's follow-up: read at once, the two answers used to be up to a transfer apart
  it("shows all of the USDC, whenever it moves between spot and xyz, and either way", async () => {
    for (const usdc of [SPOT, -SPOT]) {
      for (let at = 0; at <= 300; at++) {
        core.perp = PERP;
        core.spot = SPOT;
        await read(backend);
        expect(await read(backend, at, () => core.move(usdc)), `${usdc} USDC at ${at} ms`).toBe(
          PERP + SPOT,
        );
      }
    }
  });

  it("does so from the first snapshot after a start", async () => {
    for (let at = 0; at <= 300; at++) {
      core.perp = PERP;
      core.spot = SPOT;
      const started = new HyperliquidBackend(KEY, ACCOUNT, {
        testnet: true,
        dex: "xyz",
        coin: "xyz:NVDA",
        szDecimals: 3,
      });
      expect(await read(started, at, () => core.move(SPOT)), `at ${at} ms`).toBe(PERP + SPOT);
    }
  });

  it("asks HyperCore for each answer only once while the spot balance stays the same", async () => {
    await read(backend);
    core.requests = 0;
    await read(backend);
    expect(core.requests).toBe(3); // the perp DEX, the prices, the spot balance
  });

  it("isn't held up by somebody who keeps sending the account dust", async () => {
    await read(backend);
    core.requests = 0;
    const dust = setInterval(() => (core.spot += 0.000001), 5);
    const snapshot = backend.snapshot();
    await vi.advanceTimersByTimeAsync(2_000);
    clearInterval(dust);
    expect((await snapshot).accountValue).toBe(BigInt(PERP) * 1_000_000n);
    expect(core.requests).toBe(3 * 5);
  });
});
