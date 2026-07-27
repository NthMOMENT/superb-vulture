use anyhow::{Context, Result};
use methods::{LIQUIDATION_GUEST_ELF, LIQUIDATION_GUEST_ID};
use risc0_zkvm::{default_prover, ExecutorEnv, ProverOpts};
use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
pub struct UniquenessInput {
    pub borrower: [u8; 20],
    pub collateral_asset: [u8; 20],
    pub debt_asset: [u8; 20],
    pub chain_id: [u8; 32],
    pub registry: Vec<[u8; 32]>,
}

#[derive(Debug)]
pub struct UniquenessOutput {
    pub position_hash: [u8; 32],
    pub is_unique: bool,
    pub registry_snapshot_hash: [u8; 32],
}

/// Mirrors the guest's `encode_output`: journal is `abi.encode(bytes32, bool, bytes32)`-shaped
/// (three 32-byte words), not risc0's default serde journal format.
fn decode_output(journal: &[u8]) -> UniquenessOutput {
    assert_eq!(journal.len(), 96, "unexpected journal length");
    UniquenessOutput {
        position_hash: journal[0..32].try_into().unwrap(),
        is_unique: journal[63] == 1,
        registry_snapshot_hash: journal[64..96].try_into().unwrap(),
    }
}

fn addr(hex_str: &str) -> Result<[u8; 20]> {
    let bytes = hex::decode(hex_str.trim_start_matches("0x")).context("invalid hex address")?;
    bytes.try_into().map_err(|_| anyhow::anyhow!("address must be 20 bytes"))
}

fn hash32(hex_str: &str) -> Result<[u8; 32]> {
    let bytes = hex::decode(hex_str.trim_start_matches("0x")).context("invalid hex hash")?;
    bytes.try_into().map_err(|_| anyhow::anyhow!("hash must be 32 bytes"))
}

/// Big-endian uint256 encoding of a chain id, matching Solidity's `abi.encodePacked(uint256)`.
fn chain_id_bytes(id: u64) -> [u8; 32] {
    let mut out = [0u8; 32];
    out[24..].copy_from_slice(&id.to_be_bytes());
    out
}

/// Parses CLI args `<borrower> <collateral_asset> <debt_asset> <chain_id> [registry_json]` into
/// an UniquenessInput. `registry_json` is a JSON array of "0x"-prefixed 32-byte hex strings
/// (the off-chain agent's reconstructed history of prior LiquidationRegistry.Registered events),
/// defaulting to `[]` for a fresh registry. Falls back to the original hardcoded demo scenario
/// (the live Sepolia mock deployment's addresses) when invoked with no args at all, so `cargo
/// run` with no arguments still works exactly as before for quick manual/dev-mode checks.
fn parse_input() -> Result<UniquenessInput> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        return Ok(UniquenessInput {
            borrower: addr("0x6f6737d935bB2Ace342C454da4102dfa1b724EC8")?,
            collateral_asset: addr("0xADE871D1791435B6a028EEE17103aee1372cf270")?,
            debt_asset: addr("0xADE871D1791435B6a028EEE17103aee1372cf270")?,
            chain_id: chain_id_bytes(11_155_111),
            registry: vec![],
        });
    }

    if args.len() < 4 {
        anyhow::bail!(
            "usage: host <borrower> <collateral_asset> <debt_asset> <chain_id> [registry_json]"
        );
    }

    let chain_id: u64 = args[3].parse().context("chain_id must be a decimal integer")?;
    let registry_json = args.get(4).map(String::as_str).unwrap_or("[]");
    let registry_hex: Vec<String> = serde_json::from_str(registry_json).context("registry_json must be a JSON array of strings")?;
    let registry = registry_hex.iter().map(|h| hash32(h)).collect::<Result<Vec<_>>>()?;

    Ok(UniquenessInput {
        borrower: addr(&args[0])?,
        collateral_asset: addr(&args[1])?,
        debt_asset: addr(&args[2])?,
        chain_id: chain_id_bytes(chain_id),
        registry,
    })
}

fn main() -> Result<()> {
    let input = parse_input()?;

    eprintln!("\n╔══════════════════════════════════════════════════════════╗");
    eprintln!("║   Maat · Rule 1 · Liquidation Position Uniqueness Proof ║");
    eprintln!("║   NTH MOMENT · SuperbVulture / KeeperHub                ║");
    eprintln!("╚══════════════════════════════════════════════════════════╝\n");
    eprintln!("Position details:");
    eprintln!("  Borrower         : 0x{}", hex::encode(input.borrower));
    eprintln!("  Collateral asset : 0x{}", hex::encode(input.collateral_asset));
    eprintln!("  Debt asset       : 0x{}", hex::encode(input.debt_asset));
    eprintln!("  Chain id         : {}", u64::from_be_bytes(input.chain_id[24..].try_into().unwrap()));
    eprintln!("  Registry size    : {} entries\n", input.registry.len());

    // ── Prove ────────────────────────────────────────────────────────────────
    eprintln!("Generating ZK proof...");
    let env = ExecutorEnv::builder().write(&input)?.build()?;
    // Groth16 is the receipt kind actually verifiable on-chain (small, constant-size SNARK);
    // the default `ProverOpts` would instead produce a Composite (STARK) receipt, which
    // `receipt.verify()` below accepts locally but MaatVerifier's on-chain router cannot — RISC
    // Zero has no on-chain STARK/succinct verifier for Ethereum, Groth16 wrapping is mandatory.
    // Requesting Groth16 without the `cuda` feature requires Docker
    // (risczero/risc0-groth16-prover); with `cuda` enabled (see host/Cargo.toml), it instead
    // runs natively via risc0-groth16-sys on an NVIDIA GPU, no Docker needed. Under
    // RISC0_DEV_MODE a fake receipt is produced either way, regardless of the requested kind.
    let receipt = default_prover()
        .prove_with_opts(env, LIQUIDATION_GUEST_ELF, &ProverOpts::groth16())?
        .receipt;

    // ── Verify ───────────────────────────────────────────────────────────────
    receipt.verify(LIQUIDATION_GUEST_ID)?;
    eprintln!("✓ Proof verified locally\n");

    let (kind, seal): (&str, Vec<u8>) = match &receipt.inner {
        risc0_zkvm::InnerReceipt::Composite(_) => ("Composite", vec![]),
        risc0_zkvm::InnerReceipt::Succinct(_) => ("Succinct", vec![]),
        risc0_zkvm::InnerReceipt::Groth16(r) => ("Groth16", r.seal.clone()),
        risc0_zkvm::InnerReceipt::Fake(_) => ("Fake", vec![]),
        _ => ("Unknown", vec![]),
    };
    eprintln!("Receipt kind: {kind}");
    if kind != "Groth16" {
        eprintln!(
            "WARNING: not a Groth16 receipt — MaatVerifier's on-chain RISC0_VERIFIER cannot \
             accept this seal. Only a genuine Groth16 receipt (built with Docker or Bonsai) is \
             usable on-chain; this is fine for local/dev-mode wiring checks only."
        );
    }

    // ── Decode output ──────────────────────────────────────────────────────────
    let output = decode_output(&receipt.journal.bytes);

    eprintln!("╔══════════════════════════════════════════════════════════╗");
    eprintln!("║   RESULT                                                 ║");
    eprintln!("╠══════════════════════════════════════════════════════════╣");
    eprintln!("║  Position hash : {}...  ║", &hex::encode(output.position_hash)[..20]);
    eprintln!(
        "║  Unique        : {}                                   ║",
        if output.is_unique { "✓ YES — safe to liquidate" } else { "✗ NO  — ALREADY LIQUIDATED" }
    );
    eprintln!("║  Registry      : {}... ║", &hex::encode(output.registry_snapshot_hash)[..20]);
    eprintln!("╚══════════════════════════════════════════════════════════╝\n");

    // Machine-readable result on stdout only — callers (e.g. the Python agent) should read
    // exactly one line of JSON from stdout and treat everything above as human-facing log noise.
    let result = serde_json::json!({
        "position_hash": format!("0x{}", hex::encode(output.position_hash)),
        "is_unique": output.is_unique,
        "registry_snapshot_hash": format!("0x{}", hex::encode(output.registry_snapshot_hash)),
        "seal": format!("0x{}", hex::encode(seal)),
        "journal": format!("0x{}", hex::encode(&receipt.journal.bytes)),
        "receipt_kind": kind,
    });
    println!("{result}");

    Ok(())
}
