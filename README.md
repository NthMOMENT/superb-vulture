# superb-vulture

Aave V3 liquidation executor, built to be triggered by a [KeeperHub](https://keeperhub.xyz) workflow.

## Contracts

- **`src/SuperbVulture.sol`** — the mainnet-targeted implementation. `POOL`,
  `ADDRESSES_PROVIDER`, and `SWAP_ROUTER` are hardcoded Ethereum mainnet constants (Aave V3
  Pool, PoolAddressesProvider, and Uniswap V3 SwapRouter respectively). Collateral is always
  swapped back to the debt asset via a single Uniswap V3 `exactInputSingle` call (fee tier
  chosen per-call), rather than arbitrary off-chain-built swap calldata.
- **`src/AaveLiquidator.sol`** — an earlier, network-agnostic scaffold: `PoolAddressesProvider`
  is passed into the constructor, and collateral→debt conversion is done via calldata the
  keeper builds off-chain against any aggregator (1inch/Paraswap/0x), not just Uniswap V3.
  Kept for reference / non-mainnet deployments.

Both follow the same core design:

- **Opportunity discovery is off-chain.** A KeeperHub workflow watches Aave V3 user health
  factors (via `IPool.getUserAccountData` / a subgraph / Aave's own risk API) and decides
  *what* to liquidate. This repo only handles *how*: safe, atomic on-chain execution.
- Each `execute*` entry point takes a flash loan of the debt asset from Aave, calls
  `Pool.liquidationCall`, converts seized collateral back to the debt asset, repays the flash
  loan + premium, and reverts the whole transaction unless a minimum profit is met.
- No capital sits in the contract between liquidations except accumulated profit, which the
  `owner` can pull out (`withdrawProfit` on `SuperbVulture`, `sweep` on `AaveLiquidator`).

### SuperbVulture specifics

- `POOL()` doubles as both the Aave V3 Pool interface and the callback authorization check —
  `executeOperation` reverts unless `msg.sender == POOL` *and* the flash loan `initiator` is
  this contract itself (blocks both a fake-pool callback and a real-pool callback triggered by
  someone else's flash loan naming this contract as receiver).
- `executeLiquidation` (the owner-gated trigger) is wrapped in `nonReentrant`. `executeOperation`
  is deliberately *not* — Aave calls back into it synchronously from inside the same guarded
  call, so a second `nonReentrant` there would self-deadlock; its own authorization comes from
  the sender/initiator checks instead.
- The Uniswap swap uses `amountOutMinimum: 0`; slippage/sandwich protection instead comes from
  the post-swap `minProfit` check, which reverts (and unwinds the flash loan) if the trade came
  back short.

## KeeperHub integration

1. Deploy the liquidator (see below) with `owner` set to the address KeeperHub's wallet
   integration will sign from.
2. In KeeperHub, build a workflow that:
   - Polls Aave V3 users below health factor 1 (custom condition / subgraph action).
   - For each candidate, computes `debtToCover` (respecting Aave's close factor) and, for
     `AaveLiquidator`, fetches fresh swap calldata from an aggregator (`SuperbVulture` only
     needs a Uniswap V3 fee tier, no off-chain calldata).
   - Calls `execute_contract_call` / `execute_protocol_action` against `executeLiquidation(...)`
     (`SuperbVulture`) or `liquidate(...)` (`AaveLiquidator`) on the deployed address.
3. Set the min-profit param generously above expected gas cost — the tx reverts rather than
   executing at a loss, which is the main safety rail here.

Only the `owner` address can trigger a liquidation or withdraw profit, so scope KeeperHub's
wallet integration to that key and nothing else needs on-chain allowlisting.

## Development

### Build

```shell
forge build
```

### Test

`AaveLiquidator` is tested against mock Aave contracts (`test/mocks/MockAave.sol`) — no
fork/RPC needed. `SuperbVulture`'s access-control tests (fake pool callback, fake
initiator, unauthorized trigger) are also mock/fork-free, but its two liquidation-scenario
tests fork Ethereum mainnet at a pinned block, build a real undercollateralized WETH/USDC
position (supply WETH, borrow USDC near max LTV, warp time until interest pushes health
factor below 1), and execute a real `liquidationCall` + Uniswap V3 swap:

```shell
forge test -vv
```

The fork tests default to a public archive RPC; override it if that endpoint is
unavailable or rate-limited:

```shell
MAINNET_RPC_URL=<your_archive_rpc_url> forge test --match-path test/SuperbVulture.t.sol -vv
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
