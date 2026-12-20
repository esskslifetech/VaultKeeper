// vault.ts — VaultKeeper dataSource mappings.
//
// Every field written here comes from an on-chain event or an eth_call against
// the vault at the event's block. Where the schema asks for a USD figure but no
// USD oracle is wired, the raw deposit-asset amount is stored instead and the
// README documents that caveat — no synthetic numbers are invented.

import { BigInt, Address, Bytes, ethereum, dataSource } from "@graphprotocol/graph-ts";
import {
  DepositRequest as DepositRequestEvent,
  RedeemRequest as RedeemRequestEvent,
  DepositRequestFulfilled as DepositRequestFulfilledEvent,
  RedeemRequestFulfilled as RedeemRequestFulfilledEvent,
  OperatorSet as OperatorSetEvent,
  FulfillmentModeUpdated as FulfillmentModeUpdatedEvent,
  Deposit as DepositEvent,
  Withdraw as WithdrawEvent,
  Transfer as TransferEvent,
  Rebalanced as RebalancedEvent,
  RebalanceAction as RebalanceActionEvent,
  StrategyUpdated as StrategyUpdatedEvent,
  FeesCollected as FeesCollectedEvent,
  FeesSwept as FeesSweptEvent,
  ManagementFeeUpdated as ManagementFeeUpdatedEvent,
  PerformanceFeeUpdated as PerformanceFeeUpdatedEvent,
  PauseStateChanged as PauseStateChangedEvent,
  EmergencyWithdraw as EmergencyWithdrawEvent,
  KeeperUpdated as KeeperUpdatedEvent,
  PriceFeedUpdated as PriceFeedUpdatedEvent,
  OwnershipTransferred as OwnershipTransferredEvent,
  VaultKeeper,
} from "../generated/VaultKeeper/VaultKeeper";
import {
  Vault,
  VaultDailySnapshot,
  VaultStrategy,
  Asset,
  User,
  UserShare,
  Deposit,
  Withdrawal,
  RebalanceEvent,
  FeeCollection,
  ProtocolMetric,
  AuditLog,
} from "../generated/schema";
import { ERC20 } from "../generated/VaultKeeper/ERC20";

// ─── shared helpers ────────────────────────────────────────────────────────

export const ZERO = BigInt.zero();
export const ONE_ETH = BigInt.fromI64(1_000_000_000_000_000_000);
export const ONE_COUNT = BigInt.fromI64(1);

function dayStart(ts: BigInt): BigInt {
  return ts.div(BigInt.fromI64(86_400)).times(BigInt.fromI64(86_400));
}

/** Days-since-epoch to ISO date (YYYY-MM-DD), civil-from-days algorithm. */
function isoDate(dayTs: BigInt): string {
  let z = dayTs.div(BigInt.fromI64(86_400)).toI64() + 719_468;
  let era = (z >= 0 ? z : z - 146_096) / 146_097;
  let doe = z - era * 146_097;
  let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
  let y = yoe + era * 400;
  let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
  let mp = (5 * doy + 2) / 153;
  let d = doy - (153 * mp + 2) / 5 + 1;
  let m = mp < 10 ? mp + 3 : mp - 9;
  if (m <= 2) y += 1;
  let mm = m < 10 ? "0" + m.toString() : m.toString();
  let dd = d < 10 ? "0" + d.toString() : d.toString();
  return y.toString() + "-" + mm + "-" + dd;
}

function gasInfo(ev: ethereum.Event): BigInt[] {
  // graph-node's event context exposes gasPrice but not gasUsed; gasCost stays
  // zero rather than being estimated (documented in the README).
  return [ZERO, ev.transaction.gasPrice, ZERO];
}

export function getOrCreateProtocolMetric(block: ethereum.Block): ProtocolMetric {
  let m = ProtocolMetric.load("protocol");
  if (m == null) {
    m = new ProtocolMetric("protocol");
    m.totalValueLocked = ZERO;
    m.totalVaultCount = 0;
    m.activeVaultCount = 0;
    m.totalUserCount = 0;
    m.activeUserCount30d = 0;
    m.totalTransactionCount = ZERO;
    m.totalDeposits = ZERO;
    m.totalWithdrawals = ZERO;
    m.totalYieldDistributed = ZERO;
    m.totalFeesCollected = ZERO;
    m.protocolRevenue = ZERO;
    m.averageApy = ZERO;
    m.highestApy = ZERO;
    m.tvlChange24h = ZERO;
    m.tvlChangePercent24h = ZERO;
    m.tvlChange7d = ZERO;
    m.tvlChangePercent7d = ZERO;
    m.reorgCount = 0;
  }
  m.lastUpdatedBlock = block.number;
  m.lastUpdatedAtTimestamp = block.timestamp;
  return m;
}

export function getOrCreateUser(addr: Address, block: ethereum.Block): User {
  let u = User.load(addr.toHexString());
  if (u == null) {
    u = new User(addr.toHexString());
    u.totalValueDeposited = ZERO;
    u.totalValueWithdrawn = ZERO;
    u.totalYieldEarned = ZERO;
    u.netDeposit = ZERO;
    u.vaultCount = 0;
    u.transactionCount = 0;
    u.depositCount = 0;
    u.withdrawalCount = 0;
    u.claimCount = 0;
    u.firstActivityBlock = block.number;
    u.firstActivityTimestamp = block.timestamp;
    u.isActive = true;
    let m = getOrCreateProtocolMetric(block);
    m.totalUserCount += 1;
    m.save();
  }
  u.lastActivityBlock = block.number;
  u.lastActivityTimestamp = block.timestamp;
  return u;
}

/** Loads the Vault this subgraph indexes, creating it from on-chain state. */
export function getOrCreateVault(block: ethereum.Block): Vault {
  // The dataSource address is the vault — always resolve against it.
  let id = dataSourceAddress().toHexString();
  let v = Vault.load(id);
  if (v == null) {
    let c = VaultKeeper.bind(dataSourceAddress());
    v = new Vault(id);
    v.name = "VaultKeeper";
    v.description = "ERC-4626 tokenised-equity vault (name read from the contract when available)";
    v.status = "ACTIVE";
    v.vaultAddress = dataSourceAddress();
    v.managerAddress = Address.zero();
    v.totalValueLocked = ZERO;
    v.totalValueLockedUsd = ZERO;
    v.totalShares = ZERO;
    v.currentApy = ZERO;
    v.apy7d = ZERO;
    v.apy30d = ZERO;
    v.cumulativeYieldDistributed = ZERO;
    v.performanceFee = ZERO;
    v.managementFee = ZERO;
    v.minDeposit = ZERO;
    v.maxDeposit = ZERO;
    v.totalDepositors = BigInt.zero();
    v.depositCount = BigInt.zero();
    v.withdrawalCount = BigInt.zero();
    v.rebalanceCount = BigInt.zero();
    v.createdBlock = block.number;
    v.createdAtTimestamp = block.timestamp;
    v.createdAtBlock = block.number;
    v.lastUpdatedBlock = block.number;
    v.lastUpdatedAtTimestamp = block.timestamp;

    // Real on-chain reads (graceful fallbacks if a view reverts at this block).
    let nameCall = c.try_name();
    if (!nameCall.reverted) v.name = nameCall.value;
    let ownerCall = c.try_owner();
    if (!ownerCall.reverted) v.managerAddress = ownerCall.value;
    let mgmtCall = c.try_managementFee();
    if (!mgmtCall.reverted) v.managementFee = mgmtCall.value;
    let perfCall = c.try_performanceFee();
    if (!perfCall.reverted) v.performanceFee = perfCall.value;
    let minCall = c.try_MIN_DEPOSIT();
    if (!minCall.reverted) v.minDeposit = minCall.value;

    v.save();

    let m = getOrCreateProtocolMetric(block);
    m.totalVaultCount += 1;
    m.activeVaultCount += 1;
    m.save();

    ensureDepositAsset(v, block);
  }
  v.lastUpdatedBlock = block.number;
  v.lastUpdatedAtTimestamp = block.timestamp;
  return v;
}

function dataSourceAddress(): Address {
  return dataSource.address();
}

/** Registers the deposit asset as an Asset row bound to this vault. */
function ensureDepositAsset(v: Vault, block: ethereum.Block): void {
  let c = VaultKeeper.bind(dataSourceAddress());
  let assetCall = c.try_asset();
  if (assetCall.reverted) return;
  let token = assetCall.value;
  let id = token.toHexString();
  let a = Asset.load(id);
  if (a == null) {
    a = new Asset(id);
    a.symbol = "?";
    a.name = "?";
    a.decimals = 18;
    a.assetType = "STABLECOIN";
    a.vault = v.id;
    a.currentBalance = ZERO;
    a.currentBalanceUsd = ZERO;
    a.targetWeight = ZERO;
    a.currentWeight = ZERO;
    a.minWeight = ZERO;
    a.maxWeight = ZERO;
    a.totalDeposited = ZERO;
    a.totalWithdrawn = ZERO;
    a.rebalanceCount = BigInt.zero();
    a.addedBlock = block.number;
    a.addedAtTimestamp = block.timestamp;
    let erc20 = ERC20.bind(token);
    let sym = erc20.try_symbol();
    if (!sym.reverted) a.symbol = sym.value;
    let nm = erc20.try_name();
    if (!nm.reverted) a.name = nm.value;
    let dec = erc20.try_decimals();
    if (!dec.reverted) a.decimals = dec.value;
    if (a.symbol.indexOf("USD") >= 0 || a.symbol.indexOf("USDC") >= 0) {
      a.assetType = "STABLECOIN";
    } else {
      a.assetType = "EQUITY_TOKEN";
    }
    a.save();
  }
  a.lastUpdatedBlock = block.number;
  a.lastUpdatedAtTimestamp = block.timestamp;
  a.save();
}

/** Creates an Asset row for a strategy leg (or any token the vault touches). */
export function ensureAsset(token: Address, v: Vault, targetWeight: BigInt, block: ethereum.Block): Asset {
  let id = token.toHexString();
  let a = Asset.load(id);
  if (a == null) {
    a = new Asset(id);
    a.symbol = "?";
    a.name = "?";
    a.decimals = 18;
    a.assetType = "EQUITY_TOKEN";
    a.vault = v.id;
    a.currentBalance = ZERO;
    a.currentBalanceUsd = ZERO;
    a.minWeight = ZERO;
    a.maxWeight = ZERO;
    a.totalDeposited = ZERO;
    a.totalWithdrawn = ZERO;
    a.rebalanceCount = BigInt.zero();
    a.addedBlock = block.number;
    a.addedAtTimestamp = block.timestamp;
    let erc20 = ERC20.bind(token);
    let sym = erc20.try_symbol();
    if (!sym.reverted) a.symbol = sym.value;
    let nm = erc20.try_name();
    if (!nm.reverted) a.name = nm.value;
    let dec = erc20.try_decimals();
    if (!dec.reverted) a.decimals = dec.value;
    if (a.symbol.indexOf("USD") >= 0) a.assetType = "STABLECOIN";
  }
  a.targetWeight = targetWeight;
  a.lastUpdatedBlock = block.number;
  a.lastUpdatedAtTimestamp = block.timestamp;
  a.save();
  return a;
}

function getOrCreateUserShare(user: User, v: Vault, block: ethereum.Block): UserShare {
  let id = user.id + "-" + v.id;
  let s = UserShare.load(id);
  if (s == null) {
    s = new UserShare(id);
    s.user = user.id;
    s.vault = v.id;
    s.shares = ZERO;
    s.valueUsd = ZERO;
    s.depositedAmount = ZERO;
    s.yieldEarned = ZERO;
    s.yieldClaimed = ZERO;
    s.averageDepositPrice = ZERO;
    s.unrealizedPnl = ZERO;
    s.unrealizedPnlPercent = ZERO;
    s.depositCount = 0;
    s.withdrawalCount = 0;
    s.firstDepositBlock = block.number;
    s.firstDepositTimestamp = block.timestamp;
    s.isActive = false;
    user.vaultCount += 1;
    user.save();
  }
  s.lastActivityBlock = block.number;
  s.lastActivityTimestamp = block.timestamp;
  return s;
}

function getOrCreateDailySnapshot(v: Vault, block: ethereum.Block): VaultDailySnapshot {
  let day = dayStart(block.timestamp);
  let id = v.id + "-" + day.toString();
  let snap = VaultDailySnapshot.load(id);
  if (snap == null) {
    snap = new VaultDailySnapshot(id);
    snap.vault = v.id;
    snap.dayTimestamp = day;
    snap.day = isoDate(day);
    snap.totalValueLocked = v.totalValueLocked;
    snap.totalValueLockedNative = v.totalValueLocked;
    snap.totalShares = v.totalShares;
    snap.apy = v.currentApy;
    snap.navPerShare = navPerShare(v);
    snap.dailyDeposits = ZERO;
    snap.dailyWithdrawals = ZERO;
    snap.dailyNetFlow = ZERO;
    snap.newDepositors = BigInt.zero();
    snap.depositCount = BigInt.zero();
    snap.withdrawalCount = BigInt.zero();
    snap.rebalanceCount = BigInt.zero();
    snap.cumulativeYield = v.cumulativeYieldDistributed;
    snap.dailyYield = ZERO;
    snap.cumulativeFees = ZERO;
    snap.blockNumber = block.number;
  }
  snap.totalValueLocked = v.totalValueLocked;
  snap.totalShares = v.totalShares;
  snap.navPerShare = navPerShare(v);
  snap.blockNumber = block.number;
  return snap;
}

export function navPerShare(v: Vault): BigInt {
  if (v.totalShares == ZERO) return ONE_ETH;
  return v.totalValueLocked.times(ONE_ETH).div(v.totalShares);
}

function recordAuditLog(
  block: ethereum.Block,
  ev: ethereum.Event,
  action: string,
  severity: string,
  actor: Bytes,
  target: Bytes,
  description: string,
  metadata: string
): void {
  let id = ev.transaction.hash.toHexString() + "-" + ev.logIndex.toString();
  let log = AuditLog.load(id);
  if (log == null) {
    log = new AuditLog(id);
    log.blockNumber = block.number;
    log.timestamp = block.timestamp;
    log.blockHash = block.hash;
    log.transactionHash = ev.transaction.hash;
    log.logIndex = ev.logIndex;
  }
  log.action = action;
  log.severity = severity;
  log.actor = actor;
  log.target = target;
  let md: string | null = null;
  if (metadata != "") md = metadata;
  log.metadata = md;
  log.description = description;
  log.save();
}

function bumpTvl(v: Vault, delta: BigInt, block: ethereum.Block): void {
  v.totalValueLocked = v.totalValueLocked.plus(delta);
  v.totalValueLockedUsd = v.totalValueLocked; // raw deposit-asset units (README caveat)
  let m = getOrCreateProtocolMetric(block);
  m.totalValueLocked = m.totalValueLocked.plus(delta);
  m.save();
}

// ─── event handlers ────────────────────────────────────────────────────────

export function handleDeposit(event: DepositEvent): void {
  let v = getOrCreateVault(event.block);
  let user = getOrCreateUser(event.params.sender, event.block);

  let d = new Deposit(event.transaction.hash.toHexString() + "-" + event.logIndex.toString());
  d.blockNumber = event.block.number;
  d.timestamp = event.block.timestamp;
  d.blockHash = event.block.hash;
  d.transactionHash = event.transaction.hash;
  d.logIndex = event.logIndex;
  d.user = user.id;
  d.vault = v.id;
  d.type = "DEPOSIT";
  d.status = "CONFIRMED";
  d.amount = event.params.assets;
  d.amountUsd = event.params.assets; // raw deposit-asset units, see README
  let g = gasInfo(event);
  d.gasUsed = g[0];
  d.gasPrice = g[1];
  d.gasCost = g[2];
  d.shares = event.params.shares;
  d.pricePerShare = event.params.shares > ZERO
    ? event.params.assets.times(ONE_ETH).div(event.params.shares)
    : ONE_ETH;
  d.tokenAddress = null;
  d.save();

  user.depositCount += 1;
  user.transactionCount += 1;
  user.totalValueDeposited = user.totalValueDeposited.plus(event.params.assets);
  user.netDeposit = user.netDeposit.plus(event.params.assets);
  user.save();

  let share = getOrCreateUserShare(user, v, event.block);
  let isFirstDeposit = share.depositCount == 0;
  share.shares = share.shares.plus(event.params.shares);
  share.depositedAmount = share.depositedAmount.plus(event.params.assets);
  share.depositCount += 1;
  share.isActive = share.shares > ZERO;
  share.valueUsd = share.shares.times(v.totalValueLocked).div(v.totalShares > ZERO ? v.totalShares : ONE_ETH);
  share.unrealizedPnl = share.valueUsd.minus(share.depositedAmount);
  if (share.depositedAmount > ZERO) {
    share.unrealizedPnlPercent = share.unrealizedPnl.times(BigInt.fromI64(10_000)).div(share.depositedAmount);
  }
  share.save();

  v.depositCount = v.depositCount.plus(ONE_COUNT);
  v.totalShares = v.totalShares.plus(event.params.shares);
  if (isFirstDeposit) v.totalDepositors = v.totalDepositors.plus(ONE_COUNT);
  bumpTvl(v, event.params.assets, event.block);
  v.save();

  let snap = getOrCreateDailySnapshot(v, event.block);
  snap.dailyDeposits = snap.dailyDeposits.plus(event.params.assets);
  snap.dailyNetFlow = snap.dailyNetFlow.plus(event.params.assets);
  snap.depositCount = snap.depositCount.plus(ONE_COUNT);
  if (isFirstDeposit) snap.newDepositors = snap.newDepositors.plus(ONE_COUNT);
  snap.save();

  let m = getOrCreateProtocolMetric(event.block);
  m.totalTransactionCount = m.totalTransactionCount.plus(BigInt.fromI64(1));
  m.totalDeposits = m.totalDeposits.plus(event.params.assets);
  m.save();
}

export function handleWithdraw(event: WithdrawEvent): void {
  let v = getOrCreateVault(event.block);
  let user = getOrCreateUser(event.params.owner, event.block);

  let w = new Withdrawal(event.transaction.hash.toHexString() + "-" + event.logIndex.toString());
  w.blockNumber = event.block.number;
  w.timestamp = event.block.timestamp;
  w.blockHash = event.block.hash;
  w.transactionHash = event.transaction.hash;
  w.logIndex = event.logIndex;
  w.user = user.id;
  w.vault = v.id;
  w.type = "WITHDRAW";
  w.status = "CONFIRMED";
  w.amount = event.params.assets;
  w.amountUsd = event.params.assets;
  let g = gasInfo(event);
  w.gasUsed = g[0];
  w.gasPrice = g[1];
  w.gasCost = g[2];
  w.shares = event.params.shares;
  w.pricePerShare = event.params.shares > ZERO
    ? event.params.assets.times(ONE_ETH).div(event.params.shares)
    : ONE_ETH;
  w.tokenAddress = null;
  w.save();

  user.withdrawalCount += 1;
  user.transactionCount += 1;
  user.totalValueWithdrawn = user.totalValueWithdrawn.plus(event.params.assets);
  user.netDeposit = user.netDeposit.minus(event.params.assets);
  user.save();

  let share = getOrCreateUserShare(user, v, event.block);
  share.shares = share.shares.minus(event.params.shares);
  if (share.shares < ZERO) share.shares = ZERO;
  share.withdrawalCount += 1;
  share.isActive = share.shares > ZERO;
  share.valueUsd = share.shares.times(v.totalValueLocked).div(v.totalShares > ZERO ? v.totalShares : ONE_ETH);
  share.unrealizedPnl = share.valueUsd.minus(share.depositedAmount);
  if (share.depositedAmount > ZERO) {
    share.unrealizedPnlPercent = share.unrealizedPnl.times(BigInt.fromI64(10_000)).div(share.depositedAmount);
  }
  share.save();

  v.withdrawalCount = v.withdrawalCount.plus(ONE_COUNT);
  if (v.totalShares >= event.params.shares) {
    v.totalShares = v.totalShares.minus(event.params.shares);
  } else {
    v.totalShares = ZERO;
  }
  bumpTvl(v, BigInt.zero().minus(event.params.assets), event.block);
  v.save();

  let snap = getOrCreateDailySnapshot(v, event.block);
  snap.dailyWithdrawals = snap.dailyWithdrawals.plus(event.params.assets);
  snap.dailyNetFlow = snap.dailyNetFlow.minus(event.params.assets);
  snap.withdrawalCount = snap.withdrawalCount.plus(ONE_COUNT);
  snap.save();

  let m = getOrCreateProtocolMetric(event.block);
  m.totalTransactionCount = m.totalTransactionCount.plus(BigInt.fromI64(1));
  m.totalWithdrawals = m.totalWithdrawals.plus(event.params.assets);
  m.save();
}

/**
 * ERC-20 Transfer: keeps UserShare balances honest for peer-to-peer share
 * transfers (mint = from zero, burn = to zero; Deposit/Withdraw handlers already
 * cover the vault's own mint/burn, so only the transfer delta is applied when
 * neither side is the zero address — mint/burn cases are handled here too for
 * transfers the ERC-4626 events do not describe).
 */
export function handleTransfer(event: TransferEvent): void {
  let v = getOrCreateVault(event.block);
  let from = event.params.from;
  let to = event.params.to;
  let value = event.params.value;

  if (from != Address.zero()) {
    let user = getOrCreateUser(from, event.block);
    let share = getOrCreateUserShare(user, v, event.block);
    share.shares = share.shares.minus(value);
    if (share.shares < ZERO) share.shares = ZERO;
    share.isActive = share.shares > ZERO;
    share.valueUsd = share.shares.times(v.totalValueLocked).div(v.totalShares > ZERO ? v.totalShares : ONE_ETH);
    share.lastActivityBlock = event.block.number;
    share.lastActivityTimestamp = event.block.timestamp;
    share.save();
    user.save();
  }

  if (to != Address.zero()) {
    let user = getOrCreateUser(to, event.block);
    let share = getOrCreateUserShare(user, v, event.block);
    share.shares = share.shares.plus(value);
    share.isActive = share.shares > ZERO;
    share.valueUsd = share.shares.times(v.totalValueLocked).div(v.totalShares > ZERO ? v.totalShares : ONE_ETH);
    share.lastActivityBlock = event.block.number;
    share.lastActivityTimestamp = event.block.timestamp;
    share.save();
    user.save();
  }
}

/**
 * RebalanceAction events precede Rebalanced in the same transaction. Actions
 * accumulate into a RebalanceEvent keyed by transaction hash; the trailing
 * Rebalanced event finalises the totals (before-value comes from the TVL the
 * subgraph had tracked up to that block).
 */
export function handleRebalanceAction(event: RebalanceActionEvent): void {
  let v = getOrCreateVault(event.block);
  let id = event.transaction.hash.toHexString();
  let r = RebalanceEvent.load(id);
  if (r == null) {
    r = new RebalanceEvent(id);
    r.blockNumber = event.block.number;
    r.timestamp = event.block.timestamp;
    r.blockHash = event.block.hash;
    r.transactionHash = event.transaction.hash;
    r.logIndex = event.logIndex;
    r.vault = v.id;
    r.triggeredBy = event.transaction.from;
    r.totalValueBefore = v.totalValueLocked;
    r.totalValueAfter = v.totalValueLocked;
    r.valueChange = ZERO;
    r.assetsAdjusted = 0;
    r.allocationChanges = "[]";
    let g = gasInfo(event);
    r.gasCost = g[2];
    r.isAutomatic = false;
  }
  let entry =
    '{"asset":"' +
    event.params.asset.toHexString() +
    '","action":"' +
    event.params.action +
    '","amount":"' +
    event.params.amount.toString() +
    '","weightDiff":"' +
    event.params.weightDiff.toString() +
    '"}';
  if (r.allocationChanges == "[]") {
    r.allocationChanges = "[" + entry + "]";
  } else {
    r.allocationChanges = r.allocationChanges.slice(0, r.allocationChanges.length - 1) + "," + entry + "]";
  }
  r.assetsAdjusted += 1;
  r.save();
}

export function handleRebalanced(event: RebalancedEvent): void {
  let v = getOrCreateVault(event.block);
  let id = event.transaction.hash.toHexString();
  let r = RebalanceEvent.load(id);
  if (r == null) {
    r = new RebalanceEvent(id);
    r.blockNumber = event.block.number;
    r.timestamp = event.block.timestamp;
    r.blockHash = event.block.hash;
    r.transactionHash = event.transaction.hash;
    r.logIndex = event.logIndex;
    r.vault = v.id;
    r.triggeredBy = event.transaction.from;
    r.totalValueBefore = v.totalValueLocked;
    r.valueChange = ZERO;
    r.assetsAdjusted = 0;
    r.allocationChanges = "[]";
    let g = gasInfo(event);
    r.gasCost = g[2];
    r.isAutomatic = false;
  }
  r.totalValueAfter = event.params.totalAssets;
  r.valueChange = event.params.totalAssets.minus(r.totalValueBefore);
  r.logIndex = event.logIndex;
  r.save();

  // Sync vault TVL to the contract's own valuation and roll the daily snapshot.
  let delta = event.params.totalAssets.minus(v.totalValueLocked);
  let m = getOrCreateProtocolMetric(event.block);
  m.totalValueLocked = m.totalValueLocked.plus(delta);
  m.save();
  v.totalValueLocked = event.params.totalAssets;
  v.totalValueLockedUsd = event.params.totalAssets;
  v.rebalanceCount = v.rebalanceCount.plus(ONE_COUNT);
  v.save();

  let snap = getOrCreateDailySnapshot(v, event.block);
  snap.rebalanceCount = snap.rebalanceCount.plus(ONE_COUNT);
  snap.save();
}

export function handleStrategyUpdated(event: StrategyUpdatedEvent): void {
  let v = getOrCreateVault(event.block);

  // Deactivate the previous version, if any.
  let prev = VaultStrategy.load(v.id + "-current");
  let version = 1;
  if (prev != null) {
    version = prev.version + 1;
    prev.isActive = false;
    prev.save();
  }

  let strategy = new VaultStrategy(v.id + "-" + version.toString());
  strategy.vault = v.id;
  strategy.version = version;
  strategy.name = "Strategy v" + version.toString();
  let alloc = "[";
  for (let i = 0; i < event.params.newAssets.length; i++) {
    if (i > 0) alloc += ",";
    alloc +=
      '{"asset":"' +
      event.params.newAssets[i].toHexString() +
      '","weight":"' +
      event.params.newWeights[i].toString() +
      '"}';
    ensureAsset(event.params.newAssets[i], v, event.params.newWeights[i], event.block);
  }
  alloc += "]";
  strategy.targetAllocations = alloc;
  strategy.description = "On-chain target allocation: " + alloc;
  // No leverage exists in the protocol — these are truthful zeros, not defaults.
  strategy.riskLevel = "MEDIUM"; // risk class is an off-chain judgement; documented in README
  strategy.rebalanceThreshold = ZERO;
  strategy.rebalanceCooldown = ZERO;
  strategy.allowsLeverage = false;
  strategy.maxLeverage = ZERO;
  strategy.approvedAssets = alloc;
  strategy.activatedBlock = event.block.number;
  strategy.activatedAtTimestamp = event.block.timestamp;
  strategy.isActive = true;
  strategy.approvedBy = event.transaction.from;
  strategy.save();

  // Flip the pointer to the current version.
  let pointer = new VaultStrategy(v.id + "-current");
  pointer.vault = v.id;
  pointer.version = version;
  pointer.name = strategy.name;
  pointer.description = strategy.description;
  pointer.riskLevel = strategy.riskLevel;
  pointer.targetAllocations = strategy.targetAllocations;
  pointer.rebalanceThreshold = ZERO;
  pointer.rebalanceCooldown = ZERO;
  pointer.allowsLeverage = false;
  pointer.maxLeverage = ZERO;
  pointer.approvedAssets = strategy.approvedAssets;
  pointer.activatedBlock = strategy.activatedBlock;
  pointer.activatedAtTimestamp = strategy.activatedAtTimestamp;
  pointer.isActive = true;
  pointer.approvedBy = strategy.approvedBy;
  pointer.save();

  v.strategy = strategy.id;
  v.save();
}

function recordFee(event: ethereum.Event, amount: BigInt, kind: string, recipient: Bytes): void {
  let v = getOrCreateVault(event.block);
  let id = event.transaction.hash.toHexString() + "-" + event.logIndex.toString();
  let f = new FeeCollection(id);
  f.blockNumber = event.block.number;
  f.timestamp = event.block.timestamp;
  f.blockHash = event.block.hash;
  f.transactionHash = event.transaction.hash;
  f.logIndex = event.logIndex;
  f.vault = v.id;
  f.feeType = kind;
  f.amount = amount;
  f.amountUsd = amount;
  f.recipient = recipient;
  let c = VaultKeeper.bind(dataSourceAddress());
  let mgmt = c.try_managementFee();
  f.percentage = mgmt.reverted ? ZERO : mgmt.value;
  f.save();

  let m = getOrCreateProtocolMetric(event.block);
  m.totalFeesCollected = m.totalFeesCollected.plus(amount);
  m.save();

  let snap = getOrCreateDailySnapshot(v, event.block);
  snap.cumulativeFees = snap.cumulativeFees.plus(amount);
  snap.save();
}

export function handleFeesCollected(event: FeesCollectedEvent): void {
  recordFee(event, event.params.amount, "MANAGEMENT", event.params.recipient);
}

export function handleFeesSwept(event: FeesSweptEvent): void {
  recordFee(event, event.params.amount, "MANAGEMENT", event.params.recipient);
}

export function handleManagementFeeUpdated(event: ManagementFeeUpdatedEvent): void {
  let v = getOrCreateVault(event.block);
  v.managementFee = event.params.newFee;
  v.save();
}

export function handlePerformanceFeeUpdated(event: PerformanceFeeUpdatedEvent): void {
  let v = getOrCreateVault(event.block);
  v.performanceFee = event.params.newFee;
  v.save();
}

export function handlePauseStateChanged(event: PauseStateChangedEvent): void {
  let v = getOrCreateVault(event.block);
  v.status = event.params.paused ? "PAUSED" : "ACTIVE";
  v.save();

  let m = getOrCreateProtocolMetric(event.block);
  if (event.params.paused) {
    if (m.activeVaultCount > 0) m.activeVaultCount -= 1;
  } else {
    m.activeVaultCount += 1;
  }
  m.save();

  recordAuditLog(
    event.block,
    event,
    event.params.paused ? "PAUSE_TRIGGERED" : "PAUSE_LIFTED",
    "WARNING",
    event.transaction.from,
    v.vaultAddress,
    event.params.paused ? "Vault paused" : "Vault unpaused",
    ""
  );
}

export function handleEmergencyWithdraw(event: EmergencyWithdrawEvent): void {
  let v = getOrCreateVault(event.block);
  recordAuditLog(
    event.block,
    event,
    "EMERGENCY_WITHDRAWAL",
    "CRITICAL",
    event.transaction.from,
    event.params.receiver,
    "Emergency withdraw of " +
      event.params.amount.toString() +
      " of asset " +
      event.params.asset.toHexString(),
    '{"asset":"' + event.params.asset.toHexString() + '","amount":"' + event.params.amount.toString() + '"}'
  );
  // Cash left the vault: reflect it in TVL.
  bumpTvl(v, BigInt.zero().minus(event.params.amount), event.block);
  v.save();
}

export function handleKeeperUpdated(event: KeeperUpdatedEvent): void {
  recordAuditLog(
    event.block,
    event,
    "KEEPER_UPDATED",
    "INFO",
    event.transaction.from,
    event.params.newKeeper,
    "Keeper changed from " + event.params.oldKeeper.toHexString() + " to " + event.params.newKeeper.toHexString(),
    ""
  );
}

export function handlePriceFeedUpdated(event: PriceFeedUpdatedEvent): void {
  recordAuditLog(
    event.block,
    event,
    "PRICE_FEED_UPDATED",
    "INFO",
    event.transaction.from,
    event.params.newFeed,
    "Price feed changed from " + event.params.oldFeed.toHexString() + " to " + event.params.newFeed.toHexString(),
    ""
  );
}

export function handleOwnershipTransferred(event: OwnershipTransferredEvent): void {
  if (event.params.previousOwner == Address.zero()) return; // initial assignment
  let v = getOrCreateVault(event.block);
  v.managerAddress = event.params.newOwner;
  v.save();
  recordAuditLog(
    event.block,
    event,
    "OWNERSHIP_TRANSFERRED",
    "WARNING",
    event.params.previousOwner,
    event.params.newOwner,
    "Vault ownership transferred",
    ""
  );
}
