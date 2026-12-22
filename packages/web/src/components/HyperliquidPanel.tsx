import type { HyperliquidPanel as Position } from "@seiz3/shared";
import { price } from "@/lib/format";
import { ExternalIcon } from "./icons";
import { KV, Label, Panel, Tag } from "./ui";

export function HyperliquidPanel({ data, className = "" }: { data: Position | null; className?: string }) {
  if (!data) {
    return (
      <Panel title="HyperCore position" meta={<Tag tone="warn">stale</Tag>} className={className}>
        <p className="text-ui text-warn">
          Hyperliquid data is stale: no recent reading of the hedge account. It shows again as soon as the API reaches
          Hyperliquid.
        </p>
      </Panel>
    );
  }
  const side = data.size === 0 ? null : data.size < 0 ? "short" : "long";
  return (
    <Panel
      title={`HyperCore · ${data.coin}`}
      meta={
        data.explorerUrl ? (
          <a
            href={data.explorerUrl}
            target="_blank"
            rel="noreferrer"
            className="inline-flex items-center gap-1 hover:text-foreground"
          >
            Explorer <ExternalIcon />
          </a>
        ) : (
          <span>local HyperCore</span>
        )
      }
      className={className}
    >
      <div className="mb-2 flex items-end justify-between border-b border-line pb-3">
        <div className="flex flex-col gap-1.5">
          <Label>Position</Label>
          <p className="font-mono text-display leading-none font-semibold">
            {side === null ? <span className="text-muted">flat</span> : `${Math.abs(data.size)} NVDA`}
          </p>
        </div>
        {/* the side is a fact, not an alarm: a short here is the vault's hedge doing its job */}
        {side && <Tag tone="core">{side}</Tag>}
      </div>
      <KV
        rows={[
          ["Entry", data.entryPx === null ? "–" : price(data.entryPx)],
          ["Oracle", price(data.oraclePx)],
          ["Mark", price(data.markPx)],
          [
            "Unrealized PnL",
            <span key="pnl" className={data.unrealizedPnl >= 0 ? "text-up" : "text-down"}>
              {data.unrealizedPnl > 0 ? "+" : ""}
              {price(data.unrealizedPnl)}
            </span>,
          ],
          ["Margin used", price(data.marginUsed)],
          ["Account value", price(data.accountValue)],
        ]}
      />
    </Panel>
  );
}
