# SharedTank

A multi-tenant contract payer for Pharos sponsored (`0x53`) transactions. One vault, funded once to the
registry's water level, sponsors gas for many apps ("tenants"). Each tenant pays only for its own users' real
gas, and no tenant can spend another's credit.

Built for the Pharos "Build Gasless" developer challenge (Track 1).

## Why

On Atlantic a contract payer is eligible only while its registry vault holds at least
`W = 1000 × 20,000,000 × P`, where P is the vault's max gas price. At 1.2 gwei that is 24 PHRS locked, before
a single transaction is paid for. Most apps cannot justify that per app. SharedTank lets many tenants share
one vault funded at W.

## How it works

- **`willPay` is isolated per tenant.** It writes only the `(tenant, user)` slot and that tenant's ledger slot:
  no global writes and no external calls. Each request names its tenant in `payerData`.
- **Policy per tenant:**
  - an allowlist of (target, selector) pairs, each with a gas cap;
  - a gas price cap;
  - an optional user allowlist;
  - a cooldown;
  - a windowed per-user cap;
  - or EIP-712 vouchers: single-use, bound to the sender, nonce, exact call, a cost ceiling and an expiry.
- **Reserve, then true up.** Approval reserves `gasLimit × tx.gasprice` from the tenant's credit. Anyone can
  call `checkpoint()` afterwards. It reads the vault's real settled balance and refunds every tenant's unused
  reservation pro rata, rounding in the vault's favour.
- **Operator float.** Third-party top-ups, such as `lockFor`, keep the vault at or above W and are never
  counted as tenant credit.
- **Maintenance windows.** Registry withdrawals take the full balance and pause every tenant for 256 blocks.
  Exits are therefore batched: `startMaintenance` → wait → `finishMaintenance`, then tenants pull their
  payouts.
- **Layout proof.** Every approval emits `Sponsored`, which echoes the `PaymentContext` fields the node passed.

## Tests

```shell
forge test                                   # unit + fuzz, through PayerHarness
FOUNDRY_PROFILE=fork PHAROS_RPC_URL=<rpc> forge test --match-path "test/fork/*"
```

- **`PayerHarness`** (`src/harness`) replays how a node drives a payer:
  - admission: water level, pending withdrawal, price cap;
  - `willPay` called with `msg.sender == tx.origin == sender`;
  - the live behaviour where a rejected request is still included and the sender pays;
  - the body running after approval;
  - block-level settlement.

  It is reusable for any `ISponsor` payer. Frame gas is checked against anvil `eth_estimateGas`.
- **The fork test** runs the whole funding and exit lifecycle against the real Atlantic `SponsorRegistry`
  bytecode, through to funds returned.

Measured willPay gas:
- allowlist tenant: 32,952;
- voucher tenant: about 79,000.

willPay runs inside the user's gasLimit, so size gas limits to include it.

## Deploy

```shell
forge script script/Deploy.s.sol --rpc-url <rpc> --account <keystore> --broadcast
```

Keys stay in an encrypted Foundry keystore. Never commit keys or `.env` files.
