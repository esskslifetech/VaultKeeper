import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// The dev server must accept the sandbox preview host (allowedHosts: true),
// bind on 0.0.0.0 (host: true), and proxy the relative `/rpc` path to the
// local Anvil node so the browser never needs to reach localhost itself.
export default defineConfig({
  plugins: [react()],
  server: {
    host: true,
    allowedHosts: true,
    proxy: {
      "/rpc": {
        target: process.env.RPC_PROXY_TARGET || "http://127.0.0.1:8545",
        changeOrigin: true,
        rewrite: (path) => path.replace(/^\/rpc/, ""),
      },
    },
  },
});
