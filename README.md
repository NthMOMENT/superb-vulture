# superb-vulture

Aave V3 liquidation executor, built to be triggered by a [KeeperHub](https://keeperhub.xyz)
workflow, with a RISC Zero ZK uniqueness proof gating every liquidation so two keepers racing to
liquidate the same position can't both succeed — see [ZK uniqueness layer](#zk-uniqueness-layer-maat-rule-1)
below.

**Status:** contracts, ZK circuit, and Python agent are built and tested (21 Foundry tests +
independent cross-checks of the circuit's hash math); the full ZK-gated stack is deployed and
wired correctly on Sepolia (see [Live testnet demo](#live-testnet-demo-sepolia)). Still open: a
real Groth16 proof (dev-mode-only so far — real proving runs via `risc0-zkvm`'s native CUDA
feature on a GPU box, no Docker involved), the actual KeeperHub-triggered transaction against
this deployment, and the demo video.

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

## ZK uniqueness layer (Maat Rule 1)

Two keepers can race to liquidate the same undercollateralized position. A plain
`mapping(bytes32 => bool)` guard would already make a double liquidation impossible — the ZK
layer here isn't a stronger safety property than that, it's what actually gets exercised:

- **`circuits/rule1-liquidation-uniqueness`** — a RISC Zero guest (adapted from an internal
  Maat "Rule 1" circuit, originally built for invoice uniqueness) that takes
  `(borrower, collateralAsset, debtAsset, chainId)` plus an off-chain-supplied history of prior
  registrations, and commits `(positionHash, isUnique, registrySnapshotHash)` to its journal as a
  plain `abi.encode(bytes32, bool, bytes32)` byte layout (not risc0's default serde journal
  format) so Solidity can decode it directly. `positionHash` is
  `keccak256(abi.encodePacked(borrower, collateralAsset, debtAsset, chainId))` — independently
  reproducible on-chain. `registrySnapshotHash` is a rolling hash-chain accumulator
  (`acc_i = keccak256(acc_{i-1} || entry_i)`), not a hash of the flat list, so a contract can
  check it against current state in O(1) rather than needing the whole history on-chain.
- **`src/LiquidationRegistry.sol`** — stores `liquidated[positionHash]` plus that same
  accumulator as a single `registryHash` slot, updated by the one authorized `verifier`
  (MaatVerifier) on each registration.
- **`src/MaatVerifier.sol`** — wraps RISC Zero's official on-chain verifier *router* (not a
  pinned verifier version, so this contract doesn't need redeploying as RISC Zero rotates
  Groth16 verifier versions), recomputes `positionHash` from the actual call arguments (binding
  the proof to this specific liquidation instead of trusting the journal blindly), and checks
  `registrySnapshotHash == registry.registryHash()` — the check that actually blocks the race: a
  proof built against a stale snapshot (i.e. someone else registered a liquidation after the
  proof was generated) reverts, forcing a fresh proof against current state.

`SuperbVulture.executeLiquidation` and `AaveLiquidator.liquidate` both take the proof (`seal`,
`journal`) and call `MaatVerifier.verifyAndRegister` before taking the flash loan; see
`test/MaatVerifier.t.sol` for the adversarial cases (mismatched position hash, non-unique,
stale snapshot, and the double-liquidation race itself).

**Getting an on-chain-verifiable proof means Groth16, not raw STARK.** RISC Zero has no on-chain
(EVM) verifier for succinct/STARK receipts — verifying a STARK natively in Solidity would mean
implementing FRI/polynomial-commitment checks in the EVM, which is impractical at any reasonable
gas cost; Groth16 wrapping exists specifically so on-chain verification is 3 cheap pairing-
precompile calls instead. `MaatVerifier` targets RISC Zero's real Groth16 verifier router, so
that's the receipt kind that has to be produced.

Locally that step normally needs Docker (RISC Zero's `stark2snark` container) or Bonsai — this
dev machine has neither, so proofs generated here are dev-mode/Composite-receipt only (see
`circuits/rule1-liquidation-uniqueness/host`, which warns loudly via `receipt_kind` when a proof
isn't real Groth16). Real proving instead uses `risc0-zkvm`'s native `cuda` feature (`host/Cargo.toml`;
`cargo build --release --features cuda`), which drives the Groth16 wrapping directly via
`risc0-groth16-sys`/GPU with no Docker at all — just an NVIDIA GPU, CUDA toolkit, and
`rzup install risc0-groth16`. Run on a RunPod RTX 4090 box for the actual demo transaction.

## KeeperHub integration

1. Deploy the liquidator (see below) with `owner` set to the address KeeperHub's wallet
   integration will sign from, and wired to a deployed `MaatVerifier` (see above).
2. In KeeperHub, build a workflow that:
   - Polls Aave V3 users below health factor 1 (custom condition / subgraph action) — or, for
     the demo deployment below, targets the mock Aave surface directly.
   - For each candidate, computes `debtToCover` (respecting Aave's close factor) and, for
     `AaveLiquidator`, fetches fresh swap calldata from an aggregator (`SuperbVulture` only
     needs a Uniswap V3 fee tier, no off-chain calldata).
   - Generates the Rule 1 ZK proof for the position (see `agent/liquidator_agent.py`).
   - Calls `execute_contract_call` / `execute_protocol_action` against `executeLiquidation(...)`
     (`SuperbVulture`) or `liquidate(...)` (`AaveLiquidator`) on the deployed address, passing
     the proof's `seal` and `journal` alongside the liquidation params.
3. Set the min-profit param generously above expected gas cost — the tx reverts rather than
   executing at a loss, which is the main safety rail on the liquidation-profitability side.

Only the `owner` address can trigger a liquidation or withdraw profit, so scope KeeperHub's
wallet integration to that key and nothing else needs on-chain allowlisting.

### Live testnet demo (Sepolia)

For the KeeperHub Agents Onchain hackathon submission, `AaveLiquidator` (now ZK-gated via
`MaatVerifier`) is deployed to Sepolia against a small mock Aave surface (`test/mocks/MockAave.sol`:
`MockPool` + `MockAddressesProvider` + two `MockERC20`s) rather than the real Aave V3 Sepolia
market. The real market's oracles/interest accrual aren't ours to control, so there's no
reliable way to get a genuinely undercollateralized position onto it before a submission
deadline; `MockPool.liquidationCall` always succeeds regardless of the `user` argument, so
KeeperHub has a real, revert-free liquidation call to trigger on demand. Deployed via
`script/DeployMockDemo.s.sol`.

| Contract | Address |
|---|---|
| `AaveLiquidator` | `0x7989920E2E39De0A760087B214c3f3ba731a2FfC` |
| `MaatVerifier` | `0x3E6C12e32635BfF933D1BfBf604BaE12f8B11CA3` |
| `LiquidationRegistry` | `0x8196aF634eE42e53DBF13E964fBeDE2949d03dAD` |
| `MockPool` | `0xe83092a5AD52901fCFB3Ac745E689a80A62b7e3C` |
| `MockAddressesProvider` | `0x21fb4Ff7Cf7Ae211bdb8Ff428D6AA7336Ee5f175` |
| `DEMO_DEBT` (MockERC20) | `0x5E4845124051175cF1159d41FC61706238a659B3` |
| `DEMO_COLLATERAL` (MockERC20) | `0xE3B703C6D3176a3Db5306E548Eb48b47AfbD8F62` |

`MaatVerifier.RISC0_VERIFIER` points at RISC Zero's official verifier router on Sepolia
(`0x925d8331ddc0a1F0d96E68CF073DFE1d92b69187`); `owner` is the KeeperHub-provisioned Turnkey
wallet address for this project, so KeeperHub's own wallet is the only account that can call
`liquidate`/`sweep` on this deployment. Full wiring (`AaveLiquidator.owner`,
`AaveLiquidator.MAAT_VERIFIER`, `MaatVerifier.executor`, `MaatVerifier.RISC0_VERIFIER`,
`MaatVerifier.IMAGE_ID`, `LiquidationRegistry.verifier`) verified on-chain via `cast call` after
deployment.

**KeeperHub workflow setup:**

1. Register at [app.keeperhub.com](https://app.keeperhub.com), verify your email, then go to
   profile icon (top right) → **Wallet** to view your Turnkey wallet address. Fund it with a
   little Sepolia ETH so it can pay gas.
2. New Workflow → add a **Manual** trigger node (swap for Schedule/Webhook/Event once past the
   initial demo run).
3. Generate the ZK proof for the position — `python agent/liquidator_agent.py --demo --dry-run`
   prints the exact `seal`/`journal` to pass into the next step (see
   [Python agent](#python-agent) below). A real (Groth16, on-chain-verifiable) proof needs the
   `cuda` build on a GPU box, not just dev mode — see
   [ZK uniqueness layer](#zk-uniqueness-layer-maat-rule-1).
4. Add a **Web3** action node connected to the trigger:
   - Network: Sepolia
   - Contract address: `0x7989920E2E39De0A760087B214c3f3ba731a2FfC` (`AaveLiquidator`)
   - Function: `liquidate((address,address,address,uint256,uint256,address,bytes),bytes,bytes)`
   - Params:
     - `LiquidationParams` tuple:
       - `collateralAsset`: `0x5E4845124051175cF1159d41FC61706238a659B3`
       - `debtAsset`: `0x5E4845124051175cF1159d41FC61706238a659B3` (same asset as collateral —
         skips the swap leg entirely; profit comes from the mock's 5% liquidation bonus vs its
         0.09% flash-loan premium)
       - `user`: any placeholder address — the mock ignores it, but it must match whatever
         `borrower` the proof was generated for (MaatVerifier binds the two together)
       - `debtToCover`: `5000000000`
       - `minProfit`: `1`
       - `swapTarget`: `0x0000000000000000000000000000000000000000`
       - `swapCalldata`: `0x`
     - `proofSeal`: from the agent's proof output
     - `proofJournal`: from the agent's proof output
   - Wallet: the Turnkey wallet from step 1
5. Click **Run** to execute manually and confirm the transaction on
   [Sepolia Etherscan](https://sepolia.etherscan.io).

**Status:** the addresses and wiring above are live and verified on-chain; the actual
KeeperHub-triggered transaction (with a real Groth16 proof generated on the RunPod GPU box) is
still pending as of this writing. An earlier, pre-ZK version of this deployment (plain
`AaveLiquidator`, no `MaatVerifier`) was exercised end-to-end through KeeperHub successfully —
see git history for that transaction — but it predates this ZK layer and doesn't reflect the
current contracts.

## Python agent

`agent/liquidator_agent.py` watches Aave V3 health factors, generates the Rule 1 ZK proof for a
candidate liquidation, and submits it through KeeperHub's MCP server. See
`agent/.env.example` for configuration.

```shell
pip install -r agent/requirements.txt

# Guaranteed-to-work demo path against the mock Aave surface above:
python agent/liquidator_agent.py --demo \
  --demo-borrower 0x6f6737d935bB2Ace342C454da4102dfa1b724EC8 \
  --demo-collateral 0x5E4845124051175cF1159d41FC61706238a659B3 \
  --demo-debt 0x5E4845124051175cF1159d41FC61706238a659B3 \
  --dry-run   # drop this flag to actually submit via KeeperHub
```

Real (health-factor-driven) monitoring mode polls `WATCHLIST` addresses against
`AAVE_POOL_ADDRESS` (defaults to Sepolia's real Aave V3 pool,
`0x6Ae43d3271ff6888e7Fc43Fd7321a503ff738951`) but does not yet resolve which collateral/debt
asset pair to liquidate for a real position — that needs walking the user's reserve
configuration (`getUserConfiguration`/`getUserReserveData`), which is future work beyond what
the demo requires. The KeeperHub MCP integration (`execute_contract_call`, documented fields
`network`/`contractAddress`/`abi`/`abiFunction`/`functionArgs`) hasn't been exercised against a
live KeeperHub connection in this environment; the agent lists tools and prints the real
`execute_contract_call` input schema at runtime so a field-name mismatch is immediately visible.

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
factor below 1), and execute a real `liquidationCall` + Uniswap V3 swap. `test/MaatVerifier.t.sol`
covers the ZK-gating logic itself against a mock RISC Zero verifier — mismatched position hash,
non-unique, stale registry snapshot, and the double-liquidation race:

```shell
forge test -vv
```

The fork tests default to a public archive RPC; override it if that endpoint is
unavailable or rate-limited:

```shell
MAINNET_RPC_URL=<your_archive_rpc_url> forge test --match-path test/SuperbVulture.t.sol -vv
```

### Deploy

Both deploy scripts now also deploy `LiquidationRegistry` + `MaatVerifier` and wire everything
together (see [ZK uniqueness layer](#zk-uniqueness-layer-maat-rule-1)). They need
`RISC0_VERIFIER` — RISC Zero's official verifier *router* address for the target network (not
a specific pinned verifier version) — in addition to whatever else each script requires. The
Rule 1 guest's image ID is read from the auto-generated `src/ImageID.sol`
(`cd circuits/rule1-liquidation-uniqueness && cargo build` regenerates it), not an env var, so
rebuild the circuit first if its source has changed.

`Deploy.s.sol` targets a real Aave V3 market — requires `ADDRESSES_PROVIDER` (its
`PoolAddressesProvider`) and optionally `OWNER` (defaults to the deployer):

```shell
ADDRESSES_PROVIDER=0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e \
  RISC0_VERIFIER=0x925d8331ddc0a1F0d96E68CF073DFE1d92b69187 \
  forge script script/Deploy.s.sol:Deploy --rpc-url <rpc_url> --private-key <key> --broadcast
```

(`0x2f39...` above is Aave V3's mainnet `PoolAddressesProvider` — swap for the target chain's
address before deploying elsewhere; e.g. Sepolia's is `0x012bAC54348C0E635dCAc9D5FB99f06F24136C9A`.
`0x925d...` is RISC Zero's verifier router on Sepolia — see `lib/risc0-ethereum/contracts/deployment.toml`
for other networks.)

For a self-contained testnet demo that doesn't depend on a real Aave market having a
liquidatable position (see [Live testnet demo](#live-testnet-demo-sepolia) above), deploy the
mock Aave surface alongside `AaveLiquidator` instead:

```shell
OWNER=<owner_address> \
  RISC0_VERIFIER=0x925d8331ddc0a1F0d96E68CF073DFE1d92b69187 \
  forge script script/DeployMockDemo.s.sol:DeployMockDemo --rpc-url <rpc_url> --private-key <key> --broadcast
```

### Format / gas snapshots

```shell
forge fmt
forge snapshot
```

## Foundry

Standard Foundry toolkit — see https://book.getfoundry.sh/ for `forge`/`cast`/`anvil` docs.
