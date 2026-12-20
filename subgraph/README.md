# VaultKeeper Subgraph

Indexing layer for the VaultKeeper protocol: vault lifecycle, async request
queue, rebalance execution, fee accounting, oracle prices and keeper health —
as first-class, queryable entities.

## Status

- `graph codegen` ✔ · `graph build` ✔ (graph-cli 0.87 / graph-ts 0.35)
- **Not yet deployed** — this sandbox has no graph-node/IPFS/Postgres (see
  *Limitations*). The manifest defaults target the local Anvil deployment
  (chain 31337); edit the addresses below before deploying anywhere else.

## Layout

```
subgraph/
├── subgraph.yaml        # manifest: 3 dataSources (VaultKeeper, PriceFeed, Automation)
├── schema.graphql       # 18 entities (source of truth for all types)
├── abis/                # ABI snapshots exported from the contracts
│   ├── VaultKeeper.json #   forge inspect VaultKeeper abi --json
│   ├── PriceFeed.json   #   forge inspect PriceFeed abi --json
│   ├── Automation.json  #   forge inspect Automation abi --json
│   └── ERC20.json       #   minimal balance/symbol/decimals view ABI
├── src/
│   ├── vault.ts         # deposits, withdrawals, transfers, rebalances, fees,
│   │                    #   strategy updates, pause/emergency, ownership
│   ├── price-feed.ts    # PriceUpdated → MarketPrice, breaker tripped/reset
│   └── automation.ts    # failed upkeeps, keeper errors, sweeps → AuditLog
└── build/               # graph build output (git-ignored)
```

## Configure addresses & network

`subgraph.yaml` data sources each carry `network` + `address` + `startBlock`.
After every deploy, update them from `contracts/deployments/<chainId>.json`:

| key in manifest | source field |
|---|---|
| `address` (VaultKeeper) | `vault` |
| `address` (PriceFeed) | `priceFeed` |
| `address` (Automation) | `automation` |
| `startBlock` | block of the deploy tx (broadcast receipt) |

Defaults currently: `network: mainnet` (placeholder — change to your graph-node's
network name, e.g. `mainnet`, `sepolia`, `localhost`), `startBlock: 0`.

```bash
npm install
npm run codegen     # regenerate generated/ from schema + ABIs
npm run build       # compile to WASM
# with a local graph-node + IPFS + Postgres running:
npm run deploy-local   # graph create --node ... && graph deploy --node ...
# hosted/studio:
#   graph deploy --studio <subgraph-slug>
```

## Entities actually populated

| Entity | Source event(s) |
|---|---|
| `Vault` | created on first touch; balances maintained by Deposit/Withdraw/Transfer/Rebalance |
| `User` / `UserShare` | `Deposit`, `Withdraw`, `Transfer` |
| `Deposit` / `Withdrawal` | `Deposit`, `Withdraw` (plus matching `Transfer` for the share leg) |
| `Strategy` / `VaultStrategy` | `StrategyUpdated` (every change creates a new versioned row; `VaultStrategy.current` points at the latest) |
| `Asset` | strategy legs + `ensureAsset` on first balance/price touch |
| `AssetBalance` | per-user share of each leg, recomputed on Deposit/Withdraw/Transfer/Rebalance |
| `RebalanceEvent` | `RebalanceAction` (step entries) finalized by the trailing `Rebalanced` |
| `ProtocolMetric` | singleton `"protocol"` row, maintained across handlers |
| `VaultDailySnapshot` / `UserDailySnapshot` | calendar-day rows keyed `{vault}-{YYYY-MM-DD}` / `{user}-{YYYY-MM-DD}` |
| `MarketPrice` | `PriceUpdated` |
| `FeeCollection` | `FeesCollected` + `FeesSwept` |
| `DepositRequest` / `RedemptionRequest` / `Claim` | ERC-7540 layer: `DepositRequest`, `RedeemRequest`, `DepositRequestFulfilled`, `RedeemRequestFulfilled` — indexed on the *same* VaultKeeper dataSource, so they populate only when the deployed vault is an `AsyncVaultKeeper` (plain `VaultKeeper` never emits them). Aggregate mode reuses `requestId = 0`; a new request resets the row to `PENDING`. |
| `AuditLog` | pause changes, emergency withdraw, keeper/feed/ownership changes, circuit breaker, failed upkeeps, automation errors/sweeps, async operator set/revoke, fulfillment-mode changes |
| `YieldDistribution`, `ContractUpgrade`, `GovernanceProposal`, `Reward` | **not populated** — the contracts emit no corresponding events (schema reserved for future upgrades) |

## Example queries

**Vault state + latest price per asset**

```graphql
{
  vault(id: "0xYOUR_VAULT") {
    name
    symbol
    totalShares
    totalValueLocked
    depositCount
    withdrawalCount
    rebalanceCount
    managementFee
    performanceFee
    paused
    assets {
      symbol
      currentBalanceUsd
      targetWeight
    }
  }
  marketPrices(first: 10, orderBy: timestamp, orderDirection: desc) {
    asset { symbol }
    priceUsd
    timestamp
  }
}
```

**Deposit history for one user**

```graphql
{
  user(id: "0xUSER") {
    depositCount
    withdrawalCount
    totalDeposited
    totalWithdrawn
    shares { vault { id } shares depositedAmount }
  }
  deposits(where: { user: "0xUSER" }, orderBy: timestamp, orderDirection: desc) {
    amount
    shares
    isFirstDeposit
    pricePerShare
    timestamp
    transactionHash
  }
}
```

**Rebalance trail**

```graphql
{
  rebalanceEvents(first: 20, orderBy: timestamp, orderDirection: desc) {
    rebalanceId
    status
    totalValueBefore
    totalValueAfter
    allocationChanges
    rebalancer
    timestamp
    transactionHash
  }
}
```

**Daily activity**

```graphql
{
  vaultDailySnapshots(
    first: 30
    orderBy: date
    orderDirection: desc
    where: { vault: "0xYOUR_VAULT" }
  ) {
    date
    newDeposits
    newWithdrawals
    netFlow
    tvlUsd
    activeUsers
  }
}
```

**Security/ops audit trail**

```graphql
{
  auditLogs(first: 50, orderBy: timestamp, orderDirection: desc) {
    action
    severity
    actor
    target
    description
    transactionHash
    blockNumber
  }
}
```

## Caveats & honest limitations

- **`amountUsd` is not USD.** The Deposit/Withdrawal rows store raw deposit-asset
  base units (e.g. `10_000_000` for 10,000 USDC-6) in the `amountUsd` field,
  because the contracts' events carry no USD value. Cross-check with the asset's
  `decimals`; a true USD figure requires an FX/price lookup at query time.
- **`gasUsed` on Deposit/Withdrawal is `0`** — `TransactionReceipt` is not
  available to mappings; `gasPrice` is populated from the transaction.
- **No APY fields are populated** (`apy30d/90d/365d` stay `0`) — deriving APY
  needs historical NAV series math that the mappings intentionally skip.
- **`MarketPrice.source` assumes Chainlink** — `PriceUpdated` does not tag the
  aggregator type; a mixed Chainlink/Pyth deployment cannot be attributed
  per-event without a contract change.
- **Event timestamps are block timestamps**, not wall-clock index time; daily
  snapshots use the chain's UTC calendar days.
- **`Vault.currentVaultCount`** is incremented once per newly-seen vault
  (protocol-wide singleton in `ProtocolMetric` is authoritative).
- Reorg handling relies on graph-node's automatic reorg handling of block
  pointers; no custom `REORG` entities are written (the schema's `reorgCount`
  stays `0`).

## Development notes

- The AssemblyScript compiler shipped with graph-cli crashes on assigning a
  nullable **function parameter** into an entity field (`if (p != null)
  e.f = p;`). All helpers here pass non-nullable `Address`/`Bytes`/`string`
  parameters instead (`Address.zero()` / `""` as sentinels) — keep that style
  when adding handlers.
- Vault counters (`depositCount`, `withdrawalCount`, `rebalanceCount`,
  `totalDepositors`, daily snapshot counters) are `BigInt!` in the schema — use
  `BigInt.zero()` / `.plus(ONE_COUNT)`, not `0` / `+= 1` (User/UserShare
  counters are `Int!` and do use plain integers).
- ABI files are checked in so builds are reproducible; re-export them with
  `forge inspect <Contract> abi --json > subgraph/abis/<Contract>.json` after
  contract changes, then `npm run codegen && npm run build`.
