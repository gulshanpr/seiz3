"use client";

import { useQueryClient } from "@tanstack/react-query";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from "react";
import {
  createWalletClient,
  custom,
  numberToHex,
  type Abi,
  type Address,
  type EIP1193Provider,
  type Hex,
} from "viem";
import { chain, publicClient } from "./chain";

declare global {
  interface Window {
    ethereum?: EIP1193Provider;
  }
}

export interface TxState {
  label: string;
  status: "signing" | "pending" | "done" | "failed";
  hash?: Hex;
  error?: string;
}

/** One installed wallet, as it announces itself (EIP-6963). */
export interface WalletOption {
  info: { uuid: string; name: string; icon: string; rdns: string };
  provider: EIP1193Provider;
}

/** The wallet chooser: open when there's more than one wallet and the person has to say which. */
export interface Picker {
  open: boolean;
  wallets: WalletOption[];
  /** rdns of the wallet in use */
  current: string | null;
  /** rdns of the wallet waiting on its connect prompt */
  pending: string | null;
  error: string | null;
  pick: (wallet: WalletOption) => void;
  close: () => void;
}

interface Wallet {
  address: Address | null;
  hasWallet: boolean;
  onChain: boolean;
  /** Connects the only wallet, or opens the picker when there are several. */
  connect: () => Promise<void>;
  /** Opens the picker to use another wallet. */
  chooseWallet: () => void;
  switchChain: () => Promise<void>;
  /** Sends one contract call from the connected account and waits for it; the latest is in `tx`. */
  write: (label: string, address: Address, abi: Abi, functionName: string, args: readonly unknown[]) => Promise<boolean>;
  tx: TxState | null;
  picker: Picker;
}

type ErrorLink = {
  code?: number;
  name?: string;
  shortMessage?: string;
  message?: string;
  reason?: string;
  data?: { errorName?: string };
  cause?: unknown;
};

/** viem wraps the wallet's or the contract's own error in layers (`cause`): the useful one is often deep down. */
function causes(e: unknown): ErrorLink[] {
  const out: ErrorLink[] = [];
  for (let c = e; c !== null && typeof c === "object" && out.length < 10; c = (c as ErrorLink).cause) out.push(c as ErrorLink);
  return out;
}

/** What a wallet's refusal, or a call that would fail, means in words, and what to do next. */
export function walletError(e: unknown): string {
  const chainOf = causes(e);
  const find = (test: (x: ErrorLink) => boolean) => chainOf.find(test);
  if (find((x) => x.code === 4001 || x.name === "UserRejectedRequestError")) {
    return "You rejected it in your wallet, so nothing was sent. Try again when you're ready.";
  }
  if (find((x) => x.code === -32002)) return "Your wallet already has a request open. Open the wallet extension to answer it.";
  if (find((x) => x.name === "InsufficientFundsError")) {
    return `Not enough ${chain.nativeCurrency.symbol} in this wallet to pay for gas. Get some from the faucet, then try again.`;
  }
  const reverted = find((x) => x.name === "ContractFunctionRevertedError");
  if (reverted) {
    const why = reverted.reason ?? reverted.data?.errorName;
    return why
      ? `This would fail on-chain (${why}), so nothing was sent.`
      : "This would fail on-chain, so nothing was sent. Check the amount against your balance and try again.";
  }
  const top = chainOf[0];
  return top?.shortMessage ?? top?.message?.split("\n")[0] ?? String(e);
}

const WalletContext = createContext<Wallet | null>(null);
const noSubscribe = () => () => {};
const CHOSEN_KEY = "seiz3.wallet";

function loadChosen(): string | null {
  if (typeof window === "undefined") return null;
  try {
    return window.localStorage.getItem(CHOSEN_KEY);
  } catch {
    return null;
  }
}

/**
 * Injected wallets (MetaMask, Rabby, Uniswap, …) on Base Sepolia; no WalletConnect, no wallet library. Every installed
 * wallet is found through EIP-6963 so the person picks one, instead of whichever extension won `window.ethereum`.
 */
export function WalletProvider({ children }: { children: ReactNode }) {
  const qc = useQueryClient();
  const [address, setAddress] = useState<Address | null>(null);
  const [chainId, setChainId] = useState<number | null>(null);
  const [tx, setTx] = useState<TxState | null>(null);
  const [announced, setAnnounced] = useState<WalletOption[]>([]);
  const [chosen, setChosen] = useState<string | null>(loadChosen);
  const [picking, setPicking] = useState(false);
  const [pending, setPending] = useState<string | null>(null);
  const [pickError, setPickError] = useState<string | null>(null);
  const injected = useSyncExternalStore(noSubscribe, () => window.ethereum !== undefined, () => false);

  // every installed wallet answers this request with its name, icon and provider
  useEffect(() => {
    const onAnnounce = (event: Event) => {
      const { info, provider } = (event as CustomEvent<WalletOption>).detail;
      setAnnounced((ws) => (ws.some((w) => w.info.rdns === info.rdns) ? ws : [...ws, { info, provider }]));
    };
    window.addEventListener("eip6963:announceProvider", onAnnounce);
    window.dispatchEvent(new Event("eip6963:requestProvider"));
    return () => window.removeEventListener("eip6963:announceProvider", onAnnounce);
  }, []);

  // an older wallet that only sets window.ethereum still shows up, as the one choice
  const wallets = useMemo<WalletOption[]>(() => {
    if (announced.length > 0) return announced;
    if (!injected || !window.ethereum) return [];
    return [{ info: { uuid: "injected", name: "Browser wallet", icon: "", rdns: "injected" }, provider: window.ethereum }];
  }, [announced, injected]);

  const active = wallets.find((w) => w.info.rdns === chosen) ?? null;
  const eth = active?.provider ?? null;

  // follow the chosen wallet's account and network; only the chosen one, so another extension can't speak for it
  useEffect(() => {
    if (!eth) return;
    let live = true;
    const onAccounts = (accounts: string[]) => {
      if (live) setAddress((accounts[0] as Address | undefined) ?? null);
    };
    const onChain = (id: string) => {
      if (live) setChainId(Number(id));
    };
    void eth.request({ method: "eth_accounts" }).then(onAccounts);
    void eth.request({ method: "eth_chainId" }).then(onChain);
    eth.on("accountsChanged", onAccounts);
    eth.on("chainChanged", onChain);
    return () => {
      live = false;
      eth.removeListener("accountsChanged", onAccounts);
      eth.removeListener("chainChanged", onChain);
    };
  }, [eth]);

  /** Asks a wallet to connect this site (a no-op prompt when it already is), then uses it from now on. */
  const connectTo = useCallback(async (wallet: WalletOption) => {
    const accounts = await wallet.provider.request({ method: "eth_requestAccounts" });
    setAddress((accounts[0] as Address | undefined) ?? null);
    setChainId(Number(await wallet.provider.request({ method: "eth_chainId" })));
    setChosen(wallet.info.rdns);
    try {
      window.localStorage.setItem(CHOSEN_KEY, wallet.info.rdns);
    } catch {
      // private window: asks again next visit
    }
  }, []);

  const chooseWallet = useCallback(() => {
    setPickError(null);
    setPicking(true);
  }, []);

  const closePicker = useCallback(() => setPicking(false), []);

  const connect = useCallback(async () => {
    if (wallets.length === 1) return connectTo(wallets[0]);
    chooseWallet();
  }, [wallets, connectTo, chooseWallet]);

  const pick = useCallback(
    (wallet: WalletOption) => {
      setPickError(null);
      setPending(wallet.info.rdns);
      connectTo(wallet)
        .then(() => setPicking(false))
        .catch((e: unknown) => setPickError(walletError(e)))
        .finally(() => setPending(null));
    },
    [connectTo],
  );

  const switchChain = useCallback(async () => {
    if (!active) return connect();
    // `eth_accounts` can report an account for a site the wallet doesn't treat as connected, and such wallets refuse
    // to switch network (4100). Connecting first makes the switch below work either way.
    await connectTo(active);
    const p = active.provider;
    const id = numberToHex(chain.id);
    const add = {
      chainId: id,
      chainName: chain.name,
      nativeCurrency: chain.nativeCurrency,
      rpcUrls: [...chain.rpcUrls.default.http],
      blockExplorerUrls: chain.blockExplorers?.default
        ? [chain.blockExplorers.default.url]
        : undefined,
    };
    try {
      await p.request({ method: "wallet_switchEthereumChain", params: [{ chainId: id }] });
    } catch (error) {
      // 4902 / -32603 (MetaMask): chain unknown → add it, then switch again.
      const code = (error as { code?: number }).code;
      if (code === 4001) throw error; // user rejected; don't stack a second prompt
      await p.request({ method: "wallet_addEthereumChain", params: [add] });
      await p.request({ method: "wallet_switchEthereumChain", params: [{ chainId: id }] });
    }
    // some wallets switch without firing `chainChanged`
    setChainId(Number(await p.request({ method: "eth_chainId" })));
  }, [active, connect, connectTo]);

  const write = useCallback<Wallet["write"]>(
    async (label, to, abi, functionName, args) => {
      if (!eth || !address) return false;
      setTx({ label, status: "signing" });
      try {
        const wallet = createWalletClient({ account: address, chain, transport: custom(eth) });
        // simulate first: a revert shows its reason here instead of as a failed transaction
        const { request } = await publicClient.simulateContract({ account: address, address: to, abi, functionName, args } as never);
        const hash = await wallet.writeContract(request as never);
        setTx({ label, status: "pending", hash });
        const receipt = await publicClient.waitForTransactionReceipt({ hash });
        const ok = receipt.status === "success";
        setTx({
          label,
          status: ok ? "done" : "failed",
          hash,
          ...(ok ? {} : { error: "It reverted on-chain: nothing changed, only the gas was spent. Try again in a moment." }),
        });
        await qc.invalidateQueries({ queryKey: ["me"] });
        return ok;
      } catch (error) {
        setTx({ label, status: "failed", error: walletError(error) });
        return false;
      }
    },
    [eth, address, qc],
  );

  const picker: Picker = {
    open: picking,
    wallets,
    current: active && address ? active.info.rdns : null,
    pending,
    error: pickError,
    pick,
    close: closePicker,
  };

  return (
    <WalletContext.Provider
      value={{
        address: active ? address : null,
        hasWallet: injected || announced.length > 0,
        onChain: chainId === chain.id,
        connect,
        chooseWallet,
        switchChain,
        write,
        tx,
        picker,
      }}
    >
      {children}
    </WalletContext.Provider>
  );
}

export function useWallet(): Wallet {
  const w = useContext(WalletContext);
  if (w === null) throw new Error("useWallet outside WalletProvider");
  return w;
}
