"use client";

import { useSyncExternalStore } from "react";

const MINUTE = 60_000;

const subscribe = (tick: () => void) => {
  const t = setInterval(tick, MINUTE / 2);
  return () => clearInterval(t);
};
// rounded to the minute, so it reads the same between React's calls until the minute turns
const read = () => Math.floor(Date.now() / MINUTE) * MINUTE;
const onServer = () => null;

/**
 * The time to the minute, for words like "today" or "in 5 min"; null on the server and while hydrating. The prerender
 * can't read the clock (its value would be baked into the page), so callers fall back to a clock-free format then.
 */
export function useNow(): number | null {
  return useSyncExternalStore(subscribe, read, onServer);
}
