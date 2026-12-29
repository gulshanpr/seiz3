import { describe, expect, it } from "vitest";

import { MIN_LIQUIDATION, evaluate, guards, maxSeized } from "../../src/riskCalc.js";
import type { Action, VaultState } from "../../src/types.js";
import {
  BORROWER_A,
  MARKET_ID,
  NOW,
  NVDAX,
  baseRisk,
  liquidatableBorrower,
  makeState,
} from "./fixtures.js";

const borrower = liquidatableBorrower();
const PLENTY = 100n * baseRisk.maxLiquidation;
const DAY = 86_400n;

/** The vault with `spare` USDC on top of its reserve and what the queue is owed. */
const vaultWith = (
  queueOwed: bigint,
  spare: bigint,
  overrides: Parameters<typeof makeState>[0] = {},
): VaultState =>
  makeState({
    borrowers: [borrower],
    idleUsdc: baseRisk.withdrawReserve + queueOwed + spare,
    queueOwed,
    ...overrides,
  });

/** What Morpho asks for `seized` at most: its value, before the bonus. */
const mostItCosts = (seized: bigint, { market }: VaultState): bigint =>
  (seized * market.price) / 10n ** 36n + 1n;

const liquidation = (seizedAssets: bigint): Action => ({
  kind: "liquidate",
  marketId: MARKET_ID,
  borrower: BORROWER_A,
  seizedAssets,
});

// Audit finding 16: the vault keeps what queued LPs are owed out of liquidations, and reverts one that would spend it.
describe.each([MIN_LIQUIDATION, PLENTY / 10n, PLENTY])("LPs in the queue, owed %s", (queueOwed) => {
  it("sells stock instead of trying a liquidation the vault would refuse", () => {
    for (const spare of [-queueOwed, -1n, 0n]) {
      const state = vaultWith(queueOwed, spare, { inventory: NVDAX(10) });

      // the sale is what pays the queue: a liquidation tried every tick would hold it up for good
      expect(evaluate(state, NOW)).toEqual({
        action: { kind: "unwindStep" },
        reason: "unwind-ready",
      });
      expect(guards(liquidation(NVDAX(1)), state, NOW)).toEqual({
        ok: false,
        reason: "size-exceeds-cash",
      });
    }
  });

  it("liquidates as before with enough for both", () => {
    const state = vaultWith(queueOwed, PLENTY);
    const seized = maxSeized(borrower, makeState({ idleUsdc: PLENTY }));

    expect(evaluate(state, NOW).action).toEqual(liquidation(seized));
    expect(guards(liquidation(seized), state, NOW).ok).toBe(true);
  });

  it("sizes by what the queue leaves", () => {
    const headroom = queueOwed / 1000n + 3n; // 0.1%, and the rounding of the vault and Morpho
    const spare = baseRisk.maxLiquidation / 4n;
    const withQueue = maxSeized(borrower, vaultWith(queueOwed, spare + headroom));

    expect(withQueue).toBeLessThanOrEqual(maxSeized(borrower, vaultWith(0n, spare + 2n)));
    expect(withQueue).toBeGreaterThanOrEqual(maxSeized(borrower, vaultWith(0n, spare - 2n)));
  });

  // The vault prices the queue when the liquidation is mined. Every second a part of the locked gain joins the price.
  it("still leaves the queue its part after a minute of vesting", () => {
    const state = vaultWith(queueOwed, baseRisk.maxLiquidation / 4n + queueOwed / 1000n);
    const seized = maxSeized(borrower, state);
    const vested = (queueOwed * 60n) / DAY; // with a locked gain as large as all the LPs own, far more than there is

    expect(seized).toBeGreaterThan(0n);
    // Morpho asks for the value less its bonus: at 80% LLTV, 6%
    const cost = (mostItCosts(seized, state) * 94n) / 100n + 2n;
    expect(state.idleUsdc - cost).toBeGreaterThanOrEqual(
      baseRisk.withdrawReserve + queueOwed + vested,
    );
  });
});

describe("nobody in the queue", () => {
  it("leaves the sizes as they were", () => {
    const spare = baseRisk.maxLiquidation / 4n;
    const state = vaultWith(0n, spare);

    expect(maxSeized(borrower, state)).toBe(
      maxSeized(borrower, makeState({ idleUsdc: spare, risk: { withdrawReserve: 0n } })),
    );
  });
});
