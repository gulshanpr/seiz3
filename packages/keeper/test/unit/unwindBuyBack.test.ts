import { describe, expect, it } from "vitest";

import { buyNeeded } from "../../src/liquidityGate.js";
import { makeState } from "./fixtures.js";

const unwind = { kind: "unwindStep" } as const;

/** What the keeper wants to see on the book before an unwind: 40 NVDA held, the short `overShort` units bigger. */
function needed(overShort: bigint, chunkUnits = 5000n): bigint {
  const state = makeState({
    inventory: 40n * 10n ** 18n,
    confirmedShort: -40_000n - overShort,
    risk: { maxUnhedged: 2000n },
  });
  return buyNeeded(unwind, state, 3, chunkUnits);
}

// The vault sells only what keeps the short within maxUnhedged of the stock, so it never buys back more than that.
describe("buy-back of an unwind while the short is already over the stock", () => {
  it("is never larger than maxUnhedged", () => {
    expect(needed(0n)).toBe(2000n);
    expect(needed(500n)).toBe(2000n);
    expect(needed(1999n)).toBe(2000n);
  });

  it("is just the over-short at the limit, where the vault sells nothing", () => {
    expect(needed(2000n)).toBe(2000n);
    expect(needed(2000n, 100n)).toBe(2000n);
  });

  it("still counts the chunk at most at the keeper's estimate", () => {
    expect(needed(500n, 100n)).toBe(600n);
    expect(needed(1950n, 100n)).toBe(2000n);
  });
});
