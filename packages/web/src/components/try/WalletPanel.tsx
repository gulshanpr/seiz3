"use client";

import { useState, type ReactNode } from "react";
import { API_URL } from "@/lib/api";
import { dep, EVM_NAME, evmTxUrl, GAS } from "@/lib/chain";
import { until } from "@/lib/format";
import { useNow } from "@/lib/now";
import type { Me } from "@/lib/me";
import { useWallet } from "@/lib/wallet";
import { ArrowRightIcon, ExternalIcon } from "../icons";
import { CopyButton } from "../interactive";
import { Label, Tag } from "../ui";
import { DUST, type StepKey } from "./journey";
import { Card, Rows, fmt } from "./ui";

type FaucetReply = { hash?: string; error?: string; retryAt?: number };

/** What went wrong with a drip, in words, and what to do about it (the API's 400 / 429 / 503). */
function faucetError(status: number, body: FaucetReply): string {
  if (status === 429) {
    const why = body.error ? body.error.charAt(0).toUpperCase() + body.error.slice(1) : "The faucet only drips so often";
    return `${why}. Try again ${body.retryAt ? until(body.retryAt * 1000, Date.now()) : "later"}.`;
  }
  if (status === 400) return "That isn't a wallet address the faucet can send to. Reconnect your wallet and try again.";
  if (body.error?.includes("not configured")) return "The faucet isn't running on this server right now.";
  return "The faucet couldn't send the tokens. Try again in a minute.";
}

/** The faucet: the API's operator key sends the drip, so a brand-new wallet with no gas can start. */
export function useFaucet(me: Me | undefined) {
  const { address } = useWallet();
  const [status, setStatus] = useState<{ text: string; hash?: string; error?: boolean } | null>(null);
  const [busy, setBusy] = useState(false);
  const waitUntil = me && me.nextDripAt > Number(me.now) ? me.nextDripAt : 0;

  async function drip() {
    setBusy(true);
    setStatus({ text: "Sending…" });
    try {
      const res = await fetch(`${API_URL}/faucet`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ address }),
      });
      const body = (await res.json().catch(() => ({}))) as FaucetReply;
      setStatus(
        res.ok
          ? { text: "Sent. Tokens show up in a few seconds.", hash: body.hash }
          : { text: faucetError(res.status, body), error: true },
      );
    } catch {
      setStatus({ text: "Couldn't reach the faucet. Check your connection and try again.", error: true });
    } finally {
      setBusy(false);
    }
  }

  return { deployed: dep.faucet !== undefined, waitUntil, busy, status, drip, disabled: address === null || busy || waitUntil > 0 };
}

export function FaucetStatus({ status }: { status: ReturnType<typeof useFaucet>["status"] }) {
  if (status === null) return null;
  return (
    <p role="status" className={`text-ui ${status.error ? "text-down" : "text-muted"}`}>
      {status.text}{" "}
      {status.hash && (
        <a
          className="inline-flex items-center gap-1 text-faint underline hover:text-foreground"
          href={evmTxUrl(status.hash)}
          target="_blank"
          rel="noreferrer"
        >
          View transaction <ExternalIcon />
        </a>
      )}
    </p>
  );
}

/** Everything this wallet holds, in one place: balances, then what it has in each market. */
export function WalletPanel({ me, step }: { me: Me | undefined; step: StepKey }) {
  const { address, onChain } = useWallet();
  const faucet = useFaucet(me);
  const now = useNow();
  if (address === null) return null;

  const positions: [string, ReactNode][] = [];
  if (me) {
    const p = me.position;
    if (p.collateral > 0n) positions.push(["Collateral · Morpho", `${fmt(p.collateral, 18)} NVDAx`]);
    if (p.debt >= DUST) positions.push(["Loan · Morpho", `${fmt(p.debt, 6, 4)} USDC`]);
    if (me.lend.shares > 0n) positions.push(["Lent · Morpho", `${fmt(me.lend.value, 6, 2)} USDC`]);
    if (me.vault.shares > 0n) positions.push(["Vault LP", `${fmt(me.vault.value, 6, 2)} USDC`]);
    if (me.vault.queued > 0n) positions.push(["Vault withdrawal queued", `${fmt(me.vault.queuedValue, 6, 2)} USDC`]);
  }

  return (
    <Card title="Your wallet" meta={onChain ? <Tag tone="up">{EVM_NAME}</Tag> : <Tag tone="warn">wrong chain</Tag>}>
      <div className="-my-1 flex items-center gap-1">
        <p className="min-w-0 truncate font-mono text-ui text-muted" title={address}>
          {address}
        </p>
        <CopyButton value={address} label="Copy address" />
      </div>
      {me && (
        <Rows
          rows={[
            [
              `${GAS} (gas)`,
              <span key="gas" className={me.hype === 0n ? "text-warn" : ""}>
                {fmt(me.hype, 18, 5)}
              </span>,
            ],
            ["USDC", fmt(me.usdc, 6, 2)],
            ["NVDAx", fmt(me.nvdax, 18)],
          ]}
        />
      )}
      {positions.length > 0 && (
        <div className="flex flex-col gap-1 border-t border-line pt-3">
          <Label>In the markets</Label>
          <Rows rows={positions} />
        </div>
      )}
      {/* the faucet is its own step at the start; after that, a quiet top-up */}
      {faucet.deployed && step !== "faucet" && step !== "connect" && (
        <div className="flex flex-col gap-1.5 border-t border-line pt-3">
          <button
            type="button"
            onClick={() => void faucet.drip()}
            disabled={faucet.disabled}
            title={faucet.waitUntil ? new Date(faucet.waitUntil * 1000).toLocaleString() : undefined}
            className="inline-flex min-h-8 items-center gap-1.5 self-start text-ui text-brand hover:underline disabled:cursor-not-allowed disabled:text-muted disabled:no-underline"
          >
            {faucet.waitUntil ? (
              `Faucet: next drip ${now === null ? "later" : until(faucet.waitUntil * 1000, now)}`
            ) : (
              <>
                Need more? Get test tokens <ArrowRightIcon />
              </>
            )}
          </button>
          <FaucetStatus status={faucet.status} />
        </div>
      )}
    </Card>
  );
}
