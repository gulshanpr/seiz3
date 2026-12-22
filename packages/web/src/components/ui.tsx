import type { ReactNode } from "react";
import { evmTxUrl } from "@/lib/chain";
import { shortHash } from "@/lib/format";
import { ExternalIcon } from "./icons";

/**
 * A terminal panel: a header bar (uppercase title, optional meta on the right), then the body. `doc` makes the title a
 * real section heading, for reading pages (How it works) rather than the dashboard's instrument panels.
 */
export function Panel({
  title,
  meta,
  accent,
  doc,
  className = "",
  bodyClassName = "p-3",
  children,
}: {
  title: ReactNode;
  meta?: ReactNode;
  /** A brand-tinted border all round: the panel the eye should go to first. */
  accent?: boolean;
  doc?: boolean;
  className?: string;
  bodyClassName?: string;
  children?: ReactNode;
}) {
  return (
    <section
      className={`flex min-w-0 flex-col rounded-[3px] border bg-panel ${accent ? "border-brand/40" : "border-line"} ${className}`}
    >
      <header
        className={`flex shrink-0 items-center gap-2 border-b border-line px-3 ${doc ? "min-h-12 py-2 sm:px-4" : "min-h-10 py-1.5"}`}
      >
        <h2
          className={
            doc
              ? "flex min-w-0 items-center gap-2 text-lead font-semibold tracking-tight text-foreground"
              : "flex min-w-0 items-center gap-2 truncate font-mono text-meta font-medium uppercase tracking-[0.08em] text-muted"
          }
        >
          {title}
        </h2>
        {meta && <div className="ml-auto flex shrink-0 items-center gap-2 text-meta text-faint">{meta}</div>}
      </header>
      <div className={`min-h-0 flex-1 ${bodyClassName}`}>{children}</div>
    </section>
  );
}

/** A small uppercase caption over a figure or a group. */
export function Label({ children, className = "" }: { children: ReactNode; className?: string }) {
  return <span className={`font-mono text-micro uppercase tracking-[0.08em] text-muted ${className}`}>{children}</span>;
}

/** A label over a figure. */
export function Stat({
  label,
  value,
  sub,
  tone = "",
  className = "",
}: {
  label: ReactNode;
  value: ReactNode;
  sub?: ReactNode;
  tone?: string;
  className?: string;
}) {
  return (
    <div className={`flex min-w-0 flex-col gap-1 ${className}`}>
      <Label>{label}</Label>
      <span className={`truncate font-mono text-body ${tone}`}>{value}</span>
      {sub && <span className="truncate font-mono text-meta text-faint">{sub}</span>}
    </div>
  );
}

const TAG_TONES = {
  up: "bg-up/12 text-up",
  down: "bg-down/12 text-down",
  warn: "bg-warn/12 text-warn",
  brand: "bg-brand/12 text-brand",
  evm: "bg-evm/12 text-evm",
  core: "bg-core/12 text-core",
  muted: "bg-foreground/6 text-muted",
} as const;

export type Tone = keyof typeof TAG_TONES;

export function Tag({ tone = "muted", title, children }: { tone?: Tone; title?: string; children: ReactNode }) {
  return (
    <span
      title={title}
      className={`inline-flex h-5 shrink-0 items-center gap-1 rounded-[2px] px-1.5 font-mono text-micro font-semibold uppercase tracking-wide ${TAG_TONES[tone]}`}
    >
      {children}
    </span>
  );
}

/** Label/value rows, values right-aligned in mono. */
export function KV({ rows }: { rows: [ReactNode, ReactNode][] }) {
  return (
    <dl className="flex flex-col">
      {rows.map(([k, v], i) => (
        <div key={i} className="flex items-baseline justify-between gap-4 border-b border-line/70 py-2 last:border-b-0">
          <dt className="text-ui text-muted">{k}</dt>
          <dd className="min-w-0 truncate text-right font-mono text-ui">{v}</dd>
        </div>
      ))}
    </dl>
  );
}

/** A thin bar, `value` from 0 to 1. */
export function Meter({ value, tone, className = "" }: { value: number; tone: string; className?: string }) {
  return (
    <div className={`h-1 overflow-hidden rounded-full bg-line-strong ${className}`}>
      <div className={`h-full ${tone}`} style={{ width: `${Math.min(1, Math.max(0, value)) * 100}%` }} />
    </div>
  );
}

const LINK = "inline-flex shrink-0 items-center gap-1 font-mono text-meta text-faint hover:text-foreground";

/** A transaction on the vault's chain, opened on Basescan. */
export function TxLink({ hash, className = "" }: { hash: string; className?: string }) {
  return (
    <a
      href={evmTxUrl(hash)}
      target="_blank"
      rel="noreferrer"
      className={`${LINK} ${className}`}
      title="Open on Basescan"
      aria-label={`Transaction ${shortHash(hash)} on Basescan (opens in a new tab)`}
    >
      {shortHash(hash)}
      <ExternalIcon />
    </a>
  );
}

/** Something on HyperCore (a fill, or the account that holds the short), opened on Hyperliquid's explorer. */
export function CoreLink({ href, label, className = "" }: { href: string; label: string; className?: string }) {
  return (
    <a
      href={href}
      target="_blank"
      rel="noreferrer"
      title="Open on Hyperliquid's explorer"
      aria-label={`${label} on Hyperliquid's explorer (opens in a new tab)`}
      className={`${LINK} ${className}`}
    >
      {label}
      <ExternalIcon />
    </a>
  );
}

/** A plain-language note in the warning colour: something isn't as it should be, and what's happening about it. */
export function Banner({ tone = "warn", children }: { tone?: "warn" | "down" | "muted"; children: ReactNode }) {
  const tones = {
    warn: "border-warn/30 bg-warn/5 text-warn",
    down: "border-down/30 bg-down/5 text-down",
    muted: "border-line-strong bg-raised text-muted",
  };
  return <div className={`rounded-[3px] border px-3 py-2 text-ui leading-relaxed ${tones[tone]}`}>{children}</div>;
}
