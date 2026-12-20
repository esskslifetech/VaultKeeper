import { createConfig, http, WagmiProvider } from "wagmi";
import { defineChain } from "viem";
import { injected } from "wagmi/connectors";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { ReactNode } from "react";
import type { AppConfig } from "./config";

/** One dynamic chain built from the runtime config — the UI talks to
 *  whatever RPC/chain the operator configured (default: local Anvil). */
export function buildChain(cfg: AppConfig) {
  const name =
    cfg.chainId === 1 ? "Ethereum" : cfg.chainId === 11155111 ? "Sepolia" : `Local ${cfg.chainId}`;
  return defineChain({
    id: cfg.chainId,
    name,
    nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [cfg.rpcUrl] } },
  });
}

export function buildWagmiConfig(cfg: AppConfig) {
  const chain = buildChain(cfg);
  return createConfig({
    chains: [chain],
    connectors: [injected()],
    transports: { [chain.id]: http(cfg.rpcUrl) },
  });
}

const queryClient = new QueryClient({
  defaultOptions: { queries: { refetchInterval: 12_000, staleTime: 5_000 } },
});

export function Providers({ cfg, children }: { cfg: AppConfig; children: ReactNode }) {
  // Keyed by endpoint so switching settings remounts the wagmi config.
  const config = buildWagmiConfig(cfg);
  return (
    <WagmiProvider key={`${cfg.rpcUrl}|${cfg.chainId}`} config={config}>
      <QueryClientProvider client={queryClient}>{children}</QueryClientProvider>
    </WagmiProvider>
  );
}
