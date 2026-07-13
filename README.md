# superb-vulture

Aave V3 liquidation executor, built to be triggered by a [KeeperHub](https://keeperhub.xyz) workflow.

## Architecture

- **Opportunity discovery is off-chain.** A KeeperHub workflow watches Aave V3 user health
  factors (via `IPool.getUserAccountData` / a subgraph / Aave's own risk API) and decides
  *what* to liquidate. This repo only handles *how*: safe, atomic on-chain execution.
- **`src/AaveLiquidator.sol`** takes a flash loan of the debt asset from Aave, calls
  `Pool.liquidationCall`, optionally swaps the seized collateral back to the debt asset
  (via calldata built off-chain by the keeper against 1inch/Paraswap/0x — quotes are
  short-lived, so this must happen right before send, not on a schedule), repays the flash
  loan + premium, and reverts the whole transaction unless `minProfit` is met.
- No capital sits in the contract between liquidations except accumulated profit, which
  the `owner` can pull out via `sweep`.

## KeeperHub integration

1. Deploy `AaveLiquidator` (see below) with `owner` set to the address KeeperHub's wallet
   integration will sign from.
2. In KeeperHub, build a workflow that:
   - Polls Aave V3 users below health factor 1 (custom condition / subgraph action).
   - For each candidate, computes `debtToCover` (respecting Aave's close factor) and, if
     `collateralAsset != debtAsset`, fetches fresh swap calldata from an aggregator.
   - Calls `execute_contract_call` / `execute_protocol_action` against `liquidate(...)` on
     the deployed `AaveLiquidator` address.
3. Set `minProfit` generously above expected gas cost — the tx reverts (cheaply, pre-swap
   logic aside) rather than executing at a loss, which is the main safety rail here.

Only the `owner` address can call `liquidate` or `sweep`, so scope KeeperHub's wallet
integration to that key and nothing else needs on-chain allowlisting.

## Development

### Build

```shell
forge build
```

### Test

Unit tests run against mock Aave contracts (`test/mocks/MockAave.sol`) — no fork/RPC
needed for the core liquidation + profitability logic:

```shell
forge test -vv
```

### Deploy

Requires `ADDRESSES_PROVIDER` (Aave V3 `PoolAddressesProvider` for the target network) and
optionally `OWNER` (defaults to the deployer):

```shell
ADDRESSES_PROVIDER=0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e \
  forge script script/Deploy.s.sol:Deploy --rpc-url <rpc_url> --private-key <key> --broadcast
```

(`0x2f39...` above is Aave V3's mainnet `PoolAddressesProvider` — swap for the target
chain's address before deploying elsewhere.)

### Format / gas snapshots

```shell
forge fmt
forge snapshot
```

## Foundry

Standard Foundry toolkit — see https://book.getfoundry.sh/ for `forge`/`cast`/`anvil` docs.
