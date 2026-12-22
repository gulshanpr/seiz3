"use client";

import { useEffect, useId, useRef, useState, type ReactNode } from "react";
import { CheckIcon, CopyIcon, InfoIcon } from "./icons";

/**
 * An explanation behind a small (i) button: opens on click, tap or Enter, closes on Escape or a click elsewhere.
 * A native popover sits in the top layer, so a scrolling or clipped container (the status bar) can't cut it off;
 * it's placed under its button when it opens, and closes on scroll rather than drifting away from it.
 */
export function Hint({ children, label = "What does this mean?" }: { children: ReactNode; label?: string }) {
  const id = useId();
  const button = useRef<HTMLButtonElement>(null);
  // a span, so a hint can sit inside a sentence (<p>) without breaking the HTML. No display class on it: the browser
  // hides a closed popover with `display: none`, and any display utility would override that and keep it open
  const pop = useRef<HTMLSpanElement>(null);

  useEffect(() => {
    const p = pop.current;
    if (!p) return;
    const close = () => p.hidePopover();
    const place = (e: Event) => {
      if ((e as ToggleEvent).newState !== "open") {
        window.removeEventListener("scroll", close, true);
        return;
      }
      const b = button.current;
      if (!b) return;
      const r = b.getBoundingClientRect();
      const width = Math.min(300, window.innerWidth - 16);
      p.style.width = `${width}px`;
      p.style.left = `${Math.max(8, Math.min(r.left + r.width / 2 - width / 2, window.innerWidth - width - 8))}px`;
      p.style.top = `${r.bottom + 6}px`;
      window.addEventListener("scroll", close, true);
    };
    p.addEventListener("beforetoggle", place);
    return () => {
      p.removeEventListener("beforetoggle", place);
      window.removeEventListener("scroll", close, true);
    };
  }, []);

  return (
    <>
      <button
        ref={button}
        type="button"
        popoverTarget={id}
        aria-label={label}
        className="relative inline-grid size-4 shrink-0 place-items-center rounded-full align-middle text-faint normal-case before:absolute before:-inset-2 hover:text-foreground"
      >
        <InfoIcon className="size-3.5" />
      </button>
      <span
        ref={pop}
        id={id}
        popover="auto"
        className="inset-auto m-0 rounded-[3px] border border-line-strong bg-raised px-3 py-2.5 text-left font-sans text-ui leading-relaxed font-normal tracking-normal text-foreground normal-case shadow-2xl shadow-black/60"
      >
        {children}
      </span>
    </>
  );
}

/** Copies a value (an address, a hash) and says so for a moment. */
export function CopyButton({ value, label = "Copy" }: { value: string; label?: string }) {
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const t = setTimeout(() => setCopied(false), 1500);
    return () => clearTimeout(t);
  }, [copied]);
  return (
    <button
      type="button"
      onClick={() => void navigator.clipboard?.writeText(value).then(() => setCopied(true))}
      aria-label={copied ? "Copied" : label}
      title={copied ? "Copied" : label}
      className={`relative inline-grid size-6 shrink-0 place-items-center rounded-[3px] align-middle hover:bg-raised ${
        copied ? "text-up" : "text-faint hover:text-foreground"
      }`}
    >
      {copied ? <CheckIcon className="size-3.5" /> : <CopyIcon className="size-3.5" />}
      <span className="sr-only" aria-live="polite">
        {copied ? "Copied" : ""}
      </span>
    </button>
  );
}
