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

  it("takes a liquidation next to a buy-back only with its own short sent", () => {
    const pendingHedge = readyPending({ delta: 1n, sentBlock: 999n });
    const before = makeState({ inventory: NVDAX(1), pendingHedge });
    const { confirmedShort } = before; // the new short isn't confirmed yet, or was never sent
    const short = readyPending({ sentBlock: 1001n });

    const hedged = makeState({ inventory: NVDAX(10), confirmedShort, pendingHedge: short });
    expect(verifyEffect(before, hedged, liquidation).ok).toBe(true);
    const unhedged = makeState({ inventory: NVDAX(10), confirmedShort, pendingHedge });
    expect(verifyEffect(before, unhedged, liquidation).ok).toBe(false);
  });

  it("accepts a liquidation whose short was confirmed, and followed by a buy-back, before the check", () => {
    const before = makeState({ inventory: NVDAX(1), confirmedShort: -1_000n });
    const confirmed = makeState({ inventory: NVDAX(10), confirmedShort: -10_000n });
    const pendingHedge = readyPending({ delta: 1n, sentBlock: 1003n });

    expect(verifyEffect(before, confirmed, liquidation).ok).toBe(true);
    expect(verifyEffect(before, { ...confirmed, pendingHedge }, liquidation).ok).toBe(true);
  });

  it("accepts an unwind that sold stock, also with a liquidation right behind it", () => {
    const before = makeState({ inventory: NVDAX(10), lastUnwindAt: NOW - 60n });
    const sold = makeState({ inventory: NVDAX(9), lastUnwindAt: NOW });
    const restocked = makeState({ inventory: NVDAX(18), lastUnwindAt: NOW });

    expect(verifyEffect(before, sold, { kind: "unwindStep" }).ok).toBe(true);
    expect(verifyEffect(before, restocked, { kind: "unwindStep" }).ok).toBe(true);
    expect(verifyEffect(before, before, { kind: "unwindStep" }).ok).toBe(false);
  });
});
