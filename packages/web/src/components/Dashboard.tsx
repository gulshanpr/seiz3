"use client";

import Link from "next/link";
import type { Snapshot } from "@seiz3/shared";
import { API_URL, exampleSnapshot, useLive, useSnapshot } from "@/lib/api";
import { CHAIN_LABEL } from "@/lib/chain";
import { when } from "@/lib/format";
import { ActivityFeed } from "./ActivityFeed";
import { HedgeStrip } from "./HedgeStrip";
import { HyperliquidPanel } from "./HyperliquidPanel";
import { ArrowRightIcon } from "./icons";
import { MarketColumns } from "./MarketColumns";
import { Operations } from "./Operations";
import { StatusBar } from "./StatusBar";
import { Banner } from "./ui";

/** Blocks the feed may trail the head before it's worth saying (a poll is 1–2 blocks). */
const FEED_LAG = 5;

const API_HOST = (() => {
  try {
    return new URL(API_URL).host;
  } catch {
    return API_URL;
  }
})();

/** What this page is, and the two ways in for someone who just arrived. */
function Intro() {
  return (
    <section className="flex flex-col gap-3 rounded-[3px] border border-line bg-panel px-4 py-3.5 md:flex-row md:items-center md:justify-between md:gap-8">
      <div className="flex max-w-[78ch] flex-col gap-1">
        <h1 className="text-lead font-semibold tracking-tight">Seiz3, live on {CHAIN_LABEL}</h1>
        <p className="text-ui leading-relaxed text-muted">
          When a loan backed by tokenized NVDA goes past its limit, the Seiz3 vault buys the stock instead of dumping it,
          shorts the same amount on HyperCore so a price move can&apos;t hurt it, and sells it back through a Uniswap v4
          hook. Market A below is a naive liquidator, for comparison.
        </p>
      </div>
      <div className="flex shrink-0 flex-wrap gap-2">
        <Link
          href="/try"
          className="inline-flex h-10 items-center gap-1.5 rounded-[3px] bg-brand px-4 text-body font-semibold text-black hover:bg-brand/90"
        >
          Try it as a borrower <ArrowRightIcon className="size-3.5" />
        </Link>
        <Link
          href="/how"
          className="inline-flex h-10 items-center rounded-[3px] border border-line-strong px-4 text-body text-foreground hover:bg-raised"
        >
          How it works
        </Link>
      </div>
    </section>
  );
}

/** Says why the page isn't live instead of quietly showing old numbers; nothing while everything is current. */
function FeedBanner({ data }: { data: Snapshot }) {
  const live = useLive();
  const at = live.receivedAt === null ? "" : ` Showing the numbers from ${when(live.receivedAt)}.`;
  const feed = data.feed;
  const lines: string[] = [];
  if (live.down) lines.push(`Live updates lost: reconnecting to the API, and refreshing every few seconds meanwhile.${at}`);
  else if (live.apiError) lines.push(`The API can't read the chain right now (${live.apiError}).${at}`);
  if (feed && feed.behind > FEED_LAG) {
    lines.push(`Activity is ${feed.behind} blocks behind the chain${feed.error ? ` (${feed.error})` : ""}: catching up.`);
  }
  if (feed && feed.historyLeft > 0) {
    lines.push(`Loading earlier activity, ${feed.historyLeft} blocks to go${feed.error ? ` (logs RPC: ${feed.error})` : ""}.`);
  }
  if (lines.length === 0) return null;
  return (
    <Banner>
      <div role="status" className="flex flex-col gap-0.5">
        {lines.map((l) => (
          <p key={l}>{l}</p>
        ))}
      </div>
    </Banner>
  );
}

/** Until the first live snapshot, or while none can be fetched, the page shows a recorded one: say so, plainly. */
function ExampleBanner({ failed }: { failed: boolean }) {
  return (
    <Banner tone={failed ? "warn" : "muted"}>
      <p role="status" className="flex items-start gap-2.5">
        <span className={`mt-[7px] size-1.5 shrink-0 rounded-full ${failed ? "bg-warn" : "bg-muted animate-pulse-dot"}`} />
        <span>
          {failed ? (
            <>
              Can&apos;t reach the live system ({API_HOST}) right now, so the numbers below are a{" "}
              <strong className="font-semibold">recorded example</strong>. Retrying every few seconds. The{" "}
              <Link href="/how" className="underline hover:text-foreground">
                How it works
              </Link>{" "}
              page explains the system meanwhile.
            </>
          ) : (
            <>
              Connecting to the live system. Until it answers, the numbers below are a{" "}
              <strong className="font-semibold">recorded example</strong>.
            </>
          )}
        </span>
      </p>
    </Banner>
  );
}

export function Dashboard() {
  const { data: live, isPlaceholderData, isError } = useSnapshot();
  // the query shows the recorded snapshot while it's pending; once a fetch fails it has nothing, so fall back to it here
  const data = live ?? exampleSnapshot;
  const example = isPlaceholderData || live === undefined;

  return (
    <div className="flex flex-col gap-2 pb-20" aria-busy={example && !isError}>
      <Intro />
      {example ? <ExampleBanner failed={isError} /> : <FeedBanner data={data} />}
      <StatusBar data={data} />
      <div className="grid gap-2 lg:grid-cols-12">
        <HedgeStrip vault={data.vault} coreShort={data.hyperliquid?.size ?? null} className="lg:col-span-8" />
        <HyperliquidPanel data={data.hyperliquid} className="lg:col-span-4" />
      </div>
      <MarketColumns markets={data.markets} />
      <div className="grid gap-2 lg:grid-cols-12">
        <Operations operations={data.operations ?? []} szDecimals={data.vault.szDecimals} className="lg:col-span-6" />
        <ActivityFeed events={data.activity} szDecimals={data.vault.szDecimals} className="lg:col-span-6" />
      </div>
    </div>
  );
}
