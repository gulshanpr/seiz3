import { describe, expect, it } from "vitest";

import { verifyEffect } from "../../src/executor.js";
import { PAUSE_MARGIN } from "../../src/riskCalc.js";
import type { Action } from "../../src/types.js";
import {
  BORROWER_A,
  MARKET_ID,
  NOW,
  NVDAX,
  makeState,
  readyPending,
} from "./fixtures.js";

const liquidation: Action = {
  kind: "liquidate",
  marketId: MARKET_ID,
  borrower: BORROWER_A,
  seizedAssets: NVDAX(9),
};

describe("executor: verifyEffect", () => {
  it("accepts a cleared pending hedge", () => {
    const before = makeState({ pendingHedge: readyPending() });
    const after = makeState();

    expect(verifyEffect(before, after, { kind: "syncHedge" })).toEqual({
      ok: true,
      detail: "pending cleared",
    });
  });

  it("accepts a retried pending hedge", () => {
    const before = makeState({ pendingHedge: readyPending({ tries: 1n }) });
    const after = makeState({ pendingHedge: readyPending({ tries: 2n }) });

    const result = verifyEffect(before, after, { kind: "syncHedge" });
    expect(result.ok).toBe(true);
    expect(result.detail).toContain("1 -> 2");
  });

  it("accepts a sync when a buyer has already started the next buy-back", () => {
    const buyBack = readyPending({ delta: 1n, sentBlock: 999n });
    const before = makeState({ pendingHedge: buyBack });
    const after = makeState({ pendingHedge: { ...buyBack, sentBlock: 1001n, sentAt: NOW + 2n } });

    expect(verifyEffect(before, after, { kind: "syncHedge" })).toEqual({
      ok: true,
      detail: "pending cleared, then hedge 1 sent",
    });
  });

  it("rejects an unchanged pending hedge", () => {
    const state = makeState({ pendingHedge: readyPending() });

    expect(verifyEffect(state, state, { kind: "syncHedge" }).ok).toBe(false);
  });

  it("accepts a sync that clears a margin pause, and flags one that doesn't", () => {
    const before = makeState({ pauseFlags: PAUSE_MARGIN });

    expect(verifyEffect(before, makeState(), { kind: "syncHedge" })).toEqual({
      ok: true,
      detail: "pause cleared",
    });
    expect(verifyEffect(before, before, { kind: "syncHedge" }).ok).toBe(false);
  });

  it("accepts a liquidation that adds inventory and sends a hedge", () => {
    const before = makeState();
    const after = makeState({ inventory: NVDAX(9), pendingHedge: readyPending() });

    expect(verifyEffect(before, after, liquidation).ok).toBe(true);
  });

  it("rejects a liquidation with no inventory change", () => {
    const before = makeState();
    const after = makeState({ pendingHedge: readyPending() });

    expect(verifyEffect(before, after, liquidation).ok).toBe(false);
  });

  it("takes a liquidation next to a buy-back only with its own short in flight", () => {
    const pendingHedge = readyPending({ delta: 1n });
    const before = makeState({ inventory: NVDAX(1), pendingHedge });

    const hedged = makeState({ inventory: NVDAX(10), pendingHedge: readyPending() });
    expect(verifyEffect(before, hedged, liquidation).ok).toBe(true);
    const unhedged = makeState({ inventory: NVDAX(10), pendingHedge });
    expect(verifyEffect(before, unhedged, liquidation).ok).toBe(false);
  });

  it("accepts an unwind that reduces inventory", () => {
    const before = makeState({ inventory: NVDAX(10) });
    const after = makeState({ inventory: NVDAX(9) });

    expect(verifyEffect(before, after, { kind: "unwindStep" }).ok).toBe(true);
    expect(verifyEffect(after, before, { kind: "unwindStep" }).ok).toBe(false);
  });
});
