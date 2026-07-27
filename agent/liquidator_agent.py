#!/usr/bin/env python3
"""SuperbVulture liquidation agent.

Watches Aave V3 health factors, and for any undercollateralized position, generates a Rule 1
ZK uniqueness proof (via the adapted RISC Zero circuit in circuits/rule1-liquidation-uniqueness)
and submits the liquidation through KeeperHub's MCP server.

Two modes:
  --demo   Skip health-factor watching and force a liquidation attempt against the deployed mock
           Aave surface (MockPool always succeeds regardless of borrower state) — this is the
           guaranteed-to-work path used for the hackathon demo transaction.
  (default) Poll WATCHLIST addresses' real health factors against a real Aave V3 pool
           (AAVE_POOL_ADDRESS). NOTE: this does not yet resolve which collateral/debt asset pair
           to liquidate for a real position (that requires walking the user's full reserve list
           via getUserConfiguration/getUserReserveData) — it reports liquidatable borrowers and
           stops there. See the README for why the demo path uses a mock Aave surface instead.
"""
import argparse
import asyncio
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any, Optional

from web3 import Web3

REPO_ROOT = Path(__file__).resolve().parents[1]
OUT_DIR = REPO_ROOT / "out"
HOST_BIN_DEFAULT = REPO_ROOT / "circuits/rule1-liquidation-uniqueness/target/release/host"

DEFAULT_AAVE_POOL_SEPOLIA = "0x6Ae43d3271ff6888e7Fc43Fd7321a503ff738951"
DEFAULT_KEEPERHUB_MCP_URL = "https://app.keeperhub.com/mcp"


def load_abi(contract_file: str, contract_name: str) -> list[dict]:
    """Reads the ABI straight out of forge's compiled output, so it can never drift from the
    actual deployed bytecode the way a hand-copied ABI constant could."""
    path = OUT_DIR / contract_file / f"{contract_name}.json"
    with open(path) as f:
        return json.load(f)["abi"]


AAVE_LIQUIDATOR_ABI = load_abi("AaveLiquidator.sol", "AaveLiquidator")
LIQUIDATION_REGISTRY_ABI = load_abi("LiquidationRegistry.sol", "LiquidationRegistry")
IPOOL_ABI = load_abi("IPool.sol", "IPool")


def get_health_factor(w3: Web3, pool_address: str, user: str) -> int:
    pool = w3.eth.contract(address=Web3.to_checksum_address(pool_address), abi=IPOOL_ABI)
    # (totalCollateralBase, totalDebtBase, availableBorrowsBase, currentLiquidationThreshold, ltv, healthFactor)
    data = pool.functions.getUserAccountData(Web3.to_checksum_address(user)).call()
    return data[5]


def find_liquidatable(w3: Web3, pool_address: str, watchlist: list[str]) -> list[str]:
    liquidatable = []
    for user in watchlist:
        hf = get_health_factor(w3, pool_address, user)
        # Aave returns type(uint256).max when a user has no debt (health factor undefined).
        hf_display = "∞ (no debt)" if hf >= 2**255 else f"{hf / 1e18:.4f}"
        flag = " — LIQUIDATABLE" if hf < 10**18 else ""
        print(f"  {user}: health factor {hf_display}{flag}")
        if hf < 10**18:
            liquidatable.append(user)
    return liquidatable


def get_registry_history(w3: Web3, registry_address: str, from_block: int = 0) -> list[str]:
    """Reconstructs the ordered history of previously-registered position hashes from
    `Registered` events, in emission order. This is the off-chain witness the ZK circuit needs
    to reproduce LiquidationRegistry's on-chain hash-chain accumulator exactly — see
    src/LiquidationRegistry.sol and circuits/rule1-liquidation-uniqueness's
    `hash_registry_chain`."""
    registry = w3.eth.contract(address=Web3.to_checksum_address(registry_address), abi=LIQUIDATION_REGISTRY_ABI)
    events = registry.events.Registered.get_logs(from_block=from_block, to_block="latest")
    events.sort(key=lambda e: (e["blockNumber"], e["logIndex"]))
    return ["0x" + e["args"]["positionHash"].hex() for e in events]


def generate_proof(
    host_bin: Path, borrower: str, collateral_asset: str, debt_asset: str, chain_id: int, registry_history: list[str]
) -> dict[str, Any]:
    """Shells out to the Rust host binary (circuits/rule1-liquidation-uniqueness), which
    generates the Rule 1 ZK uniqueness proof and prints exactly one line of JSON to stdout:
    {position_hash, is_unique, registry_snapshot_hash, seal, journal, receipt_kind}. All
    human-readable progress output from the host goes to stderr, not stdout."""
    if not host_bin.exists():
        raise FileNotFoundError(
            f"{host_bin} not found — build it first: "
            f"cd circuits/rule1-liquidation-uniqueness && cargo build --release"
        )
    result = subprocess.run(
        [str(host_bin), borrower, collateral_asset, debt_asset, str(chain_id), json.dumps(registry_history)],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(result.stdout.strip().splitlines()[-1])


async def submit_via_keeperhub(
    mcp_url: str,
    api_key: str,
    chain_id: int,
    liquidator_address: str,
    params: dict,
    seal_hex: str,
    journal_hex: str,
) -> Any:
    """Submits the liquidate() call through KeeperHub's MCP server.

    NOTE: written against KeeperHub's documented tool shape (network, contractAddress, abi,
    abiFunction, functionArgs — the last name is carried over from their REST direct-execution
    API since the MCP docs don't spell out the argument field name explicitly) and the standard
    MCP Python SDK. It has not been exercised against a live KeeperHub server in this
    environment (that requires an actual account/API key). We list tools and print
    execute_contract_call's real inputSchema before calling it, specifically so a field-name
    mismatch is immediately visible in the logs instead of failing silently or guessing wrong
    twice.
    """
    from mcp import ClientSession
    from mcp.client.streamable_http import streamablehttp_client

    headers = {"Authorization": f"Bearer {api_key}"}
    async with streamablehttp_client(mcp_url, headers=headers) as (read, write, _):
        async with ClientSession(read, write) as session:
            await session.initialize()

            tools = await session.list_tools()
            call_tool = next((t for t in tools.tools if t.name == "execute_contract_call"), None)
            if call_tool is None:
                available = [t.name for t in tools.tools]
                raise RuntimeError(f"execute_contract_call not found on KeeperHub MCP server. Available tools: {available}")
            print("execute_contract_call input schema (verify field names against this):")
            print(json.dumps(call_tool.inputSchema, indent=2))

            function_args = json.dumps(
                [
                    [
                        params["collateralAsset"],
                        params["debtAsset"],
                        params["user"],
                        str(params["debtToCover"]),
                        str(params["minProfit"]),
                        params["swapTarget"],
                        params["swapCalldata"],
                    ],
                    seal_hex,
                    journal_hex,
                ]
            )

            return await session.call_tool(
                "execute_contract_call",
                {
                    "network": str(chain_id),
                    "contractAddress": liquidator_address,
                    "abi": json.dumps(AAVE_LIQUIDATOR_ABI),
                    "abiFunction": "liquidate",
                    "functionArgs": function_args,
                },
            )


def process_target(
    w3: Web3,
    host_bin: Path,
    chain_id: int,
    registry_address: str,
    liquidator_address: str,
    borrower: str,
    collateral_asset: str,
    debt_asset: str,
    debt_to_cover: int,
    min_profit: int,
    dry_run: bool,
    mcp_url: str,
    api_key: Optional[str],
) -> None:
    print(f"\nReconstructing registry history from {registry_address}...")
    registry_history = get_registry_history(w3, registry_address)
    print(f"  {len(registry_history)} prior registration(s)")

    print(f"Generating ZK uniqueness proof for borrower={borrower}...")
    proof = generate_proof(host_bin, borrower, collateral_asset, debt_asset, chain_id, registry_history)
    print(f"  position_hash={proof['position_hash']} is_unique={proof['is_unique']} receipt_kind={proof['receipt_kind']}")

    if not proof["is_unique"]:
        print("  Proof says this position is already liquidated — skipping.")
        return
    if proof["receipt_kind"] != "Groth16":
        print(
            f"  WARNING: receipt kind is '{proof['receipt_kind']}', not Groth16 — this seal will "
            f"NOT verify against a real on-chain RISC0_VERIFIER. Generate the real proof on the "
            f"RunPod GPU box (Docker + CUDA) before submitting for the actual demo transaction."
        )

    params = {
        "collateralAsset": collateral_asset,
        "debtAsset": debt_asset,
        "user": borrower,
        "debtToCover": debt_to_cover,
        "minProfit": min_profit,
        "swapTarget": "0x0000000000000000000000000000000000000000",
        "swapCalldata": "0x",
    }

    if dry_run:
        print("  --dry-run: not submitting. Call payload would be:")
        print(json.dumps({"params": params, "seal": proof["seal"], "journal": proof["journal"]}, indent=2))
        return

    if not api_key:
        print("  KEEPERHUB_API_KEY not set — cannot submit. Re-run with --dry-run or set the key.")
        return

    print(f"  Submitting liquidate() through KeeperHub MCP server at {mcp_url}...")
    result = asyncio.run(
        submit_via_keeperhub(mcp_url, api_key, chain_id, liquidator_address, params, proof["seal"], proof["journal"])
    )
    print("  KeeperHub response:", result)


def main() -> None:
    parser = argparse.ArgumentParser(description="SuperbVulture liquidation agent")
    parser.add_argument(
        "--demo",
        action="store_true",
        help="Skip health-factor watching and force a liquidation attempt against the deployed "
        "mock Aave surface, using --demo-borrower/--demo-collateral/--demo-debt.",
    )
    parser.add_argument("--demo-borrower", default=os.environ.get("DEMO_BORROWER"))
    parser.add_argument("--demo-collateral", default=os.environ.get("DEMO_COLLATERAL_ASSET"))
    parser.add_argument("--demo-debt", default=os.environ.get("DEMO_DEBT_ASSET"))
    parser.add_argument("--debt-to-cover", default=os.environ.get("DEBT_TO_COVER", "5000000000"))
    parser.add_argument("--min-profit", default=os.environ.get("MIN_PROFIT", "1"))
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Generate the proof and print the KeeperHub call payload without submitting it.",
    )
    args = parser.parse_args()

    rpc_url = os.environ["SEPOLIA_RPC_URL"]
    chain_id = int(os.environ.get("CHAIN_ID", "11155111"))
    liquidator_address = os.environ["LIQUIDATOR_ADDRESS"]
    registry_address = os.environ["REGISTRY_ADDRESS"]
    host_bin = Path(os.environ.get("RULE1_HOST_BIN", str(HOST_BIN_DEFAULT)))
    mcp_url = os.environ.get("KEEPERHUB_MCP_URL", DEFAULT_KEEPERHUB_MCP_URL)
    api_key = os.environ.get("KEEPERHUB_API_KEY")

    w3 = Web3(Web3.HTTPProvider(rpc_url))

    if args.demo:
        if not (args.demo_borrower and args.demo_collateral and args.demo_debt):
            sys.exit("--demo requires --demo-borrower, --demo-collateral, --demo-debt (or the DEMO_* env vars)")
        borrower = Web3.to_checksum_address(args.demo_borrower)
        collateral_asset = Web3.to_checksum_address(args.demo_collateral)
        debt_asset = Web3.to_checksum_address(args.demo_debt)
        print(f"[demo mode] forcing liquidation attempt for borrower={borrower}")
        process_target(
            w3, host_bin, chain_id, registry_address, liquidator_address,
            borrower, collateral_asset, debt_asset,
            int(args.debt_to_cover), int(args.min_profit), args.dry_run, mcp_url, api_key,
        )
        return

    watchlist = [w.strip() for w in os.environ.get("WATCHLIST", "").split(",") if w.strip()]
    aave_pool_address = os.environ.get("AAVE_POOL_ADDRESS", DEFAULT_AAVE_POOL_SEPOLIA)
    if not watchlist:
        sys.exit("WATCHLIST is empty — set it to a comma-separated list of addresses to monitor, or use --demo.")

    print(f"Checking health factors on Aave V3 pool {aave_pool_address}...")
    liquidatable = find_liquidatable(w3, aave_pool_address, watchlist)
    if not liquidatable:
        print("No liquidatable positions found.")
        return

    for user in liquidatable:
        # Resolving which specific collateral/debt asset pair to liquidate for a real position
        # requires walking that user's reserve configuration (getUserConfiguration bitmap +
        # getUserReserveData per reserve) to find one supplied-as-collateral asset and one
        # borrowed asset — not implemented here. The guaranteed-to-work hackathon demo path is
        # `--demo` against the deployed mock Aave surface instead; extending real-position asset
        # resolution is the natural next step for production use.
        print(f"{user} is liquidatable, but real collateral/debt asset resolution isn't implemented yet — use --demo.")


if __name__ == "__main__":
    main()
