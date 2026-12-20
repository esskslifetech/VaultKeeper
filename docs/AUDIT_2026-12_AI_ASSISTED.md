# VaultKeeper — AI-Assisted Security Review

**Report date:** 2026-12-20 · **Repository:** `esskslifetech/VaultKeeper` · **Branch:**
`arena/e8232d6e-vaultkeeper` · **Contracts:** Solidity 0.8.28 (via-IR), OpenZeppelin v5.6.1
(vendored)

> ## ⚠️ Independence disclosure
>
> This report was produced with AI assistance as part of an automated engineering pass over the
> repository. It is **not an independent audit** and carries **no auditor sign-off**. A true
> independent security audit requires a separate, qualified human reviewer (or firm) with no
> stake in the code, working under their own engagement and methodology. Treat this document as
> an internal, AI-assisted review record — a useful input to an independent audit, never a
> substitute for one. **Do not deploy real funds on the strength of this report.**

---

## 1. Scope

**In scope (contracts):**

| Contract | Reviewed focus |
|---|---|
| `src/VaultKeeper.sol` | ERC-4626 surface, weighted strategy & NAV math, rebalance/slippage path, fee accrual & sweep, share-transfer policy, pause/emergency paths, async request/claim accounting (reserved cash) |
| `src/AsyncVaultKeeper.sol` | ERC-7540 request → fulfill → claim lifecycle, operator/allowance matrix, NAV-exclusion accounting, pricing asymmetry (redeem at request, deposit at claim) |
| `src/PriceFeed.sol` | Multi-source weighted median, staleness/freshness policy, clock skew, circuit breaker lifecycle, Pyth/Chainlink normalisation |
| `src/Automation.sol` | Keeper authorisation, trigger-bit decoding, breaker trip/reset, error recording, fee-sweep & emergency upkeep paths |
| `src/XStocksMarket.sol`, `src/XStockIntegration.sol` | Real-market adapter (as reviewed — both remain **unwired** by the vault and the deploy script) |
| `script/Deploy.s.sol` | Two-mode deployment (local mock demo vs env-wired production), fail-fast validation, manifest output |
| `subgraph/` | **Added this pass:** manifest, mappings and build (code-review level only — not fuzzed) |
| `web/` | **Added this pass:** type-checked and production-built; not a security-reviewed component |

**Out of scope:** vendored dependencies (`contracts/lib`, incl. OpenZeppelin — assumed as
upstream-audited), off-chain keeper operations, frontend supply-chain, subgraph hosting
security.

## 2. Methodology

1. **Pre-launch source review** — the independent SFS-Labs review
   (`VaultKeeper_PreLaunch_Review`, rev 3, baseline `020a662`) produced findings
   **VK-H01 … VK-L06** plus observations **VK-N01 … VK-N06**. All findings were fixed in this
   repository and pinned by regressions (§3).
2. **Static analysis** — Slither 0.11.6 over the repo: **358 raw results, 0 new actionable
   findings** after triage (detector noise and already-fixed items classified).
3. **Dynamic analysis — 159-test Foundry suite** with no network dependency:
   - unit/regression suites for every historical finding;
   - **adversarial suite** (10 tests): reentrancy via ERC-20 hooks, oracle manipulation
     boundaries (1e40 cap, future-dated rounds, 37-decimal assets), fuzzed deposit/preview
     round-trips;
   - **real-world-data suite** (4 tests): AAPL 259.65 / MSFT 498.30 book, 90-day lifecycle with
     fee drift ≤ 2 %, exit ≤ preview, −12 % crash with `cash ≥ owed`;
   - **invariant suites** (8 tests, `runs=64`, `depth=40`, `fail_on_revert=false` with explicit
     violation counters): async `cash ≥ all four request buckets`, shortfall bounded by accrued
     fees, sync round-trip/NAV equality, post-exit `cash ≥ accrued`.
4. **Deployment testing** — the deploy script executed against two live Anvil nodes:
   chain **31337** (full mock demo + lifecycle smoke test) and chain **999** (production env
   path: two negative cases + one positive case) — evidence in §5.
5. **Interface builds** — subgraph `graph codegen` + `graph build` green; web `tsc -b` +
   `vite build` green.

## 3. Findings from the SFS-Labs review — all fixed

Every finding below is fixed in the current tree and covered by `test_review_*` regressions
(22 unique tests).

| ID | Severity | Summary | Status | Regression coverage (examples) |
|---|---|---|---|---|
| VK-H01 | High | Future-dated oracle observations accepted beyond permitted clock skew | ✅ Fixed | `test_review_h01_future_observation_is_rejected_beyond_skew`, `test_review_oldChainlinkRoundMustNotBecomeFresh`, `test_review_pythSourceAgeMustSurviveCacheAdoption` |
| VK-H02 | High | Emergency withdrawal could touch cash reserved for pending/claimable requests | ✅ Fixed | `test_review_h02_emergency_withdraw_cannot_touch_reserved_cash`, `test_review_asyncDepositLimitTracksClaimableAssets`, `test_review_depositCashCannotBeCountedAsSeparatePosition` |
| VK-L01 | Low | Automation breaker: empty work advanced the breaker; stale-only submissions and unknown trigger bits mishandled; success did not reset after failure | ✅ Fixed | `test_review_l01_empty_work_does_not_advance_the_breaker`, `…stale_only_submission_records_miss_without_counter`, `…success_resets_breaker_after_prior_failure`, `…unknown_trigger_bits_revert_without_tripping_breaker` |
| VK-L04 | Low | Liquidation gate not re-checked at execution; floorless liquidation of unusable quotes | ✅ Fixed | `test_review_l04_liquidation_gate_is_enforced_at_execution`, `…position_liquidatability_rechecked_at_execution`, `…unusable_quote_skips_instead_of_floorless_liquidation` |
| VK-L05 | Low | High-index positions unreachable across upkeeps | ✅ Fixed | `test_review_l05_high_index_positions_are_reachable_across_upkeeps` |
| VK-L06 | Low | Zero-decimal asset valuation inexact | ✅ Fixed | `test_review_l06_zero_decimal_asset_valuation_is_exact` |
| Remaining review findings in the H…L range | High → Low | Preview bounds must hold within the same transaction (redeem/withdraw), strategy migration must preserve NAV, elapsed fees must settle on redeem requests, unchanged-market requests stay covered (control) | ✅ Fixed | `test_review_redeemPreviewMustBoundAssetsInSameTransaction`, `test_review_withdrawPreviewMustBoundSharesInSameTransaction`, `test_review_strategyMigrationPreservesExistingNAV`, `test_review_redeemRequestSettlesElapsedFees`, `test_review_unchangedMarketRequestsRemainCovered_control` |

**Observations VK-N01 … VK-N06** (authority graph, exit-cost bearer, oracle quorum of one,
freshness policy, self-fulfilment, configuration assumptions) are documented ownership/design
decisions in README §10 — they remain open by design and are restated in §6 below.

## 4. Deep-test phase results (this pass)

**Gate results (all green):**

| Gate | Result |
|---|---|
| `forge build` | ✅ |
| `forge test` | ✅ **159 passed, 0 failed, 15 skipped** (skips = mainnet-fork suites) |
| `forge fmt --check src test script` | ✅ exit 0 |
| `forge lint src test` | ✅ 0 findings (pre-existing `Unknown lint ID: calls-loop` stderr note) |
| `graph codegen && graph build` (subgraph) | ✅ |
| `tsc -b && vite build` (web) | ✅ |
| Slither 0.11.6 (prior pass) | ✅ 358 raw / 0 new actionable |

**No new contract-level defects** were found by the adversarial, invariant and real-world-data
suites; the phase hardened the test harness itself. Verification notes that shaped the final
test design (worth knowing when reading the suites):

- `cash ≥ accrued` is **not** a valid post-condition after a rebalance (fees are assessed
  lazily); the sound form asserted is `cashAfter ≥ min(cashBefore, accruedAfter)`.
- Venue dust: sub-unit books make a faithful `minOut` swap revert — the harness prevents dust
  via ≥ $1 leg minimums and ≥ 7-day warps, and tolerates only the mock router's two explicit
  dust-revert strings (counted via violation counters because `fail_on_revert=false` swallows
  bare `require`s).
- Async core invariant: **`cash ≥ Σ` (super + pending deposits + claimable deposits + pending
  redeems + claimable redeems)** — `_reservedCash()`.

## 5. Deployment & runtime testing (this pass)

`script/Deploy.s.sol` was rewritten into two explicit modes and **executed**, not just
compiled:

| Case | Environment | Result |
|---|---|---|
| Local mock demo (chainid 31337) | Anvil, well-known key | ✅ deploys mock USDC(6) + 2 equity tokens + seeded PriceFeed + funded router + vault + Automation, wires keeper; manifest written with `depositAsset/asset1/asset2` |
| Lifecycle smoke (31337) | cast + forge script | ✅ deposit 10,000e6 → 1e16 shares → rebalance 5000/4999 bps → previewRedeem → full redeem → vault `0/0`, user +9999999999 |
| Production path, negative A | chain 999, `DEPOSIT_ASSET` = EOA | ✅ reverts `Deploy: DEPOSIT_ASSET has no code` |
| Production path, positive | chain 999, stand-ins pre-deployed, env-wired | ✅ deploys vault + Automation; manifest written |
| Production path, negative B | chain 999, weights 6000+3000 | ✅ reverts (weights must sum to 10000, each ≤ 9000) |

Fail-fast rules verified: addresses must have code, legs must differ from each other and from
the deposit asset, weights validated before deployment. Full runbook: `docs/DEPLOYMENT.md`.

## 6. Residual risks & limitations (read before relying on this)

1. **AI-assisted, not independent** — see the disclosure at the top. An independent audit has
   not been performed.
2. **Mainnet-fork suites skipped** — the sandbox RPC host is not on the network allowlist, so
   `XStocksFork.t.sol` and `TokenisedEquityTrading.t.sol` (15 tests) could **not** be executed
   in this pass. They are the only tests exercising live Uniswap V3/Chainlink state; run them
   with `MAINNET_RPC_URL=… forge test -vv` (README §8) before any deployment decision.
3. **VK-N01…N06 stand** — single-source quorum fallback, keeper-capable `emergencyWithdraw`,
   oracle-mark exit pricing, controller self-fulfilment, and owner-selected tokens/router/feeds
   are accepted design/ops risks (README §10).
4. **No formal verification, no bug bounty, no production deployment.** The vault has never
   held real funds.
5. **Subgraph & frontend are engineering deliverables, not audited components.** The subgraph
   was code-reviewed and build-verified only; its `amountUsd` field carries raw deposit-asset
   units (documented in `subgraph/README.md`). The frontend is type-checked/built but not
   security-reviewed; it never holds keys and only relays wallet-signed transactions.
6. **Dependencies** (OpenZeppelin, Foundry, graph-cli, Vite) are trusted at their upstream
   audit level; versions are pinned where the toolchain allows.

## 7. Recommendations before any value is at risk

1. Commission a **truly independent** audit of `VaultKeeper.sol` + `AsyncVaultKeeper.sol` +
   `PriceFeed.sol` + `Automation.sol`, providing this report and the SFS-Labs review as input.
2. Run the fork suites against a pinned mainnet block (§8 of the README) and keep them in CI
   with an RPC secret.
3. Keep the invariant suite in CI at the current parameters (`runs=64`, `depth=40`) and raise
   `runs` (e.g. 256+) on a nightly job.
4. Operate the keeper with the documented circuit-breaker thresholds; monitor via the
   subgraph's `AuditLog` entity (pause, breaker, failed-upkeep rows are indexed).
5. Start on a testnet with the production env path of `Deploy.s.sol`, then a mainnet deploy
   only with explicit key/RPC setup and a go-ahead from the stakeholders.

---

*Generated 2026-12-20 as part of the VaultKeeper deep-test & delivery pass. Provenance of the
underlying independent review: `docs/AUDIT_2026-09.md`.*
