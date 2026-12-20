import { useReadContract, useAccount, usePublicClient } from "wagmi";
import { useQuery } from "@tanstack/react-query";
import { vaultAbi, erc20Abi, priceFeedAbi } from "./abi";
import type { AppConfig } from "./config";
import { parseAbiItem } from "viem";
import type { Log } from "viem";

export function useVaultRead<T>(cfg: AppConfig, functionName: string, args?: readonly unknown[]) {
  return useReadContract({
    address: cfg.vault,
    abi: vaultAbi,
    functionName: functionName as never,
    args: args as never,
    chainId: cfg.chainId,
  }) as { data: T | undefined; isLoading: boolean; error: Error | null; refetch: () => void };
}

export function useErc20Read<T>(
  cfg: AppConfig,
  token: `0x${string}` | undefined,
  functionName: string,
  args?: readonly unknown[],
) {
  return useReadContract({
    address: token,
    abi: erc20Abi,
    functionName: functionName as never,
    args: args as never,
    chainId: cfg.chainId,
    query: { enabled: !!token },
  }) as { data: T | undefined; isLoading: boolean; error: Error | null; refetch: () => void };
}

/** ERC-7540 probe: maxRequestDeposit only exists on AsyncVaultKeeper. */
export function useAsyncAvailable(cfg: AppConfig) {
  const res = useReadContract({
    address: cfg.vault,
    abi: vaultAbi,
    functionName: "maxRequestDeposit",
    chainId: cfg.chainId,
    query: { retry: false },
  });
  return { available: res.data !== undefined, isLoading: res.isLoading };
}

export function useActivity(cfg: AppConfig) {
  const client = usePublicClient({ chainId: cfg.chainId });
  return useQuery({
    queryKey: ["activity", cfg.chainId, cfg.vault, cfg.startBlock.toString()],
    enabled: !!client,
    queryFn: async () => {
      if (!client) return [];
      const fromBlock = cfg.startBlock;
      const [deps, wds, rebs, fees] = await Promise.all([
        client.getLogs({
          address: cfg.vault,
          event: parseAbiItem(
            "event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares)",
          ),
          fromBlock,
        }),
        client.getLogs({
          address: cfg.vault,
          event: parseAbiItem(
            "event Withdraw(address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares)",
          ),
          fromBlock,
        }),
        client.getLogs({
          address: cfg.vault,
          event: parseAbiItem("event Rebalanced(uint256 timestamp, uint256 totalAssets, uint256 strategiesMoved)"),
          fromBlock,
        }),
        client.getLogs({
          address: cfg.vault,
          event: parseAbiItem("event FeesCollected(address indexed recipient, uint256 amount)"),
          fromBlock,
        }),
      ]);
      type Row = { kind: string; amount?: bigint; shares?: bigint; block: bigint; tx: string; ts: bigint };
      const rows: Row[] = [];
      for (const l of deps as Log[]) {
        const e = l as unknown as { args: { assets: bigint; shares: bigint }; blockNumber: bigint | null; transactionHash: string };
        rows.push({ kind: "Deposit", amount: e.args.assets, shares: e.args.shares, block: e.blockNumber ?? 0n, tx: e.transactionHash, ts: l.blockNumber ?? 0n });
      }
      for (const l of wds as Log[]) {
        const e = l as unknown as { args: { assets: bigint; shares: bigint }; blockNumber: bigint | null; transactionHash: string };
        rows.push({ kind: "Withdraw", amount: e.args.assets, shares: e.args.shares, block: e.blockNumber ?? 0n, tx: e.transactionHash, ts: l.blockNumber ?? 0n });
      }
      for (const l of rebs as Log[]) {
        const e = l as unknown as { args: { totalAssets: bigint; strategiesMoved: bigint }; blockNumber: bigint | null; transactionHash: string };
        rows.push({ kind: "Rebalance", amount: e.args.totalAssets, block: e.blockNumber ?? 0n, tx: e.transactionHash, ts: l.blockNumber ?? 0n });
      }
      for (const l of fees as Log[]) {
        const e = l as unknown as { args: { amount: bigint }; blockNumber: bigint | null; transactionHash: string };
        rows.push({ kind: "Fees", amount: e.args.amount, block: e.blockNumber ?? 0n, tx: e.transactionHash, ts: l.blockNumber ?? 0n });
      }
      rows.sort((a, b) => (b.block === a.block ? 0 : b.block > a.block ? 1 : -1));
      return rows.slice(0, 15);
    },
  });
}

export function useAssetSymbol(token: `0x${string}` | undefined, cfg: AppConfig) {
  return useErc20Read<string>(cfg, token, "symbol");
}

export function usePrice(token: `0x${string}` | undefined, cfg: AppConfig) {
  return useReadContract({
    address: cfg.priceFeed,
    abi: priceFeedAbi,
    functionName: "getPrice",
    args: token ? [token] : undefined,
    chainId: cfg.chainId,
    query: { enabled: !!token, retry: false },
  }) as { data: [bigint, number, bigint] | undefined; error: Error | null };
}

export function useConnectedAccount() {
  const { address, isConnected } = useAccount();
  return { address, isConnected };
}
