// price-feed.ts — PriceFeed dataSource mappings: oracle prices + breaker audit trail.

import { BigInt, Address, ethereum, dataSource } from "@graphprotocol/graph-ts";
import {
  PriceUpdated as PriceUpdatedEvent,
  CircuitBreakerTriggered as CircuitBreakerTriggeredEvent,
  CircuitBreakerReset as CircuitBreakerResetEvent,
  AssetRegistered as AssetRegisteredEvent,
} from "../generated/PriceFeed/PriceFeed";
import { Asset, MarketPrice, AuditLog } from "../generated/schema";
import { ERC20 } from "../generated/PriceFeed/ERC20";

function ensureAsset(addr: Address, block: ethereum.Block): Asset {
  let id = addr.toHexString();
  let a = Asset.load(id);
  if (a == null) {
    a = new Asset(id);
    a.symbol = "?";
    a.name = "?";
    a.decimals = 18;
    a.assetType = "EQUITY_TOKEN";
    // The schema requires a vault on every Asset; bind to the indexed vault.
    a.vault = dataSource.address().toHexString();
    a.currentBalance = BigInt.zero();
    a.currentBalanceUsd = BigInt.zero();
    a.targetWeight = BigInt.zero();
    a.currentWeight = BigInt.zero();
    a.minWeight = BigInt.zero();
    a.maxWeight = BigInt.zero();
    a.totalDeposited = BigInt.zero();
    a.totalWithdrawn = BigInt.zero();
    a.rebalanceCount = BigInt.zero();
    a.addedBlock = block.number;
    a.addedAtTimestamp = block.timestamp;
    let erc20 = ERC20.bind(addr);
    let sym = erc20.try_symbol();
    if (!sym.reverted) a.symbol = sym.value;
    let nm = erc20.try_name();
    if (!nm.reverted) a.name = nm.value;
    let dec = erc20.try_decimals();
    if (!dec.reverted) a.decimals = dec.value;
    if (a.symbol.indexOf("USD") >= 0) a.assetType = "STABLECOIN";
    a.save();
  }
  a.lastUpdatedBlock = block.number;
  a.lastUpdatedAtTimestamp = block.timestamp;
  a.save();
  return a;
}

/**
 * PriceUpdated carries no source-type tag, so the row is marked CHAINLINK —
 * the protocol's primary source (the README documents this assumption and the
 * fact that a mixed Chainlink/Pyth aggregate cannot be attributed per-event).
 */
export function handlePriceUpdated(event: PriceUpdatedEvent): void {
  let asset = ensureAsset(event.params.asset, event.block);

  let id = asset.id + "-" + event.params.updatedAt.toString() + "-" + event.logIndex.toString();
  let p = MarketPrice.load(id);
  if (p == null) {
    p = new MarketPrice(id);
  }
  p.asset = asset.id;
  p.priceUsd = event.params.price;
  p.priceNative = event.params.price;
  // Confidence arrives as an integer confidence level from the aggregator;
  // clamp to the schema's 0-100 range.
  let conf = event.params.confidence;
  if (conf > BigInt.fromI64(100)) conf = BigInt.fromI64(100);
  p.confidence = conf.toI32();
  p.source = "CHAINLINK";
  p.blockNumber = event.block.number;
  p.timestamp = event.params.updatedAt;
  p.oracleRoundId = event.logIndex;
  p.save();
}

export function handleCircuitBreakerTriggered(event: CircuitBreakerTriggeredEvent): void {
  ensureAsset(event.params.asset, event.block);
  let id = event.transaction.hash.toHexString() + "-" + event.logIndex.toString();
  let log = new AuditLog(id);
  log.blockNumber = event.block.number;
  log.timestamp = event.block.timestamp;
  log.blockHash = event.block.hash;
  log.transactionHash = event.transaction.hash;
  log.logIndex = event.logIndex;
  log.action = "CIRCUIT_BREAKER_TRIGGERED";
  log.severity = "CRITICAL";
  log.actor = Address.zero();
  log.target = event.params.asset;
  log.metadata =
    '{"oldPrice":"' +
    event.params.oldPrice.toString() +
    '","newPrice":"' +
    event.params.newPrice.toString() +
    '","deviationBps":"' +
    event.params.deviationBps.toString() +
    '"}';
  log.description =
    "Oracle circuit breaker tripped for " +
    event.params.asset.toHexString() +
    " at " +
    event.params.deviationBps.toString() +
    " bps deviation";
  log.save();
}

export function handleCircuitBreakerReset(event: CircuitBreakerResetEvent): void {
  ensureAsset(event.params.asset, event.block);
  let id = event.transaction.hash.toHexString() + "-" + event.logIndex.toString();
  let log = new AuditLog(id);
  log.blockNumber = event.block.number;
  log.timestamp = event.block.timestamp;
  log.blockHash = event.block.hash;
  log.transactionHash = event.transaction.hash;
  log.logIndex = event.logIndex;
  log.action = "CIRCUIT_BREAKER_RESET";
  log.severity = "WARNING";
  log.actor = event.params.by;
  log.target = event.params.asset;
  log.metadata = null;
  log.description = "Oracle circuit breaker reset for " + event.params.asset.toHexString();
  log.save();
}

export function handleAssetRegistered(event: AssetRegisteredEvent): void {
  ensureAsset(event.params.asset, event.block);
}
