import { describe, expect, it } from "vitest";

import { evaluate } from "../../src/riskCalc.js";
import type { Risk, VaultState } from "../../src/types.js";
import { NOW, PRICE_100, baseRisk, liquidatableBorrower, makeState } from "./fixtures.js";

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

/** A hedged vault holding `units` of stock, with `margin` on HyperCore, whose rule for a liquidation is `rule`. */
const vaultWith = (units: bigint, margin: bigint, rule = entryMargin, corePx = PX): VaultState =>
  makeState({
    borrowers: [liquidatableBorrower()],
    inventory: units * UNIT,
    confirmedShort: -units,
    coreUsdc: margin,
    marginTarget: rule(valueOf(units * UNIT, corePx) + baseRisk.maxLiquidation, baseRisk),
  });

/** The vault's LowMargin check. */
const vaultTakes = (seized: bigint, state: VaultState, rule = entryMargin, corePx = PX): boolean =>
  state.coreUsdc >= rule(valueOf(-state.confirmedShort * UNIT + seized, corePx), state.risk);

// Audit finding 14: the vault refuses a liquidation its margin can't carry, and the keeper doesn't know the limit.
describe("a borrower too big for the margin", () => {
  it("keeps the keeper from selling the stock whose short uses the margin", () => {
    const held = 5_000n;
    const state = vaultWith(held, entryMargin(valueOf(held * UNIT, PX), baseRisk));

    for (const blockNumber of [1000n, 1001n, 1002n]) {
      const { action, reason } = evaluate({ ...state, blockNumber }, NOW);
      expect(reason).toBe("liquidate-ready");
      if (action?.kind !== "liquidate") throw new Error("expected a liquidation");
      expect(vaultTakes(action.seizedAssets, state)).toBe(false);
    }
  });

  it("isn't taken in part either", () => {
    const state = vaultWith(0n, entryMargin(baseRisk.maxLiquidation / 2n, baseRisk));
    const { action } = evaluate(state, NOW);

    if (action?.kind !== "liquidate") throw new Error("expected a liquidation");
    expect(vaultTakes(action.seizedAssets, state)).toBe(false);
    expect(vaultTakes(action.seizedAssets / 2n, state)).toBe(true);
  });
});
