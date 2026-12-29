import { describe, expect, it } from "vitest";

import { MIN_LIQUIDATION, evaluate, guards, maxSeized } from "../../src/riskCalc.js";
import type { Action, Risk, VaultState } from "../../src/types.js";
import {
  BORROWER_A,
  MARKET_ID,
  NOW,
  NVDAX,
  PRICE_100,
  USDC,
  baseRisk,
  makeState,
  readyPending,
} from "./fixtures.js";

const BPS = 10_000n;
const UNIT = 10n ** 15n; // one Core size unit of NVDAx
const PX = PRICE_100 / 10n ** 18n; // USDC per NVDAx

/** `_requiredMargin` in Seiz3VaultRemote.sol: the pause limit, and all a liquidation needed before audit finding 14. */
const pauseLimit = (notional: bigint, risk: Risk): bigint =>
  (notional * (BPS + risk.marginBufferBps)) / (risk.leverage * BPS);

/** `_entryMargin`: that limit with the price up by the whole band, plus what the order can cost (fees: 30 bps). */
const entryMargin = (notional: bigint, risk: Risk): bigint => {
  const raised = (notional * (BPS + risk.oracleBandBps)) / BPS;
  const cost = raised - notional + (notional * (risk.hedgeCapBps + 30n)) / BPS;
  return pauseLimit(raised, risk) + cost;
};

const valueOf = (stock: bigint, corePx: bigint): bigint => (stock * corePx) / 10n ** 18n;

/** Under water, and more than one `maxLiquidation`: only the vault limits what can be seized. */
const whale = { address: BORROWER_A, collateral: NVDAX(1000), borrowAssets: USDC(90_000) };

const liquidation = (seizedAssets: bigint): Action => ({
  kind: "liquidate",
  marketId: MARKET_ID,
  borrower: BORROWER_A,
  seizedAssets,
});

/** A hedged vault holding `units` of stock, with `margin` on HyperCore, whose rule for a liquidation is `rule`. */
const vaultWith = (units: bigint, margin: bigint, rule = entryMargin, corePx = PX): VaultState =>
  makeState({
    borrowers: [whale],
    inventory: units * UNIT,
    confirmedShort: -units,
    coreUsdc: margin,
    marginTarget: rule(valueOf(units * UNIT, corePx) + baseRisk.maxLiquidation, baseRisk),
  });

/** The vault's LowMargin check. */
const vaultTakes = (seized: bigint, state: VaultState, rule = entryMargin, corePx = PX): boolean =>
  state.coreUsdc >= rule(valueOf(-state.confirmedShort * UNIT + seized, corePx), state.risk);

// Audit finding 14: the vault refuses a liquidation its margin can't carry. Both rules are here because the keeper has to
// work with vaults deployed before that fix too.
describe.each([
  ["entry margin", entryMargin],
  ["pause limit", pauseLimit],
])("a borrower too big for the margin, on a vault that asks for the %s", (_, rule) => {
  /** Margin for the stock's own short and `extra` USDC more of it. */
  const marginFor = (units: bigint, extra: bigint, corePx = PX): bigint =>
    rule(valueOf(units * UNIT, corePx) + extra, baseRisk);

  const holdings = [0n, 1n, 500n, 5_000n, 50_000n];
  const band = baseRisk.oracleBandBps;
  const corePrices = [-band, -band / 2n, 0n, band / 2n, band].map(
    (bps) => (PX * (BPS + bps)) / BPS,
  );

  it("sells the stock whose short uses the margin", () => {
    for (const units of holdings.slice(1)) {
      for (const extra of [0n, MIN_LIQUIDATION / 2n]) {
        const state = vaultWith(units, marginFor(units, extra), rule);

        for (const blockNumber of [1000n, 1001n]) {
          expect(evaluate({ ...state, blockNumber }, NOW)).toEqual({
            action: { kind: "unwindStep" },
            reason: "unwind-ready",
          });
        }
      }
    }
  });

  it("is only taken as far as the vault allows, wherever Core's price is in the band", () => {
    for (const corePx of corePrices) {
      for (const units of holdings) {
        for (const parts of [1n, 3n, 7n, 10n, 15n, 40n]) {
          const margin = marginFor(units, (baseRisk.maxLiquidation * parts) / 10n, corePx);
          const state = vaultWith(units, margin, rule, corePx);

          expect(vaultTakes(maxSeized(whale, state), state, rule, corePx)).toBe(true);
        }
      }
    }
  });

  it("is taken almost as far as the vault allows", () => {
    for (const units of holdings) {
      const stock = valueOf(units * UNIT, PX);
      // enough for the keeper to take about half a liquidation, whatever the band
      const spare = baseRisk.maxLiquidation / 2n + (2n * stock * band) / BPS;
      const state = vaultWith(units, marginFor(units, spare), rule);
      const seized = maxSeized(whale, state);

      // the band is all the keeper keeps back, on the whole short
      const kept = ((spare + stock) * (band + 2n)) / BPS;
      expect(valueOf(seized, PX)).toBeGreaterThanOrEqual(spare - kept);
      expect(evaluate(state, NOW).action).toEqual(liquidation(seized));
      expect(guards(liquidation(seized), state, NOW).ok).toBe(true);
      expect(guards(liquidation(seized + 1n), state, NOW)).toEqual({
        ok: false,
        reason: "size-exceeds-margin",
      });
    }
  });

  it("counts the short in flight as well as the open one", () => {
    const units = 500n;
    const delta = -1_000n;
    const extra = baseRisk.maxLiquidation / 2n;
    const state = vaultWith(units, marginFor(units, extra), rule);
    const busy = { ...state, pendingHedge: readyPending({ delta }) };

    expect(maxSeized(whale, busy)).toBe(maxSeized(whale, state) + delta * UNIT);
  });

  it("is sized as before with margin to spare", () => {
    for (const units of holdings) {
      const state = vaultWith(units, marginFor(units, 2n * baseRisk.maxLiquidation), rule);
      const cap = baseRisk.maxLiquidation * (BPS - band - 1n);

      expect(maxSeized(whale, state)).toBe((cap * 10n ** 18n) / BPS / PX);
    }
  });
});

describe("a liquidation and an unwind that are both possible", () => {
  const units = 5_000n;
  const both = vaultWith(units, entryMargin(10n * baseRisk.maxLiquidation, baseRisk));
  const reasonAt = (blockNumber: bigint, overrides: Partial<VaultState> = {}) =>
    evaluate({ ...both, blockNumber, ...overrides }, NOW).reason;

  it("take turns, so a liquidation the vault refuses can't hold up the sale", () => {
    expect(reasonAt(1000n)).toBe("liquidate-ready");
    expect(reasonAt(1001n)).toBe("unwind-ready");
    expect(reasonAt(1002n)).toBe("liquidate-ready");
  });

  it("don't while the unwind has to wait or there is nothing to sell", () => {
    for (const blockNumber of [1000n, 1001n]) {
      expect(reasonAt(blockNumber, { lastUnwindAt: NOW })).toBe("liquidate-ready");
      expect(reasonAt(blockNumber, { inventory: 0n, confirmedShort: 0n })).toBe("liquidate-ready");
    }
  });
});
