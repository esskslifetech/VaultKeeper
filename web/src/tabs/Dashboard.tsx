import {
  useVaultRead,
  useErc20Read,
  useConnectedAccount,
  useActivity,
  usePrice,
} from "../hooks";
import { fmtAmount, fmtUsd, fmtPct, short, shortHash } from "../format";
import type { AppConfig } from "../config";

interface Snapshot {
  asset: `0x${string}`;
  targetWeight: bigint;
  actualWeight: bigint;
  balance: bigint;
  valueInDepositAsset: bigint;
}

function Card({ label, value, sub }: { label: string; value: string; sub?: string }) {
  return (
    <div className="card stat">
      <div className="stat-label">{label}</div>
      <div className="stat-value">{value}</div>
      {sub && <div className="stat-sub">{sub}</div>}
    </div>
  );
}

function AssetRow({ snap, decimals, cfg }: { snap: Snapshot; decimals: number; cfg: AppConfig }) {
  const symbol = useErc20Read<string>(cfg, snap.asset, "symbol");
  const price = usePrice(snap.asset, cfg);
  return (
    <tr>
      <td>
        <span className="asset-dot" /> {symbol.data ?? short(snap.asset)}
      </td>
      <td className="num">{fmtPct(snap.targetWeight)}</td>
      <td className="num">{fmtPct(snap.actualWeight)}</td>
      <td className="num">{fmtAmount(snap.balance, decimals)}</td>
      <td className="num">{fmtUsd(snap.valueInDepositAsset, decimals)}</td>
      <td className="num">
        {price.data ? fmtUsd(price.data[0], price.data[1]) : <span className="muted">—</span>}
      </td>
    </tr>
  );
}

export default function Dashboard({ cfg }: { cfg: AppConfig }) {
  const { address } = useConnectedAccount();
  const name = useVaultRead<string>(cfg, "name");
  const symbol = useVaultRead<string>(cfg, "symbol");
  const totalAssets = useVaultRead<bigint>(cfg, "totalAssets");
  const totalSupply = useVaultRead<bigint>(cfg, "totalSupply");
  const decimals = useVaultRead<number>(cfg, "depositDecimals");
  const paused = useVaultRead<boolean>(cfg, "paused");
  const mgmt = useVaultRead<number>(cfg, "managementFee");
  const perf = useVaultRead<number>(cfg, "performanceFee");
  const keeper = useVaultRead<`0x${string}`>(cfg, "keeper");
  const breakdown = useVaultRead<Snapshot[]>(cfg, "strategyBreakdown");
  const shares = useErc20Read<bigint>(cfg, address, "balanceOf", address ? [address] : undefined);
  const activity = useActivity(cfg);

  const dec = decimals.data ?? 6;
  const sharePrice =
    totalSupply.data && totalSupply.data > 0n
      ? (totalAssets.data ?? 0n) * 10n ** 18n / totalSupply.data
      : 10n ** 18n;
  const tvl = totalAssets.data ?? 0n;
  const yourValue = shares.data ? (shares.data * sharePrice) / 10n ** 18n : 0n;

  const loading = name.isLoading || totalAssets.isLoading;

  return (
    <div className="stack">
      <div className="page-head">
        <div>
          <h1>{name.data ?? "…"}</h1>
          <p className="muted">
            {symbol.data ? `${symbol.data} · ` : ""}share price{" "}
            {fmtAmount(sharePrice, 18, 6)} deposit-asset units per share
          </p>
        </div>
        <span className={paused.data ? "badge danger" : "badge ok"}>
          {paused.data ? "PAUSED" : "LIVE"}
        </span>
      </div>

      <div className="grid stats">
        <Card label="Total value locked" value={loading ? "…" : fmtUsd(tvl, dec)} sub="totalAssets (deposit-asset units)" />
        <Card label="Shares outstanding" value={totalSupply.data ? fmtAmount(totalSupply.data, 18, 2) : "…"} sub={`${fmtAmount(sharePrice, 18, 6)} per share`} />
        <Card label="Your position" value={address ? fmtUsd(yourValue, dec) : "—"} sub={address ? `${fmtAmount(shares.data ?? 0n, 18, 4)} ${symbol.data ?? "shares"}` : "connect a wallet"} />
        <Card label="Fees (mgmt / perf)" value={mgmt.data !== undefined ? `${fmtPct(mgmt.data)} / ${fmtPct(perf.data ?? 0)}` : "…"} sub="annual, accrued lazily" />
      </div>

      <div className="card">
        <div className="card-head">
          <h2>Strategy allocation</h2>
          <span className="muted">
            keeper <code>{keeper.data ? short(keeper.data) : "…"}</code>
          </span>
        </div>
        <table>
          <thead>
            <tr>
              <th>Asset</th>
              <th className="num">Target</th>
              <th className="num">Actual</th>
              <th className="num">Balance</th>
              <th className="num">Value</th>
              <th className="num">Oracle price</th>
            </tr>
          </thead>
          <tbody>
            {breakdown.data?.length ? (
              breakdown.data.map((s) => <AssetRow key={s.asset} snap={s} decimals={dec} cfg={cfg} />)
            ) : (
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
          <h2>Recent activity</h2>
          <span className="muted">scanned from block {cfg.startBlock.toString()}</span>
        </div>
        {activity.data && activity.data.length > 0 ? (
          <table>
            <thead>
              <tr>
                <th>Event</th>
                <th className="num">Amount</th>
                <th className="num">Block</th>
                <th>Transaction</th>
              </tr>
            </thead>
            <tbody>
              {activity.data.map((r, i) => (
                <tr key={`${r.tx}-${i}`}>
                  <td>
                    <span className={`pill pill-${r.kind.toLowerCase()}`}>{r.kind}</span>
                  </td>
                  <td className="num">
                    {r.amount !== undefined ? fmtAmount(r.amount, r.kind === "Rebalance" ? dec : dec, 2) : "—"}
                    {r.kind === "Rebalance" ? " TVL" : ""}
                  </td>
                  <td className="num">{r.block.toString()}</td>
                  <td>
                    <code>{shortHash(r.tx)}</code>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        ) : (
          <p className="muted">
            {activity.isLoading ? "Loading events…" : "No events yet — make a deposit to get started."}
          </p>
        )}
      </div>
    </div>
  );
}
