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

### Live testnet demo (Sepolia)

For the KeeperHub Agents Onchain hackathon submission, `AaveLiquidator` is deployed to Sepolia
against a small mock Aave surface (`test/mocks/MockAave.sol`: `MockPool` +
`MockAddressesProvider` + two `MockERC20`s) rather than the real Aave V3 Sepolia market. The
real market's oracles/interest accrual aren't ours to control, so there's no reliable way to
get a genuinely undercollateralized position onto it before a submission deadline;
`MockPool.liquidationCall` always succeeds regardless of the `user` argument, so KeeperHub has
a real, revert-free liquidation call to trigger on demand. Deployed via
`script/DeployMockDemo.s.sol`.

| Contract | Address |
|---|---|
| `AaveLiquidator` | `0xd159e836f3Cd24590aa84b6c160dFC18A17E75Ef` |
| `MockPool` | `0x400A2F8a06b6a176Cc1fC27fdA42414FB1C7d30F` |
| `MockAddressesProvider` | `0x3236a92fe4c8DDC1211b0dB403298a962a779808` |
| `DEMO_DEBT` (MockERC20) | `0xADE871D1791435B6a028EEE17103aee1372cf270` |
| `DEMO_COLLATERAL` (MockERC20) | `0x08527B8c339216f6842eb5a6e7806217a6c3c470` |

`owner` is the KeeperHub-provisioned Turnkey wallet address for this project, so KeeperHub's
own wallet is the only account that can call `liquidate`/`sweep` on this deployment.

**KeeperHub workflow setup:**

1. Register at [app.keeperhub.com](https://app.keeperhub.com), verify your email, then go to
   profile icon (top right) → **Wallet** to view your Turnkey wallet address. Fund it with a
   little Sepolia ETH so it can pay gas.
2. New Workflow → add a **Manual** trigger node (swap for Schedule/Webhook/Event once past the
   initial demo run).
3. Add a **Web3** action node connected to the trigger:
   - Network: Sepolia
   - Contract address: `0xd159e836f3Cd24590aa84b6c160dFC18A17E75Ef` (`AaveLiquidator`)
   - Function: `liquidate((address,address,address,uint256,uint256,address,bytes))`
   - Params (`LiquidationParams` tuple):
     - `collateralAsset`: `0xADE871D1791435B6a028EEE17103aee1372cf270`
     - `debtAsset`: `0xADE871D1791435B6a028EEE17103aee1372cf270` (same asset as collateral —
       skips the swap leg entirely; profit comes from the mock's 5% liquidation bonus vs its
       0.09% flash-loan premium)
     - `user`: any placeholder address — the mock ignores it
     - `debtToCover`: `1000000000000000000000` (1000e18)
     - `minProfit`: `1`
     - `swapTarget`: `0x0000000000000000000000000000000000000000`
     - `swapCalldata`: `0x`
   - Wallet: the Turnkey wallet from step 1
4. Click **Run** to execute manually and confirm the transaction on
   [Sepolia Etherscan](https://sepolia.etherscan.io).

**Result — successful KeeperHub-triggered liquidation:**

- Transaction: [`0xffb7afea31e8eba74040892ede76b36c1d29d29b56b2f4d16e159d5d8a0cde08`](https://sepolia.etherscan.io/tx/0xffb7afea31e8eba74040892ede76b36c1d29d29b56b2f4d16e159d5d8a0cde08)
- Gas used: `188220` (sponsored by KeeperHub)
- `Liquidated` event emitted by `AaveLiquidator`: `debtCovered = 5,000,000,000`,
  `collateralSeized = 5,250,000,000`, `profit = 245,500,000` (5% bonus minus the mock's 0.09%
  flash-loan premium)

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
chain's address before deploying elsewhere; e.g. Sepolia's is
`0x012bAC54348C0E635dCAc9D5FB99f06F24136C9A`.)

For a self-contained testnet demo that doesn't depend on a real Aave market having a
liquidatable position (see [Live testnet demo](#live-testnet-demo-sepolia) above), deploy the
mock Aave surface alongside `AaveLiquidator` instead:

```shell
OWNER=<owner_address> \
  forge script script/DeployMockDemo.s.sol:DeployMockDemo --rpc-url <rpc_url> --private-key <key> --broadcast
```

### Format / gas snapshots

```shell
forge fmt
forge snapshot
```

## Foundry

Standard Foundry toolkit — see https://book.getfoundry.sh/ for `forge`/`cast`/`anvil` docs.
