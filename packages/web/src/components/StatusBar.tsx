import type { ReactNode } from "react";
import type { Snapshot } from "@seiz3/shared";
import { nvdax, price, signedPct, when } from "@/lib/format";
import { Hint } from "./interactive";
import { Label, Tag, type Tone } from "./ui";

/** The vault won't sell into a pool more than this far from HyperCore's price (RiskParams.oracleBandBps). */
const BAND = 0.015;

const drained = (pool: number, oracle: number) => oracle > 0 && pool < oracle / 2;

function Cell({ label, hint, children, className = "" }: { label: ReactNode; hint?: ReactNode; children: ReactNode; className?: string }) {
  return (
    <div className={`flex min-w-0 flex-col justify-center gap-1 bg-panel px-3 py-2.5 md:shrink-0 md:px-4 ${className}`}>
      <span className="flex items-center gap-1.5">
        <Label>{label}</Label>
        {hint && <Hint>{hint}</Hint>}
      </span>
      <div className="flex flex-wrap items-center gap-x-2 gap-y-1 font-mono text-body">{children}</div>
    </div>
  );
}

/** Where the weekend story stands: market closed or open, and whether the pool is a place the vault can sell into. */
export function StatusBar({ data }: { data: Snapshot }) {
  const oracle = data.hyperliquid?.oraclePx ?? 0;
  const gap = oracle > 0 ? data.pool.price / oracle - 1 : 0;
  const holding = BigInt(data.vault.inventory) > 0n;
  // market A dumps into its own thin pool, and the vault's pool stays deep
  const thin = data.thinPool;
  const pool: { text: string; tone: Tone } =
    !thin && drained(data.pool.price, oracle)
      ? { text: "drained", tone: "down" }
      : holding && Math.abs(gap) > BAND
        ? { text: "holding", tone: "warn" }
        : { text: "in line", tone: "muted" };
  const thinGap = thin && oracle > 0 ? thin.price / oracle - 1 : 0;

  return (
    // phones: a two-column grid, nothing hidden off to the side; wider: one row. The 1px gaps over `line` draw the rules.
    <section className="grid grid-cols-2 gap-px overflow-hidden rounded-[3px] border border-line bg-line md:flex md:overflow-x-auto [&>*:last-child:nth-child(odd)]:col-span-2">
      <Cell label="Session" hint="Whether the US stock market is open. After the bell NVDAx keeps trading on-chain in thin pools, and a weekend price gap can push loans past their limit.">
        <Tag tone={data.marketOpen ? "up" : "warn"}>{data.marketOpen ? "Monday · market open" : "Weekend · market closed"}</Tag>
      </Cell>
      <Cell
        label="NVDA · HyperCore"
        hint="NVIDIA's price on HyperCore, where the vault holds its short. Every other price here is measured against it."
      >
        <span className="text-lead font-medium">{oracle > 0 ? price(oracle) : "–"}</span>
      </Cell>
      <Cell
        label={thin ? "Vault's v4 pool" : "Uniswap v4 pool"}
        hint={
          <>
            The Uniswap v4 pool the vault sells into, and how far its price is from HyperCore&apos;s.{" "}
            <strong className="font-semibold">In line</strong>: within ±{(BAND * 100).toFixed(1)}%, so the vault may
            sell. <strong className="font-semibold">Holding</strong>: further off, so the vault keeps the stock, hedged,
            and waits. <strong className="font-semibold">Drained</strong>: the pool trades under half HyperCore&apos;s
            price.
          </>
        }
      >
        <span className="text-lead font-medium">{price(data.pool.price)}</span>
        {oracle > 0 && <span className={Math.abs(gap) > BAND ? "text-warn" : "text-muted"}>{signedPct(gap)}</span>}
        <Tag tone={pool.tone}>{pool.text}</Tag>
      </Cell>
      {thin && (
        <Cell
          label="Market A's pool"
          hint="The thin pool Market A's naive liquidator dumps seized stock into, at any price. Shown for comparison."
        >
          <span className="text-lead font-medium">{price(thin.price)}</span>
          {oracle > 0 && <span className={Math.abs(thinGap) > BAND ? "text-down" : "text-muted"}>{signedPct(thinGap)}</span>}
          {drained(thin.price, oracle) && <Tag tone="down">drained</Tag>}
        </Cell>
      )}
      {data.hook && (
        <Cell
          label="Vault's ask · v4 hook"
          hint={
            <>
              The price at which the hook sells the vault&apos;s stock straight to a buyer: HyperCore&apos;s price plus a
              spread. The fee is what other swaps on the pool pay: tight while the stock market is open, wide after the
              bell. <strong className="font-semibold">For sale</strong> is how much one buy can take right now;{" "}
              <strong className="font-semibold">waiting</strong> means the hook pauses until the last buy-back is
              confirmed, or until the pool trades at or above the ask.
            </>
          }
        >
          <span className="text-lead font-medium">{price(data.hook.ask)}</span>
          <Tag tone={data.hook.open ? "muted" : "warn"}>
            {data.hook.open ? "fee" : "after-hours fee"} {(data.hook.fee / 10_000).toFixed(2)}%
          </Tag>
          {BigInt(data.hook.capacity) > 0n ? (
            <span className="text-foreground">{nvdax(data.hook.capacity).toFixed(3)} for sale</span>
          ) : (
            holding && <span className="text-muted">waiting</span>
          )}
        </Cell>
      )}
      <Cell label="Sells within" hint="The vault only sells into the pool while its price is this close to HyperCore's.">
        <span className="text-muted">±{(BAND * 100).toFixed(1)}%</span>
      </Cell>
      {/* prerendered in the server's timezone, shown in the viewer's */}
      <Cell label="Updated" className="md:flex-1 md:items-end">
        <span className="text-muted" suppressHydrationWarning>
          {when(data.updatedAt)}
        </span>
      </Cell>
    </section>
  );
}
