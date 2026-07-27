// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title LiquidationRegistry
/// @notice On-chain registry of liquidated Aave V3 position hashes, guarding against double
///         liquidation. Only `verifier` (MaatVerifier's address, wired in once after deployment)
///         may register new entries.
/// @dev `registryHash` is a rolling hash-chain accumulator — acc_0 = 0, acc_i =
///      keccak256(acc_{i-1} || positionHash_i) — mirroring the Rule 1 guest circuit's
///      `hash_registry_chain` exactly. A ZK uniqueness proof commits to a
///      `registry_snapshot_hash` computed the same way over whatever registry history the prover
///      supplied off-chain; MaatVerifier requires that value to equal this contract's current
///      `registryHash` before accepting the proof. That single O(1) storage comparison is what
///      rejects a proof built against a stale snapshot (i.e. someone else registered a
///      liquidation after the proof was generated) without ever needing the full registry
///      history on-chain.
contract LiquidationRegistry {
    error Unauthorized();
    error AlreadyLiquidated(bytes32 positionHash);
    error VerifierAlreadySet();

    address public immutable owner;
    address public verifier;

    mapping(bytes32 => bool) public liquidated;
    bytes32 public registryHash;

    event Registered(bytes32 indexed positionHash, bytes32 registryHash);
    event VerifierSet(address verifier);

    constructor(address owner_) {
        owner = owner_;
    }

    modifier onlyVerifier() {
        if (msg.sender != verifier) revert Unauthorized();
        _;
    }

    /// @notice One-time wiring of MaatVerifier's address, done after it's deployed (its own
    ///         constructor needs this registry's address, so the two can't be created together).
    ///         Irreversible once set — no admin backdoor after setup.
    function setVerifier(address verifier_) external {
        if (msg.sender != owner) revert Unauthorized();
        if (verifier != address(0)) revert VerifierAlreadySet();
        verifier = verifier_;
        emit VerifierSet(verifier_);
    }

    function isLiquidated(bytes32 positionHash) external view returns (bool) {
        return liquidated[positionHash];
    }

    function register(bytes32 positionHash) external onlyVerifier {
        if (liquidated[positionHash]) revert AlreadyLiquidated(positionHash);
        liquidated[positionHash] = true;
        registryHash = keccak256(abi.encodePacked(registryHash, positionHash));
        emit Registered(positionHash, registryHash);
    }
}
