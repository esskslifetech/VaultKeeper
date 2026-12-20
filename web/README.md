# VaultKeeper Web Console

Fast, dependency-light React console for the VaultKeeper vault:

| Tab | What it does |
|---|---|
| **Dashboard** | TVL, share price, your position, fees, strategy table with oracle prices, recent on-chain activity |
| **Deposit & Redeem** | Sync deposit (ERC-20 approve + deposit) and redeem, plus ERC-7540 request flows when the vault supports them |
| **Requests** | Pending/claimable async request state with one-tap claims |
| **Strategy** | Target vs actual weights, fee config, keeper, deployment addresses |

## Run

```bash
npm install
npm run dev        # http://localhost:5173
npm run build      # tsc + vite production build
```

The dev server:

- binds `0.0.0.0` and allows any host so the sandbox preview proxy works;
- proxies **`/rpc` → `http://127.0.0.1:8545`** (override with `RPC_PROXY_TARGET`),
  so the browser never needs to reach localhost itself.

## Configuration

Defaults target the local Anvil demo deployment (`contracts/deployments/31337.json`).
Open **⚙ Settings** to point the console at any network:

- `RPC URL` — relative `/rpc` (proxied) or an absolute JSON-RPC URL
- `Chain ID`, `Vault`, `PriceFeed`, `Automation`, `Start block`

Settings persist in `localStorage` (`vaultkeeper.config.v1`).

## Notes

- Reads work without a wallet; transactions need a wallet on the configured
  chain (Anvil: add network `http://<host>:8545`, chain id `31337`).
- The async (ERC-7540) panels probe `maxRequestDeposit()` — a plain
  `VaultKeeper` shows them as unavailable instead of failing.
- Activity scans start at `Start block` (0 on the local chain; raise it for
  public networks).
