import { describe, expect, it } from "vitest";

import { buyNeeded } from "../../src/liquidityGate.js";
import { makeState } from "./fixtures.js";

const SZ_DECIMALS = 3;
const UNIT = 10n ** BigInt(18 - SZ_DECIMALS); // one Core size unit in NVDAx

// The vault sells only what keeps the short within maxUnhedged of the stock, so it never buys back more than that.
describe.each([4n, 500n, 2000n, 7777n])("buy-back of an unwind with maxUnhedged %s", (limit) => {
  const plenty = 20n * limit; // stock for many chunks
  const part = limit / 4n;

  /** What the keeper wants to see on the book before an unwind, with the short `overShort` units over the stock. */
  function needed(overShort: bigint, { estimate = limit, held = plenty } = {}): bigint {
    const state = makeState({
      inventory: held * UNIT,
      confirmedShort: -held - overShort,
      risk: { maxUnhedged: limit },
    });
    return buyNeeded({ kind: "unwindStep" }, state, SZ_DECIMALS, estimate);
  }

  it("is never larger than maxUnhedged", () => {
    for (const overShort of [0n, 1n, limit / 2n, limit - 1n]) expect(needed(overShort)).toBe(limit);
  });

  it("is just the over-short at the limit, where the vault sells nothing", () => {
    expect(needed(limit)).toBe(limit);
    expect(needed(limit, { estimate: part })).toBe(limit);
  });

  it("counts the chunk at most at the keeper's estimate", () => {
    expect(needed(0n, { estimate: part })).toBe(part);
    expect(needed(limit / 2n, { estimate: part })).toBe(limit / 2n + part);
    expect(needed(limit - 1n, { estimate: part })).toBe(limit); // one unit of room, whatever the estimate
  });

  it("counts the chunk at most at the stock that is left", () => {
    expect(needed(limit / 2n, { held: part })).toBe(limit / 2n + part);
  });

  it("is just the chunk while the short is too small", () => {
    expect(needed(-part)).toBe(limit);
  });
});
