import type { Operation } from "@seiz3/shared";
import { LANES, OperationCard, SoldToTag } from "./OperationCard";
import { Panel } from "./ui";

const SHOWN = 12;

/** Every liquidation and unwind, newest first; LIQ-0 (stock from before the feed) last while any of it is held. */
export function Operations({
  operations,
  szDecimals,
  className = "",
}: {
  operations: Operation[];
  szDecimals: number;
  className?: string;
}) {
  const zero = operations.find((o) => o.id === "LIQ-0" && BigInt(o.held) > 0n);
  const latest = operations.filter((o) => o.id !== "LIQ-0").slice(-SHOWN).reverse();
  return (
    <Panel
      title="Liquidations & unwinds"
      meta={<span>newest {latest.length}</span>}
      className={className}
      bodyClassName="flex flex-col"
    >
      {/* one legend line: the lanes each operation runs through (the Base tx, the HyperCore orders that hedged it, the
          sync that confirmed it, whose stock was sold), then the two places an unwind's stock can go */}
      <div className="flex flex-wrap items-center gap-x-4 gap-y-1.5 border-b border-line px-3 py-2 text-meta text-muted">
        {LANES.map((l) => (
          <span key={l.lane}>
            <span className={`font-mono text-micro font-semibold ${l.tone}`}>{l.lane}</span> {l.text}
          </span>
        ))}
        <span className="inline-flex items-center gap-1.5">
          <SoldToTag to="buyer" /> or <SoldToTag to="pool" />
        </span>
      </div>
      {latest.length === 0 && !zero && (
        <p className="px-3 py-6 text-center text-ui text-muted">
          No liquidations yet. When a Market C loan goes past its limit, the vault&apos;s liquidation and everything that
          follows it show up here.
        </p>
      )}
      <div className="flex flex-col divide-y divide-line overflow-y-auto lg:max-h-[620px]">
        {latest.map((op) => (
          <OperationCard key={op.id} op={op} szDecimals={szDecimals} />
        ))}
        {zero && <OperationCard op={zero} szDecimals={szDecimals} />}
      </div>
    </Panel>
  );
}
