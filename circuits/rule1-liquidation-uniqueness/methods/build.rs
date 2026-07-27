fn main() {
    let guests = risc0_build::embed_methods();

    // Regenerates src/ImageID.sol (repo root) with the guest's real, current image ID every
    // time this circuit is built — MaatVerifier's deploy script imports LIQUIDATION_GUEST_ID
    // from there rather than a hand-copied constant, so it can never drift from the actual
    // compiled guest binary. Elf.sol's path is build-machine-specific (per risc0-build-ethereum's
    // own docs) and isn't needed by anything in this repo, so it's generated into an ignored
    // scratch location instead of the Foundry src/ tree. Absolute paths (via
    // CARGO_MANIFEST_DIR) rather than relative ones, since build scripts' CWD isn't guaranteed.
    let manifest_dir = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let repo_root = manifest_dir.join("../../..");
    let image_id_sol_path = repo_root.join("src/ImageID.sol");
    let elf_sol_path = manifest_dir.join("generated/Elf.sol");
    std::fs::create_dir_all(elf_sol_path.parent().unwrap()).expect("failed to create generated/ dir");

    risc0_build_ethereum::generate_solidity_files(
        &guests,
        &risc0_build_ethereum::Options::default()
            .with_image_id_sol_path(image_id_sol_path)
            .with_elf_sol_path(elf_sol_path),
    )
    .expect("failed to generate ImageID.sol");
}
