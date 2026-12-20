// Runtime configuration: defaults target the local Anvil demo deployment
// (contracts/deployments/31337.json); every value can be overridden in the
// UI and is persisted to localStorage.

export interface AppConfig {
  /** JSON-RPC endpoint. Relative `/rpc` is proxied by the dev server to the
   *  local Anvil node; absolute URLs point at any other node. */
  rpcUrl: string;
  chainId: number;
  vault: `0x${string}`;
  priceFeed: `0x${string}`;
  automation: `0x${string}`;
  /** Block to start event scans from (0 = genesis; raise it on mainnet). */
  startBlock: bigint;
}

export const DEFAULT_CONFIG: AppConfig = {
  rpcUrl: "/rpc",
  chainId: 31337,
  vault: "0xa82fF9aFd8f496c3d6ac40E2a0F282E47488CFc9",
  priceFeed: "0x4A679253410272dd5232B3Ff7cF5dbB88f295319",
  automation: "0x1613beB3B2C4f22Ee086B2b38C1476A3cE7f78E8",
  startBlock: 0n,
};

const KEY = "vaultkeeper.config.v1";

export function loadConfig(): AppConfig {
  try {
    const raw = localStorage.getItem(KEY);
    if (!raw) return { ...DEFAULT_CONFIG };
    const parsed = JSON.parse(raw) as Partial<AppConfig> & { startBlock?: string };
    return {
      rpcUrl: parsed.rpcUrl ?? DEFAULT_CONFIG.rpcUrl,
      chainId: parsed.chainId ?? DEFAULT_CONFIG.chainId,
      vault: (parsed.vault ?? DEFAULT_CONFIG.vault) as `0x${string}`,
      priceFeed: (parsed.priceFeed ?? DEFAULT_CONFIG.priceFeed) as `0x${string}`,
      automation: (parsed.automation ?? DEFAULT_CONFIG.automation) as `0x${string}`,
      startBlock: BigInt(parsed.startBlock ?? "0"),
    };
  } catch {
    return { ...DEFAULT_CONFIG };
  }
}

export function saveConfig(cfg: AppConfig): void {
  localStorage.setItem(
    KEY,
    JSON.stringify({
      rpcUrl: cfg.rpcUrl,
      chainId: cfg.chainId,
      vault: cfg.vault,
      priceFeed: cfg.priceFeed,
      automation: cfg.automation,
      startBlock: cfg.startBlock.toString(),
    }),
  );
}

export function chainLabel(chainId: number): string {
  if (chainId === 1) return "Ethereum Mainnet";
  if (chainId === 11155111) return "Sepolia";
  if (chainId === 31337) return "Anvil (local)";
  return `Chain ${chainId}`;
}
