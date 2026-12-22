// The two facts RiskParams needs from off-chain, computed without Chainlink CRE (the bots' `market` feed sets them as
// the owner): is the US stock market in its regular session, and how much NVDA HyperCore's book can take from the
// vault's hedge. The same rules as the CRE workflow's packages/cre/src/marketHours.ts and book.ts, which can't be
// shared directly (that package builds for the CRE WASM runtime).

// ─── market hours ──────────────────────────────────────────────────────────

export interface MarketHoursConfig {
  readonly open: string; // "HH:MM" New York time, e.g. "09:30"
  readonly close: string; // "HH:MM", e.g. "16:00"
  readonly earlyClose: string; // "HH:MM" on early-close days, e.g. "13:00"
  readonly holidays: readonly string[]; // "YYYY-MM-DD": the exchange is closed all day
  readonly earlyCloses: readonly string[]; // "YYYY-MM-DD": the session ends at `earlyClose`
}

/** NYSE regular hours, holidays and early closes, 2026–2027. Extend the lists before 2028. */
export const NYSE_HOURS: MarketHoursConfig = {
  open: "09:30",
  close: "16:00",
  earlyClose: "13:00",
  holidays: [
    "2026-01-01", "2026-01-19", "2026-02-16", "2026-04-03", "2026-05-25", "2026-06-19", "2026-07-03", "2026-09-07",
    "2026-11-26", "2026-12-25", "2027-01-01", "2027-01-18", "2027-02-15", "2027-03-26", "2027-05-31", "2027-06-18",
    "2027-07-05", "2027-09-06", "2027-11-25", "2027-12-24",
  ],
  earlyCloses: ["2026-11-27", "2026-12-24", "2027-11-26"],
};

const HOUR_MS = 3_600_000;

export function minutesOf(hhmm: string): number {
  const m = /^(\d{2}):(\d{2})$/.exec(hhmm);
  if (!m || Number(m[1]) > 23 || Number(m[2]) > 59) throw new Error(`market hours: not HH:MM: ${hhmm}`);
  return Number(m[1]) * 60 + Number(m[2]);
}

/** Day of month of the `nth` Sunday of `month` (0-based) in `year`. */
function nthSunday(year: number, month: number, nth: number): number {
  return 1 + ((7 - new Date(Date.UTC(year, month, 1)).getUTCDay()) % 7) + 7 * (nth - 1);
}

/** New York's UTC offset in hours at `ms`: −4 from the 2nd Sunday of March (2:00 EST) to the 1st Sunday of
 *  November (2:00 EDT), −5 otherwise. */
export function newYorkOffsetHours(ms: number): number {
  const year = new Date(ms).getUTCFullYear();
  const dstStart = Date.UTC(year, 2, nthSunday(year, 2, 2), 2 + 5);
  const dstEnd = Date.UTC(year, 10, nthSunday(year, 10, 1), 2 + 4);
  return ms >= dstStart && ms < dstEnd ? -4 : -5;
}

/** The New York calendar day ("YYYY-MM-DD"), weekday (0 = Sunday) and minute of the day at `ms`. */
export function newYorkTime(ms: number): { day: string; weekday: number; minute: number } {
  const local = new Date(ms + newYorkOffsetHours(ms) * HOUR_MS);
  return {
    day: local.toISOString().slice(0, 10),
    weekday: local.getUTCDay(),
    minute: local.getUTCHours() * 60 + local.getUTCMinutes(),
  };
}

/** Is the market in its regular session at `ms`: a weekday that isn't a holiday, between open and (early) close. */
export function isMarketOpen(ms: number, cfg: MarketHoursConfig = NYSE_HOURS): boolean {
  const { day, weekday, minute } = newYorkTime(ms);
  if (weekday === 0 || weekday === 6 || cfg.holidays.includes(day)) return false;
  const close = minutesOf(cfg.earlyCloses.includes(day) ? cfg.earlyClose : cfg.close);
  return minute >= minutesOf(cfg.open) && minute < close;
}

// ─── hedge capacity ────────────────────────────────────────────────────────
// The vault shorts with an IOC sell limited to oraclePx × (1 − hedgeCapBps), so every bid at or above that price can
// fill it. Their size, valued at the oracle (the price `maxLiquidation` is checked at), is the capacity. Bigint
// throughout: this number sizes liquidations.

export interface BookLevel {
  readonly px: string;
  readonly sz: string;
}

const WAD = 10n ** 18n;
const BPS = 10_000n;

/** A plain non-negative decimal string ("214.7") as an integer with `decimals` places; extra places are cut. */
export function parseDecimal(value: string, decimals: number): bigint {
  const m = /^(\d+)(?:\.(\d+))?$/.exec(value);
  if (!m) throw new Error(`not a plain decimal: ${value}`);
  const frac = (m[2] ?? "").slice(0, decimals).padEnd(decimals, "0");
  return BigInt(m[1]!) * 10n ** BigInt(decimals) + BigInt(frac === "" ? "0" : frac);
}

/** Lowest bid the vault's IOC sell reaches, USDC 6 dec, rounded up so a bid below the limit never counts. */
export function hedgeFloorUsd6(oracleUsd6: bigint, hedgeCapBps: bigint): bigint {
  return (oracleUsd6 * (BPS - hedgeCapBps) + BPS - 1n) / BPS;
}

/** NVDA (18 dec) bid at or above the hedge floor. */
export function bidDepth(bids: readonly BookLevel[], floorUsd6: bigint): bigint {
  let depth = 0n;
  for (const level of bids) {
    if (parseDecimal(level.px, 6) >= floorUsd6) depth += parseDecimal(level.sz, 18);
  }
  return depth;
}

/** USDC (6 dec) one hedge can sell into: depth inside the band × oracle, scaled by the share of the book we take. */
export function hedgeCapacityUsd6(
  bids: readonly BookLevel[],
  oracleUsd6: bigint,
  hedgeCapBps: bigint,
  bookShareBps: bigint,
): bigint {
  const depth = bidDepth(bids, hedgeFloorUsd6(oracleUsd6, hedgeCapBps));
  return (((depth * oracleUsd6) / WAD) * bookShareBps) / BPS;
}
