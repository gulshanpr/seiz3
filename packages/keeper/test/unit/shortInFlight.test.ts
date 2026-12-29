import { describe, expect, it } from "vitest";

import {
  MIN_LIQUIDATION,
  PAUSE_HEDGE,
  PAUSE_MARGIN,
  PAUSE_OWNER,
  evaluate,
  guards,
  maxSeized,
} from "../../src/riskCalc.js";
import type { Action, PendingHedge, VaultState } from "../../src/types.js";
import {
  BORROWER_A,
  BORROWER_A_MAX_SEIZE,
  BORROWER_B,
  MARKET_ID,
  NOW,
  NVDAX,
  USDC,
  baseRisk,
  liquidatableBorrower,
  makeState,
  readyPending,
} from "./fixtures.js";

/** 0.13 NVDA at $100: the smallest short a rival can put in flight, about $13. */
const SMALL = -130n;
const borrowers = [liquidatableBorrower()]; // up to 9.57 NVDA, $957 of the $1000 cap
const short = (overrides: Partial<PendingHedge> = {}) =>
  readyPending({ delta: SMALL, ...overrides });
const liquidation = (seizedAssets: bigint): Action => ({
  kind: "liquidate",
  marketId: MARKET_ID,
  borrower: BORROWER_A,
  seizedAssets,
});

// Audit finding 05: anyone can have the vault take a small liquidation, and its short must not keep the keeper out.
describe("a smaller short in flight", () => {
  it("doesn't hold back a liquidation while it can't be synced yet", () => {
    for (const pendingHedge of [short({ sentBlock: 1000n }), short({ sentAt: NOW - 4n })]) {
      const state = makeState({ blockNumber: 1000n, borrowers, pendingHedge });

      expect(evaluate(state, NOW)).toEqual({
        action: liquidation(BORROWER_A_MAX_SEIZE),
        reason: "liquidate-ready",
      });
      expect(guards(liquidation(BORROWER_A_MAX_SEIZE), state, NOW).ok).toBe(true);
    }
  });

  it("takes turns with a sync that is due, so neither can hold up the other", () => {
    const reasonAt = (blockNumber: bigint) =>
      evaluate(makeState({ blockNumber, borrowers, pendingHedge: short() }), NOW).reason;

    expect(reasonAt(1000n)).toBe("liquidate-ready");
    expect(reasonAt(1001n)).toBe("sync-ready");
    expect(reasonAt(1002n)).toBe("liquidate-ready");
  });

  it("counts toward maxLiquidation, as the vault counts it", () => {
    const whale = { address: BORROWER_A, collateral: NVDAX(100), borrowAssets: USDC(90_000) };
    const state = makeState({ borrowers: [whale], pendingHedge: short({ delta: -1000n }) });

    // 1000 USDC × (1 − 1.51%) at $100, less the 1 NVDA in flight
    const room = 8_849_000_000_000_000_000n;
    expect(maxSeized(whale, state)).toBe(room);
    expect(guards(liquidation(room), state, NOW).ok).toBe(true);
    expect(guards(liquidation(room + 1n), state, NOW).reason).toBe("size-exceeds-max-liquidation");
  });

  it("leaves nothing to size once it has used up the cap", () => {
    const state = makeState({ borrowers, pendingHedge: short({ delta: -20_000n }) });

    expect(maxSeized(liquidatableBorrower(), state)).toBe(0n);
    expect(evaluate({ ...state, blockNumber: 1000n }, NOW).reason).toBe("sync-ready");
  });
});

describe("a short in flight that the vault waits for", () => {
  const waits = (state: VaultState) => {
    expect(evaluate(state, NOW).reason).toBe("sync-ready"); // on the liquidation's turn
    expect(guards(liquidation(NVDAX(1)), state, NOW)).toEqual({
      ok: false,
      reason: "hedge-pending",
    });
  };

  it("is a bigger one", () => {
    const small = { address: BORROWER_A, collateral: NVDAX(1), borrowAssets: USDC(95) };
    waits(makeState({ borrowers: [small], pendingHedge: short({ delta: -1001n }) }));

    // the same size may join
    const state = makeState({ borrowers: [small], pendingHedge: short({ delta: -1000n }) });
    expect(evaluate(state, NOW).action).toEqual(liquidation(NVDAX(1)));
  });

  it("is one being retried, whatever its size", () => {
    waits(makeState({ borrowers, pendingHedge: short({ tries: 2n }) }));
  });

  it("is any while the vault is paused", () => {
    for (const pauseFlags of [PAUSE_HEDGE, PAUSE_MARGIN, PAUSE_OWNER]) {
      const state = makeState({ borrowers, pauseFlags, pendingHedge: short() });
      expect(evaluate(state, NOW).reason).toBe("sync-ready");
    }
  });
});

describe("the vault's minimum", () => {
  // the vault values the stock at the Core oracle, which may sit up to oracleBandBps (and a rounded-off bp) under
  // Morpho's $100: the fewest cents' worth that still make the minimum there
  const shave = 10_000n - baseRisk.oracleBandBps - 1n;
  const least = (MIN_LIQUIDATION + shave - 1n) / shave;
  const worth = (cents: bigint) => ({
    address: BORROWER_B,
    collateral: cents * 10n ** 14n,
    borrowAssets: USDC(1000),
  });

  it("sends nothing the vault would refuse as too small, and moves on to the next borrower", () => {
    const state = makeState({ borrowers: [worth(least - 1n), liquidatableBorrower(BORROWER_A)] });

    expect(evaluate(state, NOW).action).toMatchObject({ kind: "liquidate", borrower: BORROWER_A });
    expect(evaluate(makeState({ borrowers: [worth(least - 1n)] }), NOW).action).toBeNull();
    expect(
      guards(
        { ...liquidation(worth(least - 1n).collateral), borrower: BORROWER_B } as Action,
        state,
        NOW,
      ),
    ).toEqual({
      ok: false,
      reason: "size-below-minimum",
    });
  });

  it("still liquidates just over it", () => {
    const state = makeState({ borrowers: [worth(least)] });

    expect(evaluate(state, NOW).action).toMatchObject({ kind: "liquidate", borrower: BORROWER_B });
  });
});
