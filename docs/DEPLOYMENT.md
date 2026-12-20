# VaultKeeper — Deployment Runbook

This document is the operational companion to [`../README.md` §4](../README.md). It covers the
two deployment modes of `contracts/script/Deploy.s.sol`, the exact commands, the built-in
validation, and the post-deploy checklist that was executed while writing this runbook.

> **Status of this runbook (2026-12-20):** every command in §2 and §3 was executed and
> verified against local Anvil chains as part of the deep-testing pass. **No mainnet (or any
> public-network) broadcast has been performed** — see §6.

---

## 1. Deployment modes

| Mode | Trigger | What gets deployed |
|---|---|---|
| **Local demo stack** | `block.chainid == 31337` | Mock USDC (6 dp), two mock equities (18 dp), `MockPriceFeed` (seeded 200/300), `MockSwapRouter` (seeded pairs + funded inventory), `VaultKeeper`, `Automation`, keeper wiring |
| **Production wiring** | any other chain id | `VaultKeeper` + `Automation` + keeper wiring **only** — deposit asset, price feed, swap venue and strategy legs come from the environment and must already exist on-chain |

There is no third path: **off chain id 31337 the script never deploys a mock.** If any
environment address has no code, the script reverts before signing anything
(`Deploy: <LABEL> has no code`).

### Environment variables

| Variable | Required | Default | Meaning |
|---|---|---|---|
| `PRIVATE_KEY` | **yes** | — | Deployer key. Use a dedicated deployment key; never a key stored in the repo (`.env` is git-ignored). |
| `VAULT_NAME` | no | `VaultKeeper` | ERC-4626 vault name |
| `VAULT_SYMBOL` | no | `VKP` | ERC-4626 vault symbol |
| `REBALANCE_INTERVAL` | no | `3600` | Automation upkeep interval (seconds) |
| `MANIFEST_PATH` | no | `deployments/<chainId>.json` | Where the address manifest is written |
| `DEPOSIT_ASSET` | prod only | — | Address of the ERC-20 deposit asset (must have code) |
| `PRICE_FEED` | prod only | — | Address implementing `IStockPriceFeed` (must have code) |
| `SWAP_ROUTER` | prod only | — | Address implementing `IUniswapV3SwapRouter` (must have code) |
| `STRATEGY_ASSET_1` / `STRATEGY_ASSET_2` | prod only | — | Strategy legs (must have code, must differ from each other and from the deposit asset) |
| `STRATEGY_WEIGHT_1` / `STRATEGY_WEIGHT_2` | prod only | — | Basis-point weights; must sum to 10 000 with each ≤ 9 000 |
| `AUTOMATION_FORWARDER` | no | `address(0)` | Chainlink Automation forwarder, if used |

Configuration mistakes fail fast **in the script, before broadcast**:

- `Deploy: DEPOSIT_ASSET has no code` (and the same for every other address)
- `Deploy: weights must sum to 10000 with each leg <= 9000`
- `Deploy: strategy legs must differ`
- `Deploy: strategy legs must differ from the deposit asset`

---

## 2. Local deployment (Anvil) — verified

```bash
# terminal 1
anvil --host 0.0.0.0 --port 8545

# terminal 2 (anvil account #0 — LOCAL ONLY, it is public knowledge)
cd contracts
PRIVATE_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
  forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
```

Result (executed 2026-12-20): all eight contracts deployed, manifest written to
`contracts/deployments/31337.json` (git-ignored as local noise), broadcast record under
`contracts/broadcast/Deploy.s.sol/31337/` (also git-ignored).

### Smoke test — full lifecycle, executed against that deployment

```bash
RPC=http://127.0.0.1:8545
PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
VAULT=0xa82fF9aFd8f496c3d6ac40E2a0F282E47488CFc9   # from deployments/31337.json
USDC=0x4ed7c70F96B99c776995fB64377f0d4aB3B0e1C1
ME=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266

cast call $VAULT "name()(string)"                       # "VaultKeeper"
cast call $VAULT "asset()(address)"                     # $USDC
cast send $USDC "mint(address,uint256)" $ME 10000000000 --private-key $PK --rpc-url $RPC
cast send $USDC "approve(address,uint256)" $VAULT 10000000000 --private-key $PK --rpc-url $RPC
cast send $VAULT "deposit(uint256,address)" 10000000000 $ME --private-key $PK --rpc-url $RPC
cast send $VAULT "rebalance()" --private-key $PK --rpc-url $RPC
cast call $VAULT "totalAssets()(uint256)"               # 9999999999 (1 unit of venue rounding)
cast call $VAULT "strategyBreakdown()((address,uint256,uint256,uint256,uint256)[])"
#   → 5000/4999 bps actual, ~$5,000 per leg
SHARES=$(cast call $VAULT "balanceOf(address)(uint256)" $ME --rpc-url $RPC | cut -d' ' -f1)
cast call $VAULT "previewRedeem(uint256)(uint256)" $SHARES --rpc-url $RPC   # 9999999999
cast send $VAULT "redeem(uint256,address,address)" $SHARES $ME $ME --private-key $PK --rpc-url $RPC
cast call $VAULT "totalSupply()(uint256)"               # 0 — clean exit, no stranded funds
```

Observed: deposit 10,000.00 USDC → 1e16 shares → rebalance split the book 50/50 at oracle
prices → full redeem returned 9,999.999999 USDC (the single unit of mock-venue rounding,
documented as a dust-liveness note in the audit report) with the vault left at exactly zero
assets and zero shares.

---

## 3. Production deployment — wiring, validation, dry verification

Production mode was exercised end-to-end on a second local chain (`--chain-id 999`) with
stand-in contracts, to prove the env-driven path itself:

1. **Negative test A** — env address without code → `Deploy: DEPOSIT_ASSET has no code`,
   no transaction signed.
2. **Negative test B** — weights 6000 + 3000 → `Deploy: weights must sum to 10000 with
   each leg <= 9000`, no transaction signed.
3. **Positive test** — five real (stand-in) contracts supplied via env → vault + automation
   deployed, keeper wired, manifest `deployments/999.json` written with the env-supplied
   addresses (the throwaway stand-in script was deleted afterwards).

### Pre-deploy requirements (production)

1. **Deposit asset** — audited ERC-20, ≤ 36 decimals, with the liquidity the vault will
   actually move.
2. **Price feed** — a live `IStockPriceFeed` implementation (the repository's `PriceFeed`
   aggregator, or a compatible adapter). Before deploying the vault:
   - `registerAsset()` for every strategy leg,
   - `addSource()` (Chainlink/Pyth) with sensible weights,
   - `updatePrice()` so the constructor's leg validation sees fresh prices,
   - `stalenessThreshold()` chosen for the venue's heartbeat,
   - hand `oracleManager` to the ops multisig (`setOracleManager`).
3. **Swap venue** — a real Uniswap V3 `SwapRouter` (or compatible `exactInputSingle`
   implementation) with a deep enough pool for the vault's expected size; configure
   `setFeeTierOverride` per leg if the default 0.30 % tier is wrong for the pool.
4. **Keys** — deployer key funded, ideally a hardware wallet / CI signer whose key never
   touches disk; the owner is set to the deployer at construction, so immediately plan the
   `Ownable2Step` transfer to the governance multisig (§5).
5. **Gates green** — `forge build && forge test && forge fmt --check src test script`
   (159 tests at the time of writing).

### Command

```bash
cd contracts
PRIVATE_KEY=… \
DEPOSIT_ASSET=0x… PRICE_FEED=0x… SWAP_ROUTER=0x… \
STRATEGY_ASSET_1=0x… STRATEGY_WEIGHT_1=6000 \
STRATEGY_ASSET_2=0x… STRATEGY_WEIGHT_2=4000 \
AUTOMATION_FORWARDER=0x… \
forge script script/Deploy.s.sol --rpc-url $MAINNET_RPC_URL --broadcast \
  --verify --etherscan-api-key $ETHERSCAN_KEY
```

`--verify` is strongly recommended: an unverifiable vault cannot be independently audited
on-chain later.

---

## 4. Post-deploy checklist

Run this immediately after any deployment (local, testnet, or mainnet):

- [ ] Manifest exists at `deployments/<chainId>.json` and every address has code
      (`cast code <addr>`).
- [ ] `cast call $VAULT "name()(string)"` / `"asset()(address)"` / `"decimals()(uint8)"`
      match the intent.
- [ ] `cast call $VAULT "keeper()(address)"` equals the `Automation` address from the
      manifest (the script wires this; a missing wiring shows up as `Unauthorized("KEEPER")`
      on the first upkeep).
- [ ] `cast call $VAULT "strategy()((address[],uint256[]))"` lists the intended legs and
      weights (sum 10 000).
- [ ] `cast call $VAULT "priceFeed()(address)"` and `"uniRouter()(address)"` match the env
      that was deployed with.
- [ ] Oracle serves fresh prices for both legs
      (`cast call $PRICE_FEED "getPrice(address)(uint256)" <leg>` — a `PriceStale` revert
      means heartbeat/`updatePrice` is not wired yet).
- [ ] Testnet smoke test: mint → approve → deposit → rebalance → previewRedeem → redeem,
      exactly as in §2. Every step must succeed and the final `totalSupply()` must return
      to 0 for a full exit.
- [ ] Register the Chainlink Automation upkeep for `Automation` (or run the keeper binary
      for the alternative mode) and watch one upkeep succeed end-to-end.
- [ ] Set fees deliberately (`setManagementFee` / `setPerformanceFee` / `setFeeSweepInterval`)
      and confirm `feesSweepDue()` behaves as expected after a time warp on testnet.
- [ ] Transfer ownership with `transferOwnership` → `acceptOwnership` (Ownable2Step) to the
      governance multisig; verify `owner()` after acceptance.
- [ ] File the manifest + broadcast record in version control (they are tracked by design
      for non-31337 chains).

---

## 5. Operational runbook

| Situation | Action |
|---|---|
| Oracle circuit breaker tripped (`CircuitBreakerActive`) | Investigate the deviation; `resetCircuitBreaker(asset)` once the source recovers, or `overridePrice(asset, price, reason)` as the governance escape hatch (logged on-chain). |
| Price stale (`StalePrice`) | Fix the source heartbeat; the vault refuses to value legs off old prints by design — do not work around it. |
| Rebalance failing with `Unauthorized("KEEPER")` | `keeper()` was not set or was overwritten; re-run `setKeeper(automation)` from the owner. |
| Need to rescue stuck strategy funds | Owner/keeper `emergencyWithdraw(token, amount, to)` — capped at cash minus ring-fenced liabilities (fees + all async request buckets), so claimants stay covered. |
| Incident pause | `pause()` / `unpause()` from the pauser role; deposits, exits and requests gate on `whenNotPaused`. |
| Fee sweep | Permissionless `sweepFees()` once `feesSweepDue()`; pays the fee recipient and resets the interval. |
| Upgrading parameters | All setters are owner-gated and emit events; log every change in the ops runbook. |

---

## 6. Limitations (deliberate, stated honestly)

- **No public-network broadcast has been performed.** Mainnet deployment needs explicit
  key/RPC setup and an explicit go-ahead; this pass did not have either, and the sandbox
  network allowlist does not include public RPC hosts — so live-fork test suites remain
  skipped (`XStocksFork.t.sol`) rather than bypassed.
- The **production path was validated on a local chain with stand-in contracts**; the
  contracts' real behaviour on a public network (gas prices, Chainlink heartbeats, real pool
  depth) is out of scope for a local runbook and belongs in a testnet rehearsal first:
  repeat §3 with a Sepolia/Amoy deployment before considering mainnet.
- The local demo stack uses `MockSwapRouter`, which enforces `amountOutMinimum` exactly
  like Uniswap does but fills at configured pair prices — it validates wiring and slippage
  accounting, not pool mechanics.
