/** USDC (6 dec, as a decimal string or bigint) → "$16,492". */
export const usd = (v: string | bigint, digits = 0) =>
  (Number(v) / 1e6).toLocaleString("en-US", {
    style: "currency",
    currency: "USD",
    minimumFractionDigits: digits,
    maximumFractionDigits: digits,
  });

/** A plain dollar number → "$205.00". */
export const price = (v: number) =>
  v.toLocaleString("en-US", { style: "currency", currency: "USD", minimumFractionDigits: 2 });

/** NVDAx (18 dec) → NVDA as a number. */
export const nvdax = (v: string | bigint) => Number(v) / 1e18;

/** HyperCore size units → NVDA as a number. */
export const coreSize = (v: string | bigint, szDecimals: number) => Number(v) / 10 ** szDecimals;

/** A ratio → "+1.25%" / "−0.40%". */
export const signedPct = (v: number, digits = 2) => `${v >= 0 ? "+" : "−"}${Math.abs(v * 100).toFixed(digits)}%`;

export const shortHash = (hash: string) => `${hash.slice(0, 6)}…${hash.slice(-4)}`;

// ─── time: one format per job, the same everywhere ───────────────────────

const clock = (d: Date, seconds = true) =>
  d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", ...(seconds ? { second: "2-digit" } : {}), hour12: false });

/**
 * A moment in a feed or list: "14:02:11" today, "Dec 18 14:02" on an earlier day, in the viewer's timezone. `now`
 * (from `useNow`) says what today is; without it (the prerender) it's the time of day only.
 */
export function when(t: number, now: number | null = null): string {
  const d = new Date(t);
  if (now === null || d.toDateString() === new Date(now).toDateString()) return clock(d);
  return `${d.toLocaleDateString([], { month: "short", day: "numeric" })} ${clock(d, false)}`;
}

/** The full date and time, where one moment is the subject (a transaction): "Dec 19, 2026, 14:02:11". */
export const dateTime = (t: number) =>
  new Date(t).toLocaleString([], {
    year: "numeric",
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hour12: false,
  });

/** How long until a moment, in words: "in 45 s", "in 12 min", "in 3 h 5 min". `now`: `useNow()`, or `Date.now()` in a handler. */
export function until(t: number, now: number): string {
  const s = Math.max(0, Math.round((t - now) / 1000));
  if (s < 60) return `in ${s} s`;
  const min = Math.ceil(s / 60);
  if (min < 60) return `in ${min} min`;
  const h = Math.floor(min / 60);
  return min % 60 === 0 ? `in ${h} h` : `in ${h} h ${min % 60} min`;
}
