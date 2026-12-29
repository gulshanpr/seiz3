import type { PublicClient, WalletClient } from "viem";
import type { PrivateKeyAccount } from "viem/accounts";
import { seiz3VaultRemoteAbi, iMorphoAbi } from "@seiz3/shared/abis";

import { PAUSE_HEDGE, PAUSE_MARGIN, guards } from "./riskCalc.js";
import { describeError, revertOf } from "./riskEngine.js";
import type { SingleNonceManager } from "./clients.js";
import type { Action, Config, VaultState } from "./types.js";

/**
 * `simulation-reverted` and `overtaken` are the vault's own checks saying no, before or after sending. Anyone may call
 * syncHedge, liquidate and unwindStep or buy from the hook, so another transaction can always get in first: that is
 * no fault of the keeper's, and the breaker must not count it, or a few cheap purchases would stop the keeper.
 */
export type ExecuteResult =
  | { readonly status: "skipped"; readonly reason: string }
  | { readonly status: "simulation-reverted"; readonly reason: string }
  | { readonly status: "estimate-failed"; readonly reason: string }
  | { readonly status: "dry-run"; readonly gas: bigint }
  | { readonly status: "send-failed"; readonly reason: string }
  | { readonly status: "receipt-timeout"; readonly hash: `0x${string}` }
  | { readonly status: "overtaken"; readonly hash: `0x${string}`; readonly reason: string }
  | { readonly status: "reverted"; readonly hash: `0x${string}`; readonly reason: string }
  | {
      readonly status: "sent";
      readonly hash: `0x${string}`;
      readonly gas: bigint;
      readonly blockNumber: bigint;
    };

export interface ExecuteParams {
  readonly publicClient: PublicClient;
  readonly walletClient: WalletClient;
  readonly account: PrivateKeyAccount;
  readonly nonces: SingleNonceManager;
  readonly cfg: Config;
  readonly action: Action;
  readonly state: VaultState;
  readonly now: bigint;
}

export async function executeAction(params: ExecuteParams): Promise<ExecuteResult> {
  const { publicClient, walletClient, account, nonces, cfg, action, state, now } = params;

  const guard = guards(action, state, now);
  if (!guard.ok) return { status: "skipped", reason: guard.reason };

  let simulation;
  try {
    simulation = await simulate(action, publicClient, cfg, account);
  } catch (error) {
    return { status: "simulation-reverted", reason: describeError(error) };
  }

  let estimated: bigint;
  try {
    // the simulation's request carries only its function's ABI, which can't name the vault's errors
    const request = { ...simulation.request, abi: seiz3VaultRemoteAbi };
    estimated = await publicClient.estimateContractGas(request as never);
  } catch (error) {
    const status = refusedByVault(error) ? "simulation-reverted" : "estimate-failed";
    return { status, reason: describeError(error) };
  }

  const withMargin = (estimated * (10_000n + cfg.gasLimitMarginBps)) / 10_000n;
  const gas = withMargin > cfg.gasLimitCap ? cfg.gasLimitCap : withMargin;

  if (cfg.dryRun) return { status: "dry-run", gas };

  const nonce = await nonces.consume(publicClient, account.address);
  let hash: `0x${string}`;
  try {
    hash = await walletClient.writeContract({
      ...(simulation.request as object),
      gas,
      nonce,
    } as never);
  } catch (error) {
    nonces.reset();
    return { status: "send-failed", reason: describeError(error) };
  }

  let receipt;
  try {
    receipt = await publicClient.waitForTransactionReceipt({ hash, timeout: cfg.txTimeoutMs });
  } catch {
    nonces.reset();
    return { status: "receipt-timeout", hash };
  }

  if (receipt.status !== "success") {
    // The vault accepted this call a moment ago. If it refuses it on the block that mined it, something got in between;
    // if it doesn't, the revert is the transaction's own (out of gas, say).
    try {
      await simulate(action, publicClient, cfg, account, receipt.blockNumber);
    } catch (error) {
      if (refusedByVault(error)) return { status: "overtaken", hash, reason: describeError(error) };
    }
    return { status: "reverted", hash, reason: "receipt status reverted" };
  }
  return { status: "sent", hash, gas, blockNumber: receipt.blockNumber };
}

/** The vault ran the call and said no: its revert data came back, which a timeout or a failing RPC never has. */
function refusedByVault(error: unknown): boolean {
  const data = revertOf(error)?.raw;
  return data !== undefined && data !== "0x";
}

/** On the latest block, or on `blockNumber`. */
async function simulate(
  action: Action,
  publicClient: PublicClient,
  cfg: Config,
  account: PrivateKeyAccount,
  blockNumber?: bigint,
) {
  const base = { address: cfg.vault, abi: seiz3VaultRemoteAbi, account, blockNumber } as const;
  switch (action.kind) {
    case "syncHedge":
      return publicClient.simulateContract({ ...base, functionName: "syncHedge" });
    case "unwindStep":
      return publicClient.simulateContract({ ...base, functionName: "unwindStep" });
    case "liquidate": {
      // The vault takes Morpho's MarketParams, not the id; Morpho maps one to the other.
      const params = await publicClient.readContract({
        address: cfg.morpho,
        abi: iMorphoAbi,
        functionName: "idToMarketParams",
        args: [action.marketId],
      });
      return publicClient.simulateContract({
        ...base,
        functionName: "liquidate",
        args: [params, action.borrower, action.seizedAssets],
      });
    }
  }
}

export interface VerifyResult {
  readonly ok: boolean;
  readonly detail: string;
}

/** Whether a mined action did its job. Other transactions can land right behind it, before `after` is read. */
export function verifyEffect(before: VaultState, after: VaultState, action: Action): VerifyResult {
  switch (action.kind) {
    case "syncHedge": {
      if (before.pendingHedge.delta === 0n) {
        // a sync sent to clear a pause; it may also have found drift and re-sent a hedge, or found no margin for it
        const unpaused = (after.pauseFlags & (PAUSE_HEDGE | PAUSE_MARGIN)) === 0n;
        const resent = after.pendingHedge.delta !== 0n;
        const refused = before.pauseFlags === 0n;
        return {
          ok: unpaused || resent || refused,
          detail: unpaused
            ? "pause cleared"
            : resent
              ? `drift found, hedge ${after.pendingHedge.delta} sent`
              : refused
                ? `no margin for the short, vault paused (flags ${after.pauseFlags})`
                : `still paused (flags ${after.pauseFlags})`,
        };
      }
      const cleared = after.pendingHedge.delta === 0n;
      const retried = after.pendingHedge.tries > before.pendingHedge.tries;
      // a buyer can take stock from the hook right behind the sync, which starts the next buy-back
      const replaced = after.pendingHedge.sentBlock > before.pendingHedge.sentBlock;
      return {
        ok: cleared || retried || replaced,
        detail: cleared
          ? "pending cleared"
          : retried
            ? `tries ${before.pendingHedge.tries} -> ${after.pendingHedge.tries}`
            : replaced
              ? `pending cleared, then hedge ${after.pendingHedge.delta} sent`
              : "pending unchanged",
      };
    }
    case "liquidate": {
      const tookInventory = after.inventory > before.inventory;
      // its own short, in flight or already confirmed, not a buy-back that was in flight before
      const sentHedge =
        after.pendingHedge.sentBlock > before.pendingHedge.sentBlock ||
        after.confirmedShort < before.confirmedShort;
      return {
        ok: tookInventory && sentHedge,
        detail: `inventory ${before.inventory} -> ${after.inventory}, pending ${after.pendingHedge.delta}`,
      };
    }
    case "unwindStep": {
      // not `inventory`: a liquidation doesn't wait for the buy-back, so it may have added stock since
      return {
        ok: after.lastUnwindAt > before.lastUnwindAt,
        detail: `inventory ${before.inventory} -> ${after.inventory}`,
      };
    }
  }
}
