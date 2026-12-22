"use client";

import { createContext, useContext, useEffect, useState, type ReactNode } from "react";
import { formatUnits, parseUnits } from "viem";
import { evmTxUrl } from "@/lib/chain";
import { useWallet } from "@/lib/wallet";
import { shortHash } from "@/lib/format";
import { CloseIcon, ExternalIcon } from "../icons";
import { KV, Panel } from "../ui";

const BareContext = createContext(false);

/** Cards inside render as plain content, without their own panel and header (the "Other roles" list frames them). */
export function Bare({ children }: { children: ReactNode }) {
  return <BareContext value={true}>{children}</BareContext>;
}

export function Card({ title, meta, hint, children }: { title: ReactNode; meta?: ReactNode; hint?: string; children?: ReactNode }) {
  const bare = useContext(BareContext);
  if (bare) {
    return (
      <div className="flex flex-col gap-3">
        {hint && <p className="text-ui leading-relaxed text-muted">{hint}</p>}
        {children}
      </div>
    );
  }
  return (
    <Panel title={title} meta={meta} bodyClassName="flex flex-col gap-3 p-3">
      {hint && <p className="text-ui leading-relaxed text-muted">{hint}</p>}
      {children}
    </Panel>
  );
}

export function Rows({ rows }: { rows: [string, ReactNode][] }) {
  return <KV rows={rows} />;
}

/** A form section's heading: step number and name on the left, context (a balance, a limit) on the right. */
export function Section({ step, title, aside }: { step?: string; title: string; aside?: ReactNode }) {
  return (
    <div className="flex items-baseline gap-2">
      {step && <span className="font-mono text-meta text-brand">{step}</span>}
      <span className="font-mono text-meta uppercase tracking-[0.08em] text-foreground">{title}</span>
      {aside && <span className="ml-auto text-meta text-faint">{aside}</span>}
    </div>
  );
}

/** A token amount: the text the person typed, parsed to base units (null while it isn't a number). */
export function useAmount(decimals: number) {
  const [text, setText] = useState("");
  let value: bigint | null = null;
  try {
    value = text.trim() === "" ? null : parseUnits(text.trim(), decimals);
  } catch {
    value = null;
  }
  return { text, setText, value, decimals, setValue: (v: bigint) => setText(formatUnits(v, decimals)) };
}

/** Whether the typed amount is more than `max` (a balance, a limit): the action stays off and the field says why. */
export const exceeds = (amount: ReturnType<typeof useAmount>, max: bigint) => amount.value !== null && amount.value > max;

export function AmountInput({
  amount,
  unit,
  max,
  label,
}: {
  amount: ReturnType<typeof useAmount>;
  unit: string;
  /** The most this field may hold; `over` is what to say past it (default: more than your balance). */
  max?: { value: bigint; label?: string; over?: string };
  /** What the field is for, for screen readers (the visible context sits around it). */
  label?: string;
}) {
  const over = max !== undefined && exceeds(amount, max.value);
  const invalid = amount.text.trim() !== "" && amount.value === null;
  const message = invalid
    ? "Enter a number, like 12.5"
    : over
      ? (max.over ?? `More than your balance of ${fmt(max.value, amount.decimals)} ${unit}`)
      : null;
  return (
    <div className="flex flex-col gap-1.5">
      <div
        className={`flex h-11 items-center gap-2 rounded-[3px] border bg-well pr-1.5 pl-3 ${
          message ? "border-down focus-within:border-down" : "border-field focus-within:border-brand"
        }`}
      >
        <input
          inputMode="decimal"
          placeholder="0.00"
          aria-label={label ?? `Amount in ${unit}`}
          aria-invalid={message !== null}
          value={amount.text}
          onChange={(e) => amount.setText(e.target.value)}
          className="min-w-0 flex-1 bg-transparent font-mono text-body outline-none placeholder:text-faint"
        />
        <span className="font-mono text-meta text-muted">{unit}</span>
        {max && (
          <button
            type="button"
            onClick={() => amount.setValue(max.value > 0n ? max.value : 0n)}
            className="h-8 rounded-[2px] px-2.5 font-mono text-micro font-semibold uppercase text-brand hover:bg-brand/10"
          >
            {max.label ?? "Max"}
          </button>
        )}
      </div>
      {message && (
        <p role="alert" className="text-meta text-down">
          {message}
        </p>
      )}
    </div>
  );
}

const ACTION_TONES = {
  primary: "bg-brand text-black hover:bg-brand/90",
  plain: "border border-line-strong text-foreground hover:bg-raised",
  up: "bg-up text-black hover:bg-up/90",
  // black on the red: white only reaches 3.5:1 on it
  down: "bg-down text-black hover:bg-down/90",
} as const;

export function Action({
  label,
  onClick,
  disabled,
  tone = "primary",
  className = "",
}: {
  label: string;
  onClick: () => void | Promise<unknown>;
  disabled?: boolean;
  tone?: keyof typeof ACTION_TONES;
  className?: string;
}) {
  const { tx } = useWallet();
  const busy = tx?.status === "signing" || tx?.status === "pending";
  return (
    <button
      type="button"
      disabled={disabled || busy}
      onClick={() => void onClick()}
      className={`h-10 rounded-[3px] px-4 text-body font-semibold disabled:cursor-not-allowed disabled:border-transparent disabled:bg-raised disabled:text-faint ${ACTION_TONES[tone]} ${className}`}
    >
      {label}
    </button>
  );
}

/** A small explanation set apart from the form. */
export function Note({ children }: { children: ReactNode }) {
  return <p className="rounded-[3px] bg-well px-3 py-2.5 text-ui leading-relaxed text-muted">{children}</p>;
}

/** How long a finished transaction's toast stays up before it gets out of the way. */
const DONE_MS = 8_000;

/** The latest transaction from this page, as a toast in the corner: announced, closable, and gone soon after it lands. */
export function TxStatus() {
  const { tx } = useWallet();
  const key = tx === null ? null : `${tx.hash ?? tx.label}:${tx.status}`;
  const [hidden, setHidden] = useState<string | null>(null);
  useEffect(() => {
    if (tx?.status !== "done" || key === null) return;
    const t = setTimeout(() => setHidden(key), DONE_MS);
    return () => clearTimeout(t);
  }, [tx?.status, key]);

  if (tx === null || hidden === key) return null;
  const { text, dot, tone } = {
    signing: { text: "Confirm it in your wallet…", dot: "bg-warn animate-pulse-dot", tone: "text-muted" },
    pending: { text: "Sent. Waiting for it to be included in a block…", dot: "bg-warn animate-pulse-dot", tone: "text-muted" },
    done: { text: "Confirmed.", dot: "bg-up", tone: "text-up" },
    failed: { text: tx.error ?? "It didn't go through.", dot: "bg-down", tone: "text-down" },
  }[tx.status];
  return (
    <div
      role="status"
      aria-live="polite"
      className="fixed right-4 bottom-4 z-40 w-[min(380px,calc(100vw-2rem))] rounded-[3px] border border-line-strong bg-raised shadow-2xl shadow-black/60"
    >
      <div className="flex items-center gap-2 py-1.5 pr-1.5 pl-3">
        <span className={`size-1.5 shrink-0 rounded-full ${dot}`} aria-hidden />
        <span className="min-w-0 truncate text-ui font-medium">{tx.label}</span>
        {tx.hash && (
          <a
            className="ml-auto inline-flex shrink-0 items-center gap-1 font-mono text-meta text-faint hover:text-foreground"
            href={evmTxUrl(tx.hash)}
            target="_blank"
            rel="noreferrer"
          >
            {shortHash(tx.hash)} <ExternalIcon />
          </a>
        )}
        {(tx.status === "done" || tx.status === "failed") && (
          <button
            type="button"
            onClick={() => setHidden(key)}
            aria-label="Dismiss"
            className={`grid size-8 shrink-0 place-items-center rounded-[3px] text-faint hover:bg-panel hover:text-foreground ${tx.hash ? "" : "ml-auto"}`}
          >
            <CloseIcon className="size-3.5" />
          </button>
        )}
      </div>
      <p className={`border-t border-line px-3 py-2 text-ui break-words ${tone}`}>{text}</p>
    </div>
  );
}

export const fmt = (v: bigint, decimals: number, digits = 4) =>
  Number(formatUnits(v, decimals)).toLocaleString("en-US", { maximumFractionDigits: digits });
