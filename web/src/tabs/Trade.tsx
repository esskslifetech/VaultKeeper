import { useMemo, useState } from "react";
import { useWriteContract, useWaitForTransactionReceipt } from "wagmi";
import {
  useVaultRead,
  useErc20Read,
  useConnectedAccount,
  useAsyncAvailable,
} from "../hooks";
import { vaultAbi, erc20Abi } from "../abi";
import { fmtAmount, parseAmount } from "../format";
import type { AppConfig } from "../config";

function TxStatus({ hash, error }: { hash?: `0x${string}`; error: Error | null }) {
  const receipt = useWaitForTransactionReceipt({ hash });
  if (error) return <div className="error-box">{error.message}</div>;
  if (!hash) return null;
  if (receipt.isLoading) return <div className="info-box">Transaction pending…</div>;
  if (receipt.isSuccess) return <div className="success-box">Confirmed: {hash.slice(0, 18)}…</div>;
  if (receipt.isError) return <div className="error-box">Transaction failed.</div>;
  return null;
}

function Field({
  label,
  value,
  onChange,
  suffix,
  onMax,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  suffix?: string;
  onMax?: () => void;
}) {
  return (
    <label className="field">
      <span>{label}</span>
      <div className="input-row">
        <input
          inputMode="decimal"
          placeholder="0.0"
          value={value}
          onChange={(e) => onChange(e.target.value)}
        />
        {suffix && <span className="input-suffix">{suffix}</span>}
        {onMax && (
          <button className="btn ghost small" onClick={onMax} type="button">
            MAX
          </button>
        )}
      </div>
    </label>
  );
}

export default function Trade({ cfg }: { cfg: AppConfig }) {
  const { address, isConnected } = useConnectedAccount();
  const asyncAvailable = useAsyncAvailable(cfg);
  const symbol = useVaultRead<string>(cfg, "symbol");
  const depositAsset = useVaultRead<`0x${string}`>(cfg, "depositAsset");
  const assetSymbol = useErc20Read<string>(cfg, depositAsset.data, "symbol");
  const assetDecimals = useErc20Read<number>(cfg, depositAsset.data, "decimals");
  const assetBalance = useErc20Read<bigint>(cfg, depositAsset.data, "balanceOf", address ? [address] : undefined);
  const shareBalance = useErc20Read<bigint>(cfg, address, "balanceOf", address ? [address] : undefined);
  const allowance = useErc20Read<bigint>(
    cfg,
    depositAsset.data,
    "allowance",
    address ? [address, cfg.vault] : undefined,
  );

  const [depAmount, setDepAmount] = useState("");
  const [redAmount, setRedAmount] = useState("");
  const [reqDepAmount, setReqDepAmount] = useState("");
  const [reqRedAmount, setReqRedAmount] = useState("");

  const aDec = assetDecimals.data ?? 6;

  const parsedDep = useMemo(() => safeParse(depAmount, aDec), [depAmount, aDec]);
  const parsedReqDep = useMemo(() => safeParse(reqDepAmount, aDec), [reqDepAmount, aDec]);
  const parsedRed = useMemo(() => safeParse(redAmount, 18), [redAmount]);
  const parsedReqRed = useMemo(() => safeParse(reqRedAmount, 18), [reqRedAmount]);

  const previewDep = useVaultRead<bigint>(cfg, "previewDeposit", parsedDep !== null ? [parsedDep] : undefined);
  const previewRed = useVaultRead<bigint>(cfg, "previewRedeem", parsedRed !== null ? [parsedRed] : undefined);

  const { writeContract, data: txHash, isPending, error: writeError, reset } = useWriteContract();

  const needsApprove =
    parsedDep !== null && allowance.data !== undefined && allowance.data < parsedDep;

  function deposit() {
    if (!address || parsedDep === null) return;
    if (needsApprove && depositAsset.data) {
      writeContract({
        address: depositAsset.data,
        abi: erc20Abi,
        functionName: "approve",
        args: [cfg.vault, parsedDep],
      });
      return;
    }
    writeContract({
      address: cfg.vault,
      abi: vaultAbi,
      functionName: "deposit",
      args: [parsedDep, address],
    });
  }

  function redeem() {
    if (!address || parsedRed === null) return;
    writeContract({
      address: cfg.vault,
      abi: vaultAbi,
      functionName: "redeem",
      args: [parsedRed, address, address],
    });
  }

  function requestDeposit() {
    if (!address || parsedReqDep === null) return;
    writeContract({
      address: cfg.vault,
      abi: vaultAbi,
      functionName: "requestDeposit",
      args: [parsedReqDep, address, address],
    });
  }

  function requestRedeem() {
    if (!address || parsedReqRed === null) return;
    writeContract({
      address: cfg.vault,
      abi: vaultAbi,
      functionName: "requestRedeem",
      args: [parsedReqRed, address, address],
    });
  }

  const assetSym = assetSymbol.data ?? "ASSET";

  return (
    <div className="stack">
      <div className="page-head">
        <div>
          <h1>Deposit &amp; Redeem</h1>
          <p className="muted">
            Sync flows settle at the current share price; async flows queue an ERC-7540 request for
            keeper fulfilment.
          </p>
        </div>
      </div>

      <div className="grid two">
        <div className="card">
          <div className="card-head">
            <h2>Sync deposit</h2>
            <span className="muted">
              balance {fmtAmount(assetBalance.data ?? 0n, aDec, 2)} {assetSym}
            </span>
          </div>
          <Field
            label="Amount"
            value={depAmount}
            onChange={setDepAmount}
            suffix={assetSym}
            onMax={() => setDepAmount(fmtAmount(assetBalance.data ?? 0n, aDec, aDec))}
          />
          <div className="kv">
            <span>You receive</span>
            <span>
              {previewDep.data !== undefined && parsedDep !== null
                ? `${fmtAmount(previewDep.data, 18, 4)} ${symbol.data ?? "shares"}`
                : "—"}
            </span>
          </div>
          <button
            className="btn primary wide"
            disabled={!isConnected || parsedDep === null || isPending}
            onClick={deposit}
          >
            {!isConnected
              ? "Connect wallet"
              : isPending
                ? "Confirm in wallet…"
                : needsApprove
                  ? `Approve ${assetSym}`
                  : "Deposit"}
          </button>
          <TxStatus hash={txHash} error={writeError} />
        </div>

        <div className="card">
          <div className="card-head">
            <h2>Sync redeem</h2>
            <span className="muted">
              balance {fmtAmount(shareBalance.data ?? 0n, 18, 4)} {symbol.data ?? "shares"}
            </span>
          </div>
          <Field
            label="Shares"
            value={redAmount}
            onChange={setRedAmount}
            suffix={symbol.data ?? "shares"}
            onMax={() => setRedAmount(fmtAmount(shareBalance.data ?? 0n, 18, 18))}
          />
          <div className="kv">
            <span>You receive</span>
            <span>
              {previewRed.data !== undefined && parsedRed !== null
                ? `${fmtAmount(previewRed.data, aDec, 4)} ${assetSym}`
                : "—"}
            </span>
          </div>
          <button
            className="btn primary wide"
            disabled={!isConnected || parsedRed === null || isPending}
            onClick={redeem}
          >
            {!isConnected ? "Connect wallet" : isPending ? "Confirm in wallet…" : "Redeem"}
          </button>
          <TxStatus hash={undefined} error={null} />
        </div>
      </div>

      <div className="card">
        <div className="card-head">
          <h2>Async requests (ERC-7540)</h2>
          {asyncAvailable.isLoading ? (
            <span className="muted">probing vault…</span>
          ) : asyncAvailable.available ? (
            <span className="badge ok">async layer available</span>
          ) : (
            <span className="badge warn">not deployed at this address</span>
          )}
        </div>
        {asyncAvailable.available ? (
          <div className="grid two">
            <div>
              <Field label="Deposit request" value={reqDepAmount} onChange={setReqDepAmount} suffix={assetSym} />
              <p className="muted small">
                Pulls assets into the request bucket now; shares are minted at fulfilment using the
                price then prevailing.
              </p>
              <button
                className="btn wide"
                disabled={!isConnected || parsedReqDep === null || isPending}
                onClick={requestDeposit}
              >
                Request deposit
              </button>
            </div>
            <div>
              <Field label="Redeem request" value={reqRedAmount} onChange={setReqRedAmount} suffix={symbol.data ?? "shares"} />
              <p className="muted small">
                Burns shares immediately and ring-fences the payout at today&apos;s price; assets are
                claimable after keeper fulfilment.
              </p>
              <button
                className="btn wide"
                disabled={!isConnected || parsedReqRed === null || isPending}
                onClick={requestRedeem}
              >
                Request redeem
              </button>
            </div>
          </div>
        ) : (
          <p className="muted">
            The configured vault is a plain <code>VaultKeeper</code>. Deploy an{" "}
            <code>AsyncVaultKeeper</code> at this address (or point Settings at one) to enable
            request/claim flows.
          </p>
        )}
        <TxStatus hash={txHash} error={writeError} />
        {isPending && <button className="btn ghost small" onClick={reset}>Dismiss</button>}
      </div>
    </div>
  );
}

function safeParse(text: string, decimals: number): bigint | null {
  try {
    if (!text.trim()) return null;
    return parseAmount(text, decimals);
  } catch {
    return null;
  }
}
