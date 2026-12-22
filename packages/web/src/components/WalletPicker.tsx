"use client";

import { useEffect, useRef } from "react";
import { useWallet } from "@/lib/wallet";
import { CloseIcon } from "./icons";

/** Lists every installed wallet so the person picks one, instead of the page using whichever won `window.ethereum`. */
export function WalletPicker() {
  const { picker } = useWallet();
  const { open, close } = picker;
  const dialog = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!open) return;
    // keyboard focus moves into the dialog, and goes back to whatever opened it when it closes
    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    dialog.current?.querySelector<HTMLElement>("ul button, button")?.focus();
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") close();
    };
    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("keydown", onKey);
      opener?.focus();
    };
  }, [open, close]);

  if (!open) return null;
  return (
    <div
      className="fixed inset-0 z-50 grid place-items-center bg-black/60 px-4"
      onClick={(e) => {
        if (e.target === e.currentTarget) close();
      }}
    >
      <div
        ref={dialog}
        role="dialog"
        aria-modal="true"
        aria-label="Choose a wallet"
        className="w-full max-w-[360px] rounded-[3px] border border-line-strong bg-panel font-sans normal-case shadow-2xl shadow-black/60"
      >
        <header className="flex h-10 items-center border-b border-line px-3">
          <span className="font-mono text-meta uppercase tracking-[0.08em] text-muted">Choose a wallet</span>
          <button
            type="button"
            onClick={close}
            aria-label="Close"
            className="ml-auto grid size-8 place-items-center rounded-[3px] text-muted hover:bg-raised hover:text-foreground"
          >
            <CloseIcon className="size-3.5" />
          </button>
        </header>
        {picker.wallets.length === 0 ? (
          <p className="p-4 text-ui leading-relaxed text-muted">No wallet found. Install MetaMask or Rabby, then reload this page.</p>
        ) : (
          <ul className="flex flex-col gap-1 p-2">
            {picker.wallets.map((w) => {
              const isCurrent = picker.current === w.info.rdns;
              const isPending = picker.pending === w.info.rdns;
              return (
                <li key={w.info.rdns}>
                  <button
                    type="button"
                    onClick={() => picker.pick(w)}
                    disabled={picker.pending !== null}
                    className="flex h-11 w-full items-center gap-3 rounded-[3px] px-2 text-left text-body hover:bg-raised disabled:cursor-wait disabled:opacity-60"
                  >
                    {w.info.icon ? (
                      // eslint-disable-next-line @next/next/no-img-element -- wallets hand us a data: URI
                      <img src={w.info.icon} alt="" className="size-7 rounded-[3px]" />
                    ) : (
                      <span className="size-7 rounded-[3px] bg-raised" />
                    )}
                    <span className="flex-1 truncate">{w.info.name}</span>
                    {isPending ? (
                      <span className="text-meta text-muted">Check your wallet…</span>
                    ) : isCurrent ? (
                      <span className="text-meta text-up">Connected</span>
                    ) : null}
                  </button>
                </li>
              );
            })}
          </ul>
        )}
        {picker.error && (
          <p className="mx-2 mb-2 rounded-[3px] border border-warn/30 bg-warn/5 px-3 py-2 text-ui text-warn">
            {picker.error}
          </p>
        )}
      </div>
    </div>
  );
}
