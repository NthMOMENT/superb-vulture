#![no_main]
risc0_zkvm::guest::entry!(main);

use risc0_zkvm::guest::env;
use serde::{Deserialize, Serialize};
use sha3::{Digest, Keccak256};

#[derive(Serialize, Deserialize)]
pub struct UniquenessInput {
    pub borrower: [u8; 20],
    pub collateral_asset: [u8; 20],
    pub debt_asset: [u8; 20],
    /// Big-endian uint256, byte-for-byte what Solidity's `abi.encodePacked` emits for a
    /// `uint256 chainId` — keeps `compute_position_hash` reproducible on-chain.
    pub chain_id: [u8; 32],
    /// Ordered history of previously-registered position hashes, exactly matching
    /// LiquidationRegistry's on-chain accumulator (see `hash_registry_chain`).
    pub registry: Vec<[u8; 32]>,
}

#[derive(Serialize, Deserialize)]
pub struct UniquenessOutput {
    pub position_hash: [u8; 32],
    pub is_unique: bool,
    pub registry_snapshot_hash: [u8; 32],
}

fn main() {
    let input: UniquenessInput = env::read();

    let position_hash = compute_position_hash(&input);
    let is_unique = !input.registry.contains(&position_hash);
    let registry_snapshot_hash = hash_registry_chain(&input.registry);

    // Committed as a plain `abi.encode(bytes32, bool, bytes32)`-equivalent byte layout (three
    // 32-byte words) rather than risc0's default serde journal format, so MaatVerifier can
    // decode it on-chain with a plain `abi.decode(journal, (bytes32, bool, bytes32))` instead of
    // depending on risc0's internal word-serialization scheme.
    env::commit_slice(&encode_output(&UniquenessOutput {
        position_hash,
        is_unique,
        registry_snapshot_hash,
    }));
}

fn encode_output(output: &UniquenessOutput) -> [u8; 96] {
    let mut journal = [0u8; 96];
    journal[0..32].copy_from_slice(&output.position_hash);
    if output.is_unique {
        journal[63] = 1;
    }
    journal[64..96].copy_from_slice(&output.registry_snapshot_hash);
    journal
}

/// keccak256(borrower || collateral_asset || debt_asset || chain_id), matching
/// `keccak256(abi.encodePacked(borrower, collateralAsset, debtAsset, chainId))` in Solidity so
/// MaatVerifier can recompute this on-chain from the call's own arguments and bind the proof to
/// this specific liquidation rather than accepting it for any position.
fn compute_position_hash(input: &UniquenessInput) -> [u8; 32] {
    let mut h = Keccak256::new();
    h.update(input.borrower);
    h.update(input.collateral_asset);
    h.update(input.debt_asset);
    h.update(input.chain_id);
    h.finalize().into()
}

/// Rolling hash-chain accumulator: acc_0 = 0x00..00, acc_i = keccak256(acc_{i-1} || entry_i).
/// LiquidationRegistry maintains the identical accumulator as a single on-chain bytes32, so
/// verifying `registry_snapshot_hash` against live registry state is an O(1) storage read
/// instead of requiring the full (unboundedly growing) registry list in every transaction.
fn hash_registry_chain(registry: &[[u8; 32]]) -> [u8; 32] {
    let mut acc = [0u8; 32];
    for entry in registry {
        let mut h = Keccak256::new();
        h.update(acc);
        h.update(entry);
        acc = h.finalize().into();
    }
    acc
}
