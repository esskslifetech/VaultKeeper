// automation.ts — Automation dataSource mappings: keeper health as an audit trail.

import { BigInt, Address, ethereum } from "@graphprotocol/graph-ts";
import {
  UpkeepExecuted as UpkeepExecutedEvent,
  ErrorRecorded as ErrorRecordedEvent,
  EmergencyWithdrawExecuted as EmergencyWithdrawExecutedEvent,
  FeeSweepExecuted as FeeSweepExecutedEvent,
  PauseStateChanged as PauseStateChangedEvent,
} from "../generated/Automation/Automation";
import { AuditLog } from "../generated/schema";
import { getOrCreateProtocolMetric } from "./vault";

// NOTE: `target`/`metadata` are deliberately non-nullable parameters —
// assigning a nullable *parameter* into an entity field crashes the
// AssemblyScript compiler this subgraph builds with, so nullability is
// resolved locally instead.
function audit(
  ev: ethereum.Event,
  action: string,
  severity: string,
  actor: Address,
  target: Address,
  description: string,
  metadata: string
): void {
  let id = ev.transaction.hash.toHexString() + "-" + ev.logIndex.toString();
  let log = AuditLog.load(id);
  if (log == null) {
    log = new AuditLog(id);
    log.blockNumber = ev.block.number;
    log.timestamp = ev.block.timestamp;
    log.blockHash = ev.block.hash;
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

/** Only failed upkeeps are recorded — a success-per-upkeep trail would drown the signal. */
export function handleUpkeepExecuted(event: UpkeepExecutedEvent): void {
  if (!event.params.success) {
    audit(
      event,
      "UPKEEP_FAILED",
      "WARNING",
      event.transaction.from,
      Address.zero(),
      "Automation upkeep failed with trigger bitmask " + event.params.triggerBitmask.toString(),
      '{"gasUsed":"' + event.params.gasUsed.toString() + '","timestamp":"' + event.params.timestamp.toString() + '"}'
    );
    let m = getOrCreateProtocolMetric(event.block);
    m.save();
  }
}

export function handleErrorRecorded(event: ErrorRecordedEvent): void {
  audit(
    event,
    "AUTOMATION_ERROR",
    "WARNING",
    event.transaction.from,
    Address.zero(),
    "Automation error: " + event.params.error,
    '{"timestamp":"' + event.params.timestamp.toString() + '"}'
  );
}

export function handleAutomationEmergencyWithdraw(event: EmergencyWithdrawExecutedEvent): void {
  audit(
    event,
    "EMERGENCY_WITHDRAWAL",
    "CRITICAL",
    event.transaction.from,
    event.params.target,
    "Automation emergency withdraw of " +
      event.params.amount.toString() +
      " of " +
      event.params.asset.toHexString() +
      " to " +
      event.params.target.toHexString(),
    '{"asset":"' + event.params.asset.toHexString() + '","amount":"' + event.params.amount.toString() + '"}'
  );
}

export function handleFeeSweepExecuted(event: FeeSweepExecutedEvent): void {
  audit(
    event,
    "FEE_SWEPT",
    "INFO",
    event.transaction.from,
    Address.zero(),
    "Automation swept " + event.params.amount.toString() + " in fees",
    '{"timestamp":"' + event.params.timestamp.toString() + '"}'
  );
}

export function handleAutomationPauseStateChanged(event: PauseStateChangedEvent): void {
  audit(
    event,
    event.params.paused ? "AUTOMATION_PAUSED" : "AUTOMATION_UNPAUSED",
    "WARNING",
    event.transaction.from,
    Address.zero(),
    "Automation paused: " + event.params.reason,
    ""
  );
}
