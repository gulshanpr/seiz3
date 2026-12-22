"use client";

import type { VaultSnapshot } from "@seiz3/shared";
import { Line, LineChart, ReferenceLine, ResponsiveContainer, YAxis } from "recharts";
import { useHistory } from "@/lib/api";
import { coreSize, nvdax, usd } from "@/lib/format";
import { Hint } from "./interactive";
import { KV, Label, Panel, Tag, type Tone } from "./ui";

const STATE: Record<VaultSnapshot["hedgeState"], { text: string; tag: string; tone: Tone }> = {
  Idle: { text: "hedged: no order waiting on HyperCore", tag: "hedged", tone: "up" },
  Pending: { text: "order sent to HyperCore, waiting for it to be confirmed", tag: "pending", tone: "warn" },
  Retrying: { text: "resending the order to HyperCore", tag: "retrying", tone: "warn" },
  Paused: { text: "paused", tag: "paused", tone: "down" },
};

const TONE_TEXT: Record<Tone, string> = {
  up: "text-up",
  down: "text-down",
  warn: "text-warn",
  brand: "text-brand",
  evm: "text-evm",
  core: "text-core",
  muted: "text-muted",
};

function Bar({ label, value, max, tone }: { label: string; value: number; max: number; tone: string }) {
  return (
    <div className="grid grid-cols-[9.5rem_1fr_4.5rem] items-center gap-3">
      <span className="text-ui text-muted">{label}</span>
      <div className="h-1.5 rounded-full bg-line-strong">
        <div className={`h-1.5 rounded-full ${tone}`} style={{ width: `${max === 0 ? 0 : (100 * value) / max}%` }} />
      </div>
      <span className="text-right font-mono text-ui">{value.toFixed(3)}</span>
    </div>
  );
}

/** How much time the chart covers, in words ("last 42 min"), from its first and last points. */
function span(history: { t: number }[]): string | null {
  if (history.length < 2) return null;
  const ms = (t: number) => (t < 1e12 ? t * 1000 : t); // seconds or milliseconds
  const min = Math.round((ms(history.at(-1)!.t) - ms(history[0].t)) / 60_000);
  if (min < 1) return "last minute";
  if (min < 120) return `last ${min} min`;
  return `last ${Math.round(min / 60)} h`;
}

/** Hero number: hedge ratio. Should dip to 0% after the click, then snap to 100% when syncHedge lands. */
export function HedgeStrip({
  vault,
  coreShort,
  className = "",
}: {
  vault: VaultSnapshot;
  coreShort: number | null;
  className?: string;
}) {
  const { data: history = [] } = useHistory();
  const pct = Math.round(vault.hedgeRatio * 100);
  const state = vault.paused ? STATE.Paused : STATE[vault.hedgeState];
  const held = nvdax(vault.inventory);
  const confirmed = Math.abs(coreSize(vault.confirmedShort, vault.szDecimals));
  const live = Math.abs(coreShort ?? 0);
  const max = Math.max(held, confirmed, live);
  const covers = span(history);

  return (
    <Panel
      title="Vault · hedge"
      meta={<Tag tone={state.tone}>{state.tag}</Tag>}
      className={className}
      bodyClassName="grid md:grid-cols-[13rem_1fr_16rem] md:divide-x divide-line"
    >
      <div className="flex flex-col justify-center gap-3 p-4">
        <span className="flex items-center gap-1.5">
          <Label>Hedge ratio</Label>
          <Hint>
            How much of the stock the vault holds is covered by its short on HyperCore. At 100% a fall in NVDA&apos;s
            price costs the vault nothing: what the stock loses, the short gains. It dips while a new short is on its
            way, and returns to 100% once HyperCore confirms it.
          </Hint>
        </span>
        <p className={`font-mono text-hero font-semibold tracking-tight ${TONE_TEXT[state.tone]}`}>
          {pct}
          <span className="text-figure">%</span>
        </p>
        <p className="text-ui leading-snug text-muted">{state.text}</p>
      </div>
      <div className="flex flex-col justify-center gap-2.5 border-t border-line p-4 md:border-t-0">
        <Bar label="Stock held · NVDAx" value={held} max={max} tone="bg-evm" />
        <Bar label="Short, confirmed" value={confirmed} max={max} tone="bg-up" />
        <Bar label="Short on HyperCore now" value={live} max={max} tone="bg-core" />
        <div className="mt-1 flex items-center justify-between">
          <Label>Hedge ratio over time{covers ? ` · ${covers}` : ""}</Label>
          {covers && (
            <span className="flex items-center gap-1.5 text-meta text-faint">
              <span className="w-3 border-t border-dashed border-faint" aria-hidden /> 100%
            </span>
          )}
        </div>
        {covers ? (
          <div className="h-16" role="img" aria-label={`Hedge ratio over time, ${covers}; now ${pct}%`}>
            <ResponsiveContainer>
              <LineChart data={history} margin={{ top: 4, right: 0, bottom: 4, left: 0 }}>
                <YAxis hide domain={[0, 1.4]} />
                <ReferenceLine y={1} stroke="#73828b" strokeDasharray="3 3" />
                <Line type="stepAfter" dataKey="hedgeRatio" dot={false} stroke="#2ebd85" strokeWidth={1.5} isAnimationActive={false} />
              </LineChart>
            </ResponsiveContainer>
          </div>
        ) : (
          // fewer than two readings can't draw a line: say so, instead of an empty box
          <p className="grid h-16 place-items-center rounded-[3px] border border-dashed border-line-strong px-3 text-center text-ui text-faint">
            The line starts after the next few readings.
          </p>
        )}
      </div>
      <div className="flex flex-col gap-4 border-t border-line p-4 md:border-t-0">
        <div className="flex flex-col gap-1.5">
          <Label>LP share price</Label>
          <p className="font-mono text-figure font-semibold">{vault.sharePrice.toFixed(4)}</p>
          <p className="text-meta text-muted">bought at a discount, marked at HyperCore&apos;s price</p>
        </div>
        <KV
          rows={[
            ["TVL", usd(vault.totalAssets)],
            ["HyperCore margin", usd(vault.marginFloat)],
          ]}
        />
      </div>
    </Panel>
  );
}
