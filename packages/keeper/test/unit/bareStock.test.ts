import { describe, expect, it } from "vitest";

import { verifyEffect } from "../../src/executor.js";
import {
  PAUSE_HEDGE,
  PAUSE_MARGIN,
  PAUSE_OWNER,
  evaluate,
  guards,
  lacksShort,
} from "../../src/riskCalc.js";
import type { Action, VaultState } from "../../src/types.js";
import {
  BORROWER_A,
  BORROWER_A_MAX_SEIZE,
  MARKET_ID,
  NOW,
  USDC,
  liquidatableBorrower,
  makeState,
  readyPending,
} from "./fixtures.js";

const UNIT = 10n ** 15n; // one Core size unit in NVDAx
const sync: Action = { kind: "syncHedge" };
const liquidation: Action = {
  kind: "liquidate",
  marketId: MARKET_ID,
  borrower: BORROWER_A,
  seizedAssets: BORROWER_A_MAX_SEIZE,
};

// HyperCore closed the short and the vault sent no new one, since the account can't carry it. `unpause` clears the flags
// after a margin top-up, so nothing but the missing short tells the keeper that a sync is due.
describe.each([1n, 500n, 2000n, 7777n])("stock without its short, maxUnhedged %s", (limit) => {
  const held = 20n * limit;

  /** Nothing in flight, and the short `missing` units smaller than the stock. */
  const bare = (missing: bigint, overrides: Partial<Omit<VaultState, "risk">> = {}) =>
    makeState({
      inventory: held * UNIT + UNIT - 1n, // with dust, which counts as nothing
      confirmedShort: missing - held,
      ...overrides,
      risk: { maxUnhedged: limit },
    });

  it("is what the vault calls it: more missing than maxUnhedged", () => {
    expect(lacksShort(bare(held))).toBe(true);
    expect(lacksShort(bare(limit + 1n))).toBe(true);
    expect(lacksShort(bare(limit))).toBe(false);
    expect(lacksShort(bare(-limit - 1n))).toBe(false); // too big a short
  });

  it("counts an order in flight, as the vault does", () => {
    expect(lacksShort(bare(held, { pendingHedge: readyPending({ delta: -held }) }))).toBe(false);
    expect(lacksShort(bare(-limit, { pendingHedge: readyPending({ delta: limit }) }))).toBe(false);
  });

  // Audit lead "the liquidation path ignores a short that HyperCore closed": the vault's `confirmedShort` is from its last
  // sync or sale, and doesn't show it. The gateway's snapshot does.
  it("is seen as soon as the gateway shows it, whatever the vault read last", () => {
    const closed = bare(0n, { shortOnCore: 0n, borrowers: [liquidatableBorrower()] });

    expect(evaluate(closed, NOW)).toEqual({ action: sync, reason: "short-missing" });
  });

  it("is synced first, ahead of a liquidation the vault would refuse", () => {
    const borrowers = [liquidatableBorrower()];

    expect(evaluate(bare(held, { borrowers }), NOW)).toEqual({
      action: sync,
      reason: "short-missing",
    });
    expect(evaluate(bare(limit, { borrowers }), NOW).reason).toBe("liquidate-ready");
  });

  it("holds a liquidation back while the order in flight covers only a part", () => {
    const borrowers = [liquidatableBorrower()];
    const waiting = readyPending({ delta: -1n, sentAt: NOW }); // the sync isn't due yet

    expect(evaluate(bare(limit + 2n, { borrowers, pendingHedge: waiting }), NOW).reason).toBe(
      "wait-order-delay",
    );
    expect(evaluate(bare(limit + 1n, { borrowers, pendingHedge: waiting }), NOW).reason).toBe(
      "liquidate-ready",
    );
  });

  it("is synced even with the margin still short: the vault sends what the account can carry, or pauses", () => {
    expect(evaluate(bare(held, { marginShortfall: USDC(1) }), NOW).reason).toBe("short-missing");
  });

  it("is not synced over and over while the vault is paused for it", () => {
    const pauseFlags = PAUSE_HEDGE | PAUSE_MARGIN;

    const waiting = bare(held, { pauseFlags, marginShortfall: USDC(1) });
    expect(evaluate(waiting, NOW).action).not.toEqual(sync);
    const funded = bare(held, { pauseFlags });
    expect(evaluate(funded, NOW)).toEqual({ action: sync, reason: "clear-pause" });
  });

  it("is left alone under an owner pause: margin may be on its way", () => {
    expect(evaluate(bare(held, { pauseFlags: PAUSE_OWNER }), NOW).reason).toBe("paused");
  });

  it("passes the guard for a sync and fails the one for a liquidation", () => {
    const borrowers = [liquidatableBorrower()];

    expect(guards(sync, bare(held), NOW).ok).toBe(true);
    expect(guards(sync, bare(limit), NOW)).toEqual({ ok: false, reason: "no-pending-hedge" });
    expect(guards(liquidation, bare(held, { borrowers }), NOW)).toEqual({
      ok: false,
      reason: "short-missing",
    });
    expect(guards(liquidation, bare(limit, { borrowers }), NOW).ok).toBe(true);
  });

  it("counts a sync that paused the vault as one that worked, so the breaker stays closed", () => {
    const before = bare(held);
    const after = bare(held, { pauseFlags: PAUSE_HEDGE | PAUSE_MARGIN });

    expect(verifyEffect(before, after, sync)).toEqual({
      ok: true,
      detail: "no margin for the short, vault paused (flags 3)",
    });
    expect(verifyEffect(after, after, sync).ok).toBe(false);
  });
});
