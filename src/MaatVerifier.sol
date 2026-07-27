// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IRiscZeroVerifier} from "risc0-ethereum/IRiscZeroVerifier.sol";
import {LiquidationRegistry} from "./LiquidationRegistry.sol";

/// @title MaatVerifier
/// @notice Verifies a RISC Zero ZK proof (Rule 1 · Liquidation Uniqueness) that a liquidation
///         position hash was computed correctly from the given borrower/collateral/debt/chainId
///         and is not already present in LiquidationRegistry's current on-chain state, then
///         atomically registers it.
/// @dev Guards against a double-liquidation race: two callers racing to liquidate the same
///      position can each hold a valid-looking proof, but only the first to land registers
///      successfully — by the time the second's transaction executes, either
///      `registry.registryHash()` has moved past the snapshot its proof was built against, or
///      `registry.liquidated[positionHash]` is already true, and `verifyAndRegister` reverts.
///      `RISC0_VERIFIER` is expected to be RISC Zero's official verifier router for the target
///      network (dispatches to whichever concrete Groth16 verifier version matches the seal),
///      not a specific pinned verifier version, so this contract doesn't need redeploying as
///      RISC Zero rotates verifier versions.
contract MaatVerifier {
    error Unauthorized();
    error ExecutorAlreadySet();
    error InvalidPositionHash();
    error PositionNotUnique();
    error StaleRegistrySnapshot();

    address public immutable owner;
    IRiscZeroVerifier public immutable RISC0_VERIFIER;
    bytes32 public immutable IMAGE_ID;
    LiquidationRegistry public immutable REGISTRY;

    /// @notice The sole contract allowed to call `verifyAndRegister` (SuperbVulture), wired in
    ///         once after it's deployed (its own constructor needs this verifier's address, so
    ///         the two can't be created together). Restricted so nobody can grief a future
    ///         liquidation by registering a position hash without actually liquidating it.
    address public executor;

    event ExecutorSet(address executor);

    constructor(address owner_, address risc0Verifier, bytes32 imageId, address registry) {
        owner = owner_;
        RISC0_VERIFIER = IRiscZeroVerifier(risc0Verifier);
        IMAGE_ID = imageId;
        REGISTRY = LiquidationRegistry(registry);
    }

    modifier onlyExecutor() {
        if (msg.sender != executor) revert Unauthorized();
        _;
    }

    /// @notice One-time wiring of the executing liquidator's address. Irreversible once set.
    function setExecutor(address executor_) external {
        if (msg.sender != owner) revert Unauthorized();
        if (executor != address(0)) revert ExecutorAlreadySet();
        executor = executor_;
        emit ExecutorSet(executor_);
    }

    /// @param borrower Aave V3 user being liquidated.
    /// @param collateralAsset Asset seized from `borrower`.
    /// @param debtAsset Asset repaid on `borrower`'s behalf.
    /// @param seal Groth16 proof bytes from the RISC Zero prover.
    /// @param journal Raw journal bytes committed by the guest: `abi.encode(bytes32 positionHash,
    ///        bool isUnique, bytes32 registrySnapshotHash)`.
    /// @return positionHash The verified, now-registered position hash.
    function verifyAndRegister(
        address borrower,
        address collateralAsset,
        address debtAsset,
        bytes calldata seal,
        bytes calldata journal
    ) external onlyExecutor returns (bytes32 positionHash) {
        bytes32 journalDigest = sha256(journal);
        RISC0_VERIFIER.verify(seal, IMAGE_ID, journalDigest);

        bool isUnique;
        bytes32 registrySnapshotHash;
        (positionHash, isUnique, registrySnapshotHash) = abi.decode(journal, (bytes32, bool, bytes32));

        bytes32 expectedHash = keccak256(abi.encodePacked(borrower, collateralAsset, debtAsset, block.chainid));
        if (positionHash != expectedHash) revert InvalidPositionHash();
        if (!isUnique) revert PositionNotUnique();
        if (registrySnapshotHash != REGISTRY.registryHash()) revert StaleRegistrySnapshot();

        REGISTRY.register(positionHash);
    }
}
