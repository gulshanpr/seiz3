import {
  RpcRequestError,
  TimeoutError,
  createPublicClient,
  createWalletClient,
  custom,
  encodeErrorResult,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { describe, expect, it } from "vitest";
import { seiz3VaultRemoteAbi } from "@seiz3/shared/abis";

import { SingleNonceManager, makeChain } from "../../src/clients.js";
import { executeAction, type ExecuteResult } from "../../src/executor.js";
import { DUMMY_KEY, NOW, makeConfig, makeState, readyPending } from "./fixtures.js";

const HASH = `0x${"aa".repeat(32)}` as const;
const MINED_IN = "0x3e9"; // block 1001, right after the state the keeper decided on
const cfg = makeConfig({ dryRun: false });

/** What the node answers to one call: the vault accepts it, the vault reverts with an error, or no answer comes. */
type Answer = "accepted" | "SameBlock" | "TooEarly" | "no answer";

interface Script {
  readonly simulation: Answer;
  readonly estimate?: Answer;
  readonly mined?: "success" | "reverted";
  /** The same call again, on the block the transaction was mined in. */
  readonly replay?: Answer;
}

/** Sync a buy-back through a node that follows `script`, with viem's real clients in between. */
async function sync(script: Script): Promise<{ result: ExecuteResult; sent: number }> {
  let sent = 0;
  const url = "http://node";
  const reply = (answer: Answer, value: string) => {
    if (answer === "accepted") return value;
    if (answer === "no answer") throw new TimeoutError({ body: {}, url });
    const data = encodeErrorResult({ abi: seiz3VaultRemoteAbi, errorName: answer });
    const error = { code: 3, message: "execution reverted", data };
    throw new RpcRequestError({ body: {}, error, url });
  };
  const request = async ({ method, params }: { method: string; params?: unknown }) => {
    switch (method) {
      case "eth_call": {
        const [, block] = params as [unknown, string];
        return reply(block === MINED_IN ? script.replay! : script.simulation, "0x");
      }
      case "eth_estimateGas":
        return reply(script.estimate ?? "accepted", "0x186a0");
      case "eth_sendRawTransaction":
        sent += 1;
        return HASH;
      case "eth_getTransactionReceipt":
        return {
          transactionHash: HASH,
          blockNumber: MINED_IN,
          status: script.mined === "reverted" ? "0x0" : "0x1",
          logs: [],
        };
      case "eth_getBlockByNumber":
        return { number: MINED_IN, baseFeePerGas: "0x1", transactions: [] };
      case "eth_blockNumber":
        return MINED_IN;
      case "eth_chainId":
        return "0x7a69";
      case "eth_getTransactionCount":
      case "eth_maxPriorityFeePerGas":
        return "0x0";
      default:
        throw new Error(`the test node has no answer to ${method}`);
    }
  };

  const chain = makeChain(cfg);
  const transport = custom({ request }, { retryCount: 0 });
  const account = privateKeyToAccount(DUMMY_KEY);
  const result = await executeAction({
    publicClient: createPublicClient({ chain, transport, pollingInterval: 10 }),
    walletClient: createWalletClient({ account, chain, transport }),
    account,
    nonces: new SingleNonceManager(),
    cfg,
    action: { kind: "syncHedge" },
    state: makeState({ pendingHedge: readyPending({ delta: 1n }) }),
    now: NOW,
  });
  return { result, sent };
}

describe("executor: executeAction", () => {
  it("sends a call the vault accepts", async () => {
    const { result, sent } = await sync({ simulation: "accepted", mined: "success" });

    expect(result).toEqual({ status: "sent", hash: HASH, gas: 125_000n, blockNumber: 1001n });
    expect(sent).toBe(1);
  });

  it("sends nothing when the vault refuses the call", async () => {
    const { result, sent } = await sync({ simulation: "TooEarly" });

    expect(result).toMatchObject({ status: "simulation-reverted" });
    expect(result).toHaveProperty("reason", expect.stringContaining("[TooEarly]"));
    expect(sent).toBe(0);
  });

  /** Anyone may sync, then buy from the hook in the same transaction: the hedge being synced is a new one now. */
  it("treats a refusal at the gas estimate like one in the simulation", async () => {
    const { result, sent } = await sync({ simulation: "accepted", estimate: "SameBlock" });

    expect(result).toMatchObject({ status: "simulation-reverted" });
    expect(result).toHaveProperty("reason", expect.stringContaining("[SameBlock]"));
    expect(sent).toBe(0);
  });

  it("reports a gas estimate that got no answer as a failure", async () => {
    const { result, sent } = await sync({ simulation: "accepted", estimate: "no answer" });

    expect(result).toMatchObject({ status: "estimate-failed" });
    expect(sent).toBe(0);
  });

  it("reports a transaction that someone else's got in front of as overtaken", async () => {
    const { result } = await sync({
      simulation: "accepted",
      mined: "reverted",
      replay: "SameBlock",
    });

    expect(result).toMatchObject({ status: "overtaken", hash: HASH });
    expect(result).toHaveProperty("reason", expect.stringContaining("[SameBlock]"));
  });

  it.each(["accepted", "no answer"] as const)(
    "reports a revert the vault doesn't explain as a failure (replay: %s)",
    async (replay) => {
      const { result } = await sync({ simulation: "accepted", mined: "reverted", replay });

      expect(result).toMatchObject({ status: "reverted", hash: HASH });
    },
  );
});
