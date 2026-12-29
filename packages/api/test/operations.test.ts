import { describe, expect, it } from "vitest";
import type { ActivityEvent } from "@seiz3/shared";

import { buildOperations } from "../src/operations.js";

/** Whole NVDAx in 18 decimals. */
const nvdax = (n: number) => (BigInt(n) * 10n ** 18n).toString();

/** The vault's events, one transaction per array, in chain order. */
function feed(...transactions: Pick<ActivityEvent, "type" | "args">[][]): ActivityEvent[] {
  return transactions.flatMap((events, i) =>
    events.map((e) => ({
      ...e,
      txHash: `0x${i + 1}`,
      blockNumber: String(i + 1),
      timestamp: i + 1,
    })),
  );
}

// each in the order the vault and its hook emit it
const liquidation = (n: number) => [
  { type: "HedgeSent" as const, args: { delta: `-${n}000`, limitPx: "1", tries: 1 } },
  { type: "LiquidationTaken" as const, args: { borrower: "0xb0", seized: nvdax(n), repaid: "1" } },
];
const unwind = (n: number) => [
  { type: "HedgeSent" as const, args: { delta: `${n}000`, limitPx: "1", tries: 1 } },
  { type: "Unwound" as const, args: { chunk: nvdax(n), usdcOut: "1" } },
];
const purchase = (n: number) => [...unwind(n), { type: "InventoryFill" as const, args: {} }];
const retry = (delta: string) => [
  { type: "HedgeSent" as const, args: { delta, limitPx: "1", tries: 2 } },
];
const confirmation = (actual: string) => [
  { type: "HedgeConfirmed" as const, args: { actual, target: actual } },
];

const summary = (events: ActivityEvent[], inventory: string) =>
  buildOperations(events, [], BigInt(inventory)).operations.map((o) => ({
    id: o.id,
    orders: o.orders.map((order) => order.delta),
    confirmedBy: o.confirmed?.txHash ?? null,
  }));

describe("buildOperations: one confirmation per hedge", () => {
  it("gives each operation its own confirmation when they don't overlap", () => {
    const events = feed(liquidation(40), confirmation("-40000"), unwind(2), confirmation("-38000"));

    expect(summary(events, nvdax(38))).toEqual([
      { id: "LIQ-1", orders: ["-40000"], confirmedBy: "0x2" },
      { id: "UNW-1", orders: ["2000"], confirmedBy: "0x4" },
    ]);
  });

  it("settles an unwind together with the liquidation that overtook its buy-back", () => {
    const events = feed(
      liquidation(40),
      confirmation("-40000"),
      unwind(2),
      liquidation(10), // the vault doesn't wait for the buy-back
      confirmation("-48000"),
    );

    expect(summary(events, nvdax(48))).toEqual([
      { id: "LIQ-1", orders: ["-40000"], confirmedBy: "0x2" },
      { id: "UNW-1", orders: ["2000"], confirmedBy: "0x5" },
      { id: "LIQ-2", orders: ["-10000"], confirmedBy: "0x5" },
    ]);
  });

  it("settles a run of liquidations with one confirmation", () => {
    const events = feed(liquidation(10), liquidation(40), confirmation("-50000"));

    expect(summary(events, nvdax(50))).toEqual([
      { id: "LIQ-1", orders: ["-10000"], confirmedBy: "0x3" },
      { id: "LIQ-2", orders: ["-40000"], confirmedBy: "0x3" },
    ]);
  });

  it("counts a retry after such an overlap toward the liquidation, and settles both once it is confirmed", () => {
    // HyperCore rejected both orders: one more covers what is missing
    const overlap = [
      liquidation(40),
      confirmation("-40000"),
      unwind(2),
      liquidation(10),
      retry("-8000"),
    ];

    expect(summary(feed(...overlap), nvdax(48)).map((o) => o.confirmedBy)).toEqual([
      "0x2",
      null,
      null,
    ]);
    expect(summary(feed(...overlap, confirmation("-48000")), nvdax(48)).slice(1)).toEqual([
      { id: "UNW-1", orders: ["2000"], confirmedBy: "0x6" },
      { id: "LIQ-2", orders: ["-10000", "-8000"], confirmedBy: "0x6" },
    ]);
  });
});

/** Anyone can call the vault and its hook from a contract, several times in one transaction. */
describe("buildOperations: several steps in one transaction", () => {
  it("confirms the last operation, not the purchase that follows the sync", () => {
    const events = feed(
      liquidation(40),
      [...confirmation("-40000"), ...purchase(2)],
      confirmation("-38000"),
    );

    expect(summary(events, nvdax(38))).toEqual([
      { id: "LIQ-1", orders: ["-40000"], confirmedBy: "0x2" },
      { id: "UNW-1", orders: ["2000"], confirmedBy: "0x3" },
    ]);
  });

  it("tells a purchase from the liquidation right behind it", () => {
    const events = feed(
      liquidation(40),
      confirmation("-40000"),
      [...purchase(2), ...liquidation(10)],
      confirmation("-48000"),
    );

    expect(summary(events, nvdax(48))).toEqual([
      { id: "LIQ-1", orders: ["-40000"], confirmedBy: "0x2" },
      { id: "UNW-1", orders: ["2000"], confirmedBy: "0x4" },
      { id: "LIQ-2", orders: ["-10000"], confirmedBy: "0x4" },
    ]);
    const { operations } = buildOperations(events, [], BigInt(nvdax(48)));
    expect(operations.map((o) => o.soldTo)).toEqual([null, "buyer", null]);
    expect(operations.map((o) => o.held)).toEqual([nvdax(38), "0", nvdax(10)]);
  });

  it("leaves a retry with its own operation when a liquidation follows it", () => {
    const events = feed(liquidation(40), confirmation("-40000"), unwind(2), [
      ...retry("2000"),
      ...liquidation(10),
    ]);

    expect(summary(events, nvdax(48)).slice(1)).toEqual([
      { id: "UNW-1", orders: ["2000", "2000"], confirmedBy: null },
      { id: "LIQ-2", orders: ["-10000"], confirmedBy: null },
    ]);
  });
});
