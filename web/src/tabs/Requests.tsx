import { useWriteContract, useWaitForTransactionReceipt } from "wagmi";
import {
  useVaultRead,
  useConnectedAccount,
  useAsyncAvailable,
} from "../hooks";
import { vaultAbi } from "../abi";
import { fmtAmount } from "../format";
import type { AppConfig } from "../config";

export default function Requests({ cfg }: { cfg: AppConfig }) {
  const { address, isConnected } = useConnectedAccount();
  const asyncAvailable = useAsyncAvailable(cfg);
  const symbol = useVaultRead<string>(cfg, "symbol");
  const aDec = useVaultRead<number>(cfg, "depositDecimals");
  const dec = aDec.data ?? 6;

  const enabled = asyncAvailable.available && !!address;
  const args = address ? ([0n, address] as const) : undefined;

  const pendingDep = useVaultRead<bigint>(cfg, "pendingDepositRequest", args);
  const claimableDep = useVaultRead<bigint>(cfg, "claimableDepositRequest", args);
  const pendingRed = useVaultRead<bigint>(cfg, "pendingRedeemRequest", args);
  const claimableRedShares = useVaultRead<bigint>(cfg, "claimableRedeemRequest", args);
  const claimableRedAssets = useVaultRead<bigint>(cfg, "claimableRedeemAssets", address ? [address] : undefined);

  // query gating: useReadContract enabled flag is folded into args — when the
  // async layer is missing these calls revert and the UI shows "—".
  void enabled;

  const { writeContract, data: txHash, isPending, error } = useWriteContract();
  const receipt = useWaitForTransactionReceipt({ hash: txHash });

  function claimDeposit() {
    if (!address || !claimableDep.data || claimableDep.data === 0n) return;
    writeContract({
      address: cfg.vault,
      abi: vaultAbi,
      functionName: "deposit",
      args: [claimableDep.data, address],
    });
  }

  function claimRedeem() {
    if (!address || !claimableRedShares.data || claimableRedShares.data === 0n) return;
    writeContract({
      address: cfg.vault,
      abi: vaultAbi,
      functionName: "redeem",
      args: [claimableRedShares.data, address, address],
    });
  }

  const stat = (label: string, value: bigint | undefined, suffix: string, decimals: number) => (
    <div className="card stat">
      <div className="stat-label">{label}</div>
      <div className="stat-value">{value !== undefined ? fmtAmount(value, decimals, 4) : "—"}</div>
      <div className="stat-sub">{suffix}</div>
    </div>
  );

  if (!isConnected || !address) {
    return (
      <div className="stack">
        <div className="page-head">
          <h1>Requests</h1>
        </div>
        <div className="card">
          <p className="muted">Connect a wallet to view its async request state.</p>
        </div>
      </div>
    );
  }

  if (!asyncAvailable.available && !asyncAvailable.isLoading) {
    return (
      <div className="stack">
        <div className="page-head">
          <h1>Requests</h1>
          <span className="badge warn">async layer not deployed</span>
        </div>
        <div className="card">
          <p className="muted">
            No <code>maxRequestDeposit()</code> at <code>{cfg.vault}</code> — this vault does not
            implement the ERC-7540 request layer. Point Settings at an <code>AsyncVaultKeeper</code>{" "}
            address to manage requests.
          </p>
        </div>
      </div>
    );
  }

  return (
    <div className="stack">
      <div className="page-head">
        <div>
          <h1>Requests</h1>
          <p className="muted">
            Aggregate mode (requestId 0) · controller <code>{address}</code>
          </p>
        </div>
        <span className="badge ok">ERC-7540</span>
      </div>

      <div className="grid stats">
        {stat("Pending deposit", pendingDep.data, "deposit-asset units", dec)}
        {stat("Claimable deposit", claimableDep.data, "deposit-asset units", dec)}
        {stat("Pending redeem", pendingRed.data, symbol.data ?? "shares", 18)}
        {stat("Claimable redeem", claimableRedShares.data, symbol.data ?? "shares", 18)}
      </div>

      <div className="grid two">
        <div className="card">
          <div className="card-head">
            <h2>Claim deposit</h2>
            <span className="muted">
              {claimableDep.data !== undefined
                ? `${fmtAmount(claimableDep.data, dec, 4)} ready`
                : "…"}
            </span>
          </div>
          <p className="muted small">
            Settles your fulfilled request at the current share price (assets must already sit in
            the claimable bucket).
          </p>
          <button
            className="btn primary wide"
            disabled={isPending || !claimableDep.data || claimableDep.data === 0n}
            onClick={claimDeposit}
          >
            {isPending ? "Confirm in wallet…" : "Claim deposit"}
          </button>
        </div>

        <div className="card">
          <div className="card-head">
            <h2>Claim redeem</h2>
            <span className="muted">
              {claimableRedAssets.data !== undefined
                ? `${fmtAmount(claimableRedAssets.data, dec, 4)} ready`
                : claimableRedShares.data !== undefined
                  ? `${fmtAmount(claimableRedShares.data, 18, 4)} shares ready`
                  : "…"}
            </span>
          </div>
          <p className="muted small">
            Burns your fulfilled share claim and pays out the snapshot amount.
          </p>
          <button
            className="btn primary wide"
            disabled={isPending || !claimableRedShares.data || claimableRedShares.data === 0n}
            onClick={claimRedeem}
          >
            {isPending ? "Confirm in wallet…" : "Claim redeem"}
          </button>
        </div>
      </div>

      <div className="card">
        <div className="card-head">
          <h2>How fulfillment works</h2>
        </div>
        <ol className="steps">
          <li>
            You submit a request — assets are pulled in (deposit) or shares burned and cash
            ring-fenced (redeem).
          </li>
          <li>
            The keeper runs <code>fulfillDeposits</code> / <code>fulfillRedeems</code> once
            liquidity and prices allow; state flips from <em>pending</em> to{" "}
            <em>claimable</em>.
          </li>
          <li>You claim here — deposits convert at the prevailing price, redeems pay the snapshot.</li>
        </ol>
        {error && <div className="error-box">{error.message}</div>}
        {txHash && receipt.isSuccess && <div className="success-box">Confirmed: {txHash.slice(0, 18)}…</div>}
      </div>
    </div>
  );
}
