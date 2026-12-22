"use client";

import Link from "next/link";
import { useLive, useSnapshot } from "@/lib/api";
import { CHAIN_LABEL } from "@/lib/chain";
import { shortHash } from "@/lib/format";
import { useWallet } from "@/lib/wallet";
import { WalletIcon } from "./icons";
import { NotificationBell, NotificationToasts } from "./Notifications";

const TABS = [
  { key: "dashboard", href: "/", label: "Dashboard" },
  { key: "try", href: "/try", label: "Try it" },
  { key: "how", href: "/how", label: "How it works", short: "How" },
] as const;

/** The seiz3 mark, as in public/brand/seiz3-mark.svg. */
function Mark() {
  return (
    <svg viewBox="0 0 32 32" className="size-6" aria-hidden>
      <rect width="32" height="32" rx="4" className="fill-brand" />
      <path className="fill-black" d="M7 7h8v3h-5v5H7z M25 25h-8v-3h5v-5h3z M13 13h6v6h-6z" />
    </svg>
  );
}

/** The connected wallet, or a way to connect one. */
function WalletChip() {
  const { address, hasWallet, onChain, connect, chooseWallet } = useWallet();
  if (!hasWallet) return null;
  if (address === null) {
    return (
      <button
        type="button"
        onClick={() => void connect()}
        aria-label="Connect wallet"
        className="flex h-9 items-center gap-1.5 rounded-[3px] bg-brand px-2.5 font-sans text-ui font-semibold normal-case text-black hover:bg-brand/90 sm:px-3"
      >
        <WalletIcon className="size-4 sm:hidden" />
        <span className="hidden sm:inline">Connect</span>
      </button>
    );
  }
  return (
    <button
      type="button"
      onClick={chooseWallet}
      title={onChain ? `${address}: click to change wallet` : `Wrong network: switch to ${CHAIN_LABEL} on the Try it page`}
      aria-label={`Wallet ${shortHash(address)}${onChain ? "" : `, wrong network: switch to ${CHAIN_LABEL}`}. Change wallet`}
      className="flex h-9 items-center gap-1.5 rounded-[3px] border border-line-strong px-2.5 normal-case text-muted hover:text-foreground"
    >
      <span className={`size-1.5 rounded-full ${onChain ? "bg-up" : "bg-warn"}`} />
      <WalletIcon className="size-4 sm:hidden" />
      <span className="hidden sm:inline">{shortHash(address)}</span>
    </button>
  );
}

/** The app's nav: wordmark, pages, whether the feed is live, and the connected wallet's notifications. */
export function TopBar({ active }: { active?: (typeof TABS)[number]["key"] }) {
  const live = useLive();
  const { data, isPlaceholderData } = useSnapshot();
  const status = isPlaceholderData
    ? { text: "Connecting", dot: "bg-muted animate-pulse-dot", tone: "text-muted", title: "Waiting for the first live snapshot" }
    : live.down
    ? { text: "Reconnecting", dot: "bg-warn", tone: "text-warn", title: "Reconnecting to the API" }
    : live.apiError
      ? { text: "RPC error", dot: "bg-warn", tone: "text-warn", title: live.apiError }
      : data?.freshness?.hypercore === false
        ? {
            text: "HyperCore stale",
            dot: "bg-warn",
            tone: "text-warn",
            // the gateway's snapshot is past maxStateAge: every HyperCore read reverts, so vault values read 0
            title: "The vault's view of HyperCore is out of date (the relayer isn't reporting): values may read 0",
          }
        : { text: "Live", dot: "bg-up animate-pulse-dot", tone: "text-muted", title: "Live" };

  return (
    <>
      <header className="sticky top-0 z-30 border-b border-line bg-background/90 backdrop-blur">
        <div className="mx-auto flex h-12 max-w-[1440px] items-center gap-3 px-3 sm:gap-6 sm:px-4">
          <Link href="/" aria-label="seiz3 dashboard" className="flex items-center gap-2">
            <Mark />
            <span className="hidden text-lead font-semibold tracking-tight sm:inline">seiz3</span>
          </Link>
          <nav className="flex h-full items-center">
            {TABS.map((t) => (
              <Link
                key={t.key}
                href={t.href}
                aria-current={t.key === active ? "page" : undefined}
                className={`relative flex h-full items-center px-2.5 text-body sm:px-3 ${
                  t.key === active
                    ? "text-foreground after:absolute after:inset-x-2.5 after:bottom-0 after:h-0.5 after:bg-brand sm:after:inset-x-3"
                    : "text-muted hover:text-foreground"
                }`}
              >
                {"short" in t ? (
                  <>
                    <span className="sm:hidden">{t.short}</span>
                    <span className="hidden sm:inline">{t.label}</span>
                  </>
                ) : (
                  t.label
                )}
              </Link>
            ))}
          </nav>
          <div className="ml-auto flex items-center gap-2 font-mono text-meta uppercase sm:gap-4">
            <span className={`flex items-center gap-1.5 ${status.tone}`} title={status.title}>
              <span className={`size-1.5 rounded-full ${status.dot}`} aria-hidden />
              {/* phones show only the dot; a screen reader still hears the words */}
              <span className="sr-only sm:not-sr-only">{status.text}</span>
            </span>
            {data && !isPlaceholderData && (
              <span className="hidden text-faint md:inline">
                Blk <span className="text-muted">{Number(data.blockNumber).toLocaleString("en-US")}</span>
              </span>
            )}
            <span className="hidden rounded-[2px] border border-line-strong px-2 py-0.5 text-muted lg:inline">
              {CHAIN_LABEL}
            </span>
            <NotificationBell />
            <WalletChip />
          </div>
        </div>
      </header>
      {/* outside the header: its backdrop blur would become the toasts' containing block */}
      <NotificationToasts />
    </>
  );
}
