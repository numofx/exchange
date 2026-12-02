<img src="contracts/risk-core/docs/imgs/overall/numo.svg" alt="numo" width="240">

# exchange

Numo on Base: contracts, services and infra.

| Path | What |
|------|------|
| `contracts/risk-core` | Subaccounts, assets, margin engines, feeds |
| `contracts/execution` | Matching, trade modules, books, custody |
| `services/markets` | Markets API + matcher (Go) |
| `services/execution` | `matching-executor`: submits matches onchain |
| `services/perp-feeds` | Price, forward and vol publishers |
| `services/perp-keeper` | Liquidation keeper |
| `services/cngn-rate` | cNGN reference rate |
| `services/rebalance` | cNGN buyback for the market maker |
| `packages/abis` | `@numo/abis`: ABIs + addresses |
| `packages/kms-signer` | `@numo/kms-signer`: AWS KMS signer |
| `infra/aws` | Terraform (ECS, ops box) |
| `scripts/local-venue` | Local fork of the venue |

## Build

```bash
pnpm install && pnpm check
forge test --root contracts/risk-core   # or contracts/execution
./scripts/verify.sh                     # what CI runs (needs BASE_RPC_URL)
```
