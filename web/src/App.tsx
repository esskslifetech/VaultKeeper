import { useEffect, useState } from "react";
import { useAccount, useConnect, useDisconnect, useChainId, useSwitchChain } from "wagmi";
import { loadConfig, saveConfig, chainLabel, type AppConfig } from "./config";
import { short } from "./format";
import { Providers } from "./wagmi";
import Dashboard from "./tabs/Dashboard";
import Trade from "./tabs/Trade";
import Requests from "./tabs/Requests";
import Strategy from "./tabs/Strategy";

type Tab = "dashboard" | "trade" | "requests" | "strategy";

const TABS: { id: Tab; label: string }[] = [
  { id: "dashboard", label: "Dashboard" },
  { id: "trade", label: "Deposit & Redeem" },
  { id: "requests", label: "Requests" },
  { id: "strategy", label: "Strategy" },
];

function SettingsModal({
  cfg,
  onSave,
  onClose,
}: {
  cfg: AppConfig;
  onSave: (c: AppConfig) => void;
  onClose: () => void;
}) {
  const [draft, setDraft] = useState({
    rpcUrl: cfg.rpcUrl,
    chainId: String(cfg.chainId),
    vault: cfg.vault,
    priceFeed: cfg.priceFeed,
    automation: cfg.automation,
    startBlock: cfg.startBlock.toString(),
  });
  const [err, setErr] = useState("");

  function apply() {
    try {
      const addr = (s: string) => {
        const t = s.trim();
        if (!/^0x[0-9a-fA-F]{40}$/.test(t)) throw new Error(`Invalid address: ${t}`);
        return t as `0x${string}`;
      };
      const chainId = Number(draft.chainId);
      if (!Number.isInteger(chainId) || chainId <= 0) throw new Error("Invalid chain id");
      const startBlock = BigInt(draft.startBlock || "0");
      onSave({
        rpcUrl: draft.rpcUrl.trim() || "/rpc",
        chainId,
        vault: addr(draft.vault),
        priceFeed: addr(draft.priceFeed),
        automation: addr(draft.automation),
        startBlock,
      });
      onClose();
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    }
  }

  const field = (label: string, key: keyof typeof draft, hint?: string) => (
    <label className="field">
      <span>{label}</span>
      <input
        value={draft[key]}
        onChange={(e) => setDraft({ ...draft, [key]: e.target.value })}
        spellCheck={false}
      />
      {hint && <small>{hint}</small>}
    </label>
  );

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div className="modal" onClick={(e) => e.stopPropagation()}>
        <div className="modal-head">
          <h2>Settings</h2>
          <button className="icon-btn" onClick={onClose} aria-label="Close">
            ✕
          </button>
        </div>
        <p className="muted">
          Point the UI at any network where VaultKeeper is deployed. Settings persist in this
          browser (localStorage).
        </p>
        {field("RPC URL", "rpcUrl", "`/rpc` proxies to the local node; use an absolute URL otherwise")}
        {field("Chain ID", "chainId")}
        {field("Vault address", "vault")}
        {field("PriceFeed address", "priceFeed")}
        {field("Automation address", "automation")}
        {field("Start block", "startBlock", "First block scanned for activity")}
        {err && <div className="error-box">{err}</div>}
        <div className="modal-actions">
          <button className="btn ghost" onClick={onClose}>
            Cancel
          </button>
          <button className="btn primary" onClick={apply}>
            Save
          </button>
        </div>
      </div>
    </div>
  );
}

function Header({
  cfg,
  onSettings,
}: {
  cfg: AppConfig;
  onSettings: () => void;
}) {
  const { address, isConnected } = useAccount();
  const { connect, connectors, isPending } = useConnect();
  const { disconnect } = useDisconnect();
  const wagmiChainId = useChainId();
  const { switchChain } = useSwitchChain();
  const wrongChain = isConnected && wagmiChainId !== cfg.chainId;

  return (
    <header className="app-header">
      <div className="brand">
        <div className="logo">VK</div>
        <div>
          <div className="brand-name">VaultKeeper</div>
          <div className="brand-sub">Tokenised equity vault console</div>
        </div>
      </div>
      <div className="header-right">
        <span className={`chip ${wrongChain ? "chip-warn" : "chip-net"}`}>
          {chainLabel(cfg.chainId)}
        </span>
        {wrongChain && (
          <button className="btn small" onClick={() => switchChain({ chainId: cfg.chainId })}>
            Switch network
          </button>
        )}
        {isConnected && address ? (
          <div className="wallet">
            <code>{short(address)}</code>
            <button className="btn ghost small" onClick={() => disconnect()}>
              Disconnect
            </button>
          </div>
        ) : (
          <button
            className="btn primary"
            disabled={isPending || connectors.length === 0}
            onClick={() => connect({ connector: connectors[0] })}
          >
            {connectors.length === 0 ? "No wallet detected" : isPending ? "Connecting…" : "Connect wallet"}
          </button>
        )}
        <button className="icon-btn" onClick={onSettings} aria-label="Settings" title="Settings">
          ⚙
        </button>
      </div>
    </header>
  );
}

export default function App() {
  const [cfg, setCfg] = useState<AppConfig>(() => loadConfig());
  const [tab, setTab] = useState<Tab>("dashboard");
  const [showSettings, setShowSettings] = useState(false);

  useEffect(() => {
    document.title = "VaultKeeper Console";
  }, []);

  function save(next: AppConfig) {
    saveConfig(next);
    setCfg(next);
  }

  return (
    <Providers cfg={cfg}>
      <div className="shell">
        <Header cfg={cfg} onSettings={() => setShowSettings(true)} />
        <nav className="tabs">
          {TABS.map((t) => (
            <button
              key={t.id}
              className={tab === t.id ? "tab active" : "tab"}
              onClick={() => setTab(t.id)}
            >
              {t.label}
            </button>
          ))}
        </nav>
        <main className="content">
          {tab === "dashboard" && <Dashboard cfg={cfg} />}
          {tab === "trade" && <Trade cfg={cfg} />}
          {tab === "requests" && <Requests cfg={cfg} />}
          {tab === "strategy" && <Strategy cfg={cfg} />}
        </main>
        <footer className="app-footer">
          VaultKeeper · read-only data refreshes automatically · transactions require a wallet on{" "}
          {chainLabel(cfg.chainId)}
        </footer>
        {showSettings && (
          <SettingsModal cfg={cfg} onSave={save} onClose={() => setShowSettings(false)} />
        )}
      </div>
    </Providers>
  );
}
