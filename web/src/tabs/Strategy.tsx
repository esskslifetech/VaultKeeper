import { useVaultRead, useErc20Read, usePrice, useConnectedAccount } from "../hooks";
import { fmtAmount, fmtPct, short } from "../format";
import type { AppConfig } from "../config";

interface Snapshot {
  asset: `0x${string}`;
  targetWeight: bigint;
  actualWeight: bigint;
  balance: bigint;
  valueInDepositAsset: bigint;
}

export default function Strategy({ cfg }: { cfg: AppConfig }) {
  const { address } = useConnectedAccount();
  const breakdown = useVaultRead<Snapshot[]>(cfg, "strategyBreakdown");
  const dec = useVaultRead<number>(cfg, "depositDecimals");
  const mgmt = useVaultRead<number>(cfg, "managementFee");
  const perf = useVaultRead<number>(cfg, "performanceFee");
  const keeper = useVaultRead<`0x${string}`>(cfg, "keeper");
  const paused = useVaultRead<boolean>(cfg, "paused");
  const depositAsset = useVaultRead<`0x${string}`>(cfg, "depositAsset");
  const assetSymbol = useErc20Read<string>(cfg, depositAsset.data, "symbol");
  const totalAssets = useVaultRead<bigint>(cfg, "totalAssets");
  const totalSupply = useVaultRead<bigint>(cfg, "totalSupply");

  const d = dec.data ?? 6;
  const sharePrice =
    totalSupply.data && totalSupply.data > 0n
      ? (totalAssets.data ?? 0n) * 10n ** 18n / totalSupply.data
      : 10n ** 18n;

  return (
    <div className="stack">
      <div className="page-head">
        <div>
          <h1>Strategy</h1>
          <p className="muted">Weights, fees and per-asset oracle state.</p>
        </div>
        <span className={paused.data ? "badge danger" : "badge ok"}>
          {paused.data ? "PAUSED" : "LIVE"}
        </span>
      </div>

      <div className="grid stats">
        <div className="card stat">
          <div className="stat-label">Management fee</div>
          <div className="stat-value">{mgmt.data !== undefined ? fmtPct(mgmt.data) : "…"}</div>
          <div className="stat-sub">per year, accrued lazily</div>
        </div>
        <div className="card stat">
          <div className="stat-label">Performance fee</div>
          <div className="stat-value">{perf.data !== undefined ? fmtPct(perf.data) : "…"}</div>
          <div className="stat-sub">on gains above high-water mark</div>
        </div>
        <div className="card stat">
          <div className="stat-label">Share price</div>
          <div className="stat-value">{fmtAmount(sharePrice, 18, 6)}</div>
          <div className="stat-sub">{assetSymbol.data ?? "deposit asset"} per share</div>
        </div>
        <div className="card stat">
          <div className="stat-label">Keeper</div>
          <div className="stat-value mono">{keeper.data ? short(keeper.data) : "…"}</div>
          <div className="stat-sub">runs rebalance & fulfillment upkeep</div>
        </div>
      </div>

      <div className="card">
        <div className="card-head">
          <h2>Legs</h2>
          <span className="muted">target vs actual weights</span>
        </div>
        <table>
          <thead>
            <tr>
              <th>Asset</th>
              <th className="num">Target</th>
              <th className="num">Actual</th>
              <th className="num">Balance</th>
              <th className="num">Value (deposit asset)</th>
              <th className="num">Oracle</th>
            </tr>
          </thead>
          <tbody>
            {breakdown.data?.map((s) => (
              <LegRow key={s.asset} snap={s} decimals={d} cfg={cfg} />
            )) ?? (
              <tr>
                <td colSpan={6} className="muted">
                  {breakdown.isLoading ? "Loading…" : "No strategy data"}
                </td>
              </tr>
            )}
          </tbody>
        </table>
      </div>

      <div className="card">
        <div className="card-head">
          <h2>Deployment</h2>
          <span className="muted">configured addresses</span>
        </div>
        <table className="kv-table">
          <tbody>
            <Row label="Vault" value={cfg.vault} />
            <Row label="PriceFeed" value={cfg.priceFeed} />
            <Row label="Automation" value={cfg.automation} />
            <Row label="Deposit asset" value={depositAsset.data ?? "…"} />
            <Row label="Chain" value={`#${cfg.chainId} · ${cfg.rpcUrl}`} />
            <Row label="Viewer" value={address ? address : "not connected"} />
          </tbody>
        </table>
      </div>
    </div>
  );
}

function Row({ label, value }: { label: string; value: string }) {
  return (
    <tr>
      <td className="kv-key">{label}</td>
      <td>
        <code className="wrap">{value}</code>
      </td>
    </tr>
  );
}

function LegRow({ snap, decimals, cfg }: { snap: Snapshot; decimals: number; cfg: AppConfig }) {
  const symbol = useErc20Read<string>(cfg, snap.asset, "symbol");
  const price = usePrice(snap.asset, cfg);
  return (
    <tr>
      <td>{symbol.data ?? short(snap.asset)}</td>
      <td className="num">{fmtPct(snap.targetWeight)}</td>
      <td className="num">{fmtPct(snap.actualWeight)}</td>
      <td className="num">{fmtAmount(snap.balance, decimals)}</td>
      <td className="num">{fmtAmount(snap.valueInDepositAsset, decimals, 2)}</td>
      <td className="num">
        {price.data ? fmtAmount(price.data[0], price.data[1], 4) : <span className="muted">—</span>}
      </td>
    </tr>
  );
}
