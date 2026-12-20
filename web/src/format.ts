import { formatUnits, parseUnits } from "viem";

/** Shorten an address: 0x1234…abcd */
export function short(addr: string): string {
  if (!addr || addr.length < 12) return addr;
  return `${addr.slice(0, 6)}…${addr.slice(-4)}`;
}

export function shortHash(hash: string): string {
  if (!hash || hash.length < 14) return hash;
  return `${hash.slice(0, 10)}…${hash.slice(-6)}`;
}

export function fmtAmount(value: bigint, decimals: number, maxFrac = 4): string {
  const s = formatUnits(value, decimals);
  const [int, frac = ""] = s.split(".");
  const grouped = int.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  if (!frac || maxFrac === 0) return grouped;
  const trimmed = frac.slice(0, maxFrac).replace(/0+$/, "");
  return trimmed ? `${grouped}.${trimmed}` : grouped;
}

export function fmtUsd(value: bigint, decimals: number): string {
  return `$${fmtAmount(value, decimals, 2)}`;
}

export function fmtPct(bps: bigint | number): string {
  const n = typeof bps === "bigint" ? Number(bps) : bps;
  return `${(n / 100).toFixed(2)}%`;
}

export function fmtDate(unixSeconds: bigint | number): string {
  const ms = Number(unixSeconds) * 1000;
  return new Date(ms).toLocaleString(undefined, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  });
}

/** Parse a user-typed decimal amount into base units. Throws on bad input. */
export function parseAmount(text: string, decimals: number): bigint {
  const t = text.trim();
  if (!t || !/^\d*\.?\d*$/.test(t)) throw new Error("Invalid amount");
  return parseUnits(t, decimals);
}
