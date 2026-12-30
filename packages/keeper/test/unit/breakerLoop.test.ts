import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { executeAction, verifyEffect } from "../../src/executor.js";
import type { Config } from "../../src/types.js";
import { makeConfig, makeState } from "./fixtures.js";

// The Breaker class has tests of its own. These run the keeper's real loop (src/index.ts) with an action due on every
// tick, and count what it tries to send: the loop has to come back to the breaker once its cooldown is over.

const TICK_MS = 1000;
const FAILURES = 3;

let cfg: Config;

vi.mock("../../src/config.js", () => ({ loadConfig: () => cfg }));
vi.mock("../../src/clients.js", () => ({
  makeClients: () => ({
    publicClient: {},
    account: { address: "0x" },
    nonces: { reset: () => {} },
  }),
}));
vi.mock("../../src/startup.js", () => ({
  StartupError: class extends Error {},
  runStartup: async () => ({ checks: [] }),
}));
vi.mock("../../src/state.js", () => ({
  readState: async () => ({ state: makeState(), scan: { borrowers: [], liquidatableCount: 0 } }),
}));
vi.mock("../../src/export.js", () => ({
  buildPollExport: () => ({}),
  serializePollExport: () => "{}",
}));
vi.mock("../../src/borrowerScan.js", () => ({
  BorrowerScan: class {
    prune() {}
    poll = async () => [];
    behind = () => 0n;
  },
}));
vi.mock("../../src/riskEngine.js", () => ({
  describeError: String,
  buildRiskRequest: () => ({}),
  RiskEngineClient: class {
    decide = async () => ({
      ok: true,
      latencyMs: 1,
      attempts: 1,
      decision: {
        action: { kind: "syncHedge" },
        reason: "sync-ready",
        engineVersion: "test",
        confidenceBps: 10_000,
      },
    });
  },
}));
vi.mock("../../src/executor.js", () => ({ executeAction: vi.fn(), verifyEffect: vi.fn() }));

const send = vi.mocked(executeAction);
const failed = { status: "failed", reason: "RPC timeout" } as unknown as Awaited<
  ReturnType<typeof executeAction>
>;
const sent = { status: "sent", hash: "0x", gas: 1n, blockNumber: 1n } as unknown as Awaited<
  ReturnType<typeof executeAction>
>;

/** Starts the loop: the first tick runs at once, then one every TICK_MS. */
async function startKeeper(breakerCooldownMs: number): Promise<void> {
  cfg = makeConfig({
    tickMs: TICK_MS,
    maxConsecutiveReverts: FAILURES,
    maxActionsPerMinute: 1000,
    breakerCooldownMs,
    morphoApiEnabled: false,
  });
  // the copies the loop is about to get: it opens no port and prints nothing
  const { Logger, Telemetry } = await import("../../src/observe.js");
  vi.spyOn(Telemetry.prototype, "startHealthServer").mockReturnValue({} as never);
  for (const method of ["line", "error", "decision"] as const) {
    vi.spyOn(Logger.prototype, method).mockImplementation(() => {});
  }
  await import("../../src/index.js");
  await vi.advanceTimersByTimeAsync(0);
}

const ticks = (n: number) => vi.advanceTimersByTimeAsync(n * TICK_MS);

beforeEach(() => {
  vi.resetModules(); // index.ts starts its loop when it is imported
  vi.useFakeTimers();
  send.mockReset().mockResolvedValue(failed);
  vi.mocked(verifyEffect).mockReset().mockReturnValue({ ok: true, detail: "done" });
  vi.spyOn(process, "on").mockReturnValue(process);
});

afterEach(() => {
  vi.clearAllTimers();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe.each([10, 60])("the keeper's loop with a breaker cooldown of %s ticks", (cooldown) => {
  it("stops after three failures, then tries once per cooldown", async () => {
    await startKeeper(cooldown * TICK_MS);
    await ticks(FAILURES - 1);
    expect(send).toHaveBeenCalledTimes(FAILURES);

    await ticks(cooldown - 1);
    expect(send).toHaveBeenCalledTimes(FAILURES); // open
    await ticks(1);
    expect(send).toHaveBeenCalledTimes(FAILURES + 1); // one trial, which fails too
    await ticks(cooldown - 1);
    expect(send).toHaveBeenCalledTimes(FAILURES + 1);
    await ticks(1);
    expect(send).toHaveBeenCalledTimes(FAILURES + 2);
  });

  it("works on as before once a trial goes through", async () => {
    await startKeeper(cooldown * TICK_MS);
    await ticks(FAILURES - 1);
    send.mockResolvedValue(sent);
    await ticks(cooldown);
    expect(send).toHaveBeenCalledTimes(FAILURES + 1);
    await ticks(5);
    expect(send).toHaveBeenCalledTimes(FAILURES + 6); // every tick again
  });

  it("counts the cooldown from when a send failed, not from when its tick began", async () => {
    await startKeeper(cooldown * TICK_MS);
    await ticks(FAILURES - 2);
    // the third send waits for a receipt that never comes, for longer than the cooldown
    const wait = 2 * cooldown * TICK_MS;
    send.mockImplementationOnce(
      () => new Promise((resolve) => setTimeout(() => resolve(failed), wait)),
    );
    await ticks(1);
    await vi.advanceTimersByTimeAsync(wait);
    expect(send).toHaveBeenCalledTimes(FAILURES);

    await ticks(cooldown - 1);
    expect(send).toHaveBeenCalledTimes(FAILURES);
    await ticks(1);
    expect(send).toHaveBeenCalledTimes(FAILURES + 1);
  });
});

describe("the keeper's loop without a breaker cooldown", () => {
  it("waits for a restart", async () => {
    await startKeeper(0);
    await ticks(3600);
    expect(send).toHaveBeenCalledTimes(FAILURES);
  });
});
