// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {LiquidationRegistry} from "../src/LiquidationRegistry.sol";
import {MaatVerifier} from "../src/MaatVerifier.sol";
import {IRiscZeroVerifier, Receipt} from "risc0-ethereum/IRiscZeroVerifier.sol";

/// @dev Accepts any seal unconditionally, so tests exercise MaatVerifier's own application-level
///      checks (position-hash binding, uniqueness, registry snapshot) in isolation from the
///      actual Groth16 pairing verification, which real proofs from the Rule 1 circuit satisfy.
contract MockRiscZeroVerifier is IRiscZeroVerifier {
    function verify(bytes calldata, bytes32, bytes32) external pure override {}
    function verifyIntegrity(Receipt calldata) external pure override {}
}

contract MaatVerifierTest is Test {
    LiquidationRegistry registry;
    MaatVerifier maatVerifier;
    MockRiscZeroVerifier mockVerifier;

    address owner = makeAddr("owner");
    address executor = makeAddr("executor");
    address stranger = makeAddr("stranger");

    address borrower = makeAddr("borrower");
    address collateralAsset = makeAddr("collateralAsset");
    address debtAsset = makeAddr("debtAsset");

    function setUp() public {
        registry = new LiquidationRegistry(owner);
        mockVerifier = new MockRiscZeroVerifier();
        maatVerifier = new MaatVerifier(owner, address(mockVerifier), bytes32(uint256(1)), address(registry));

        vm.prank(owner);
        registry.setVerifier(address(maatVerifier));
        vm.prank(owner);
        maatVerifier.setExecutor(executor);
    }

    function _positionHash() internal view returns (bytes32) {
        return keccak256(abi.encodePacked(borrower, collateralAsset, debtAsset, block.chainid));
    }

    function _journal(bytes32 positionHash, bool isUnique, bytes32 registrySnapshotHash)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(positionHash, isUnique, registrySnapshotHash);
    }

    // ---------------------------------------------------------------------
    // Access control
    // ---------------------------------------------------------------------

    function test_revertsForNonExecutor() public {
        bytes memory journal = _journal(_positionHash(), true, bytes32(0));

        vm.prank(stranger);
        vm.expectRevert(MaatVerifier.Unauthorized.selector);
        maatVerifier.verifyAndRegister(borrower, collateralAsset, debtAsset, "", journal);
    }

    function test_setExecutor_onlyOwner() public {
        MaatVerifier fresh = new MaatVerifier(owner, address(mockVerifier), bytes32(uint256(1)), address(registry));

        vm.prank(stranger);
        vm.expectRevert(MaatVerifier.Unauthorized.selector);
        fresh.setExecutor(executor);
    }

    function test_setExecutor_lockedAfterFirstSet() public {
        vm.prank(owner);
        vm.expectRevert(MaatVerifier.ExecutorAlreadySet.selector);
        maatVerifier.setExecutor(stranger);
    }

    // ---------------------------------------------------------------------
    // Proof-to-call binding
    // ---------------------------------------------------------------------

    function test_revertsOnMismatchedPositionHash() public {
        // Proof was built for a different borrower than the one actually passed in — the
        // classic "replay this valid-looking proof against a different position" attack.
        bytes32 wrongHash = keccak256(abi.encodePacked(makeAddr("someoneElse"), collateralAsset, debtAsset, block.chainid));
        bytes memory journal = _journal(wrongHash, true, bytes32(0));

        vm.prank(executor);
        vm.expectRevert(MaatVerifier.InvalidPositionHash.selector);
        maatVerifier.verifyAndRegister(borrower, collateralAsset, debtAsset, "", journal);
    }

    function test_revertsWhenProofSaysNotUnique() public {
        bytes memory journal = _journal(_positionHash(), false, bytes32(0));

        vm.prank(executor);
        vm.expectRevert(MaatVerifier.PositionNotUnique.selector);
        maatVerifier.verifyAndRegister(borrower, collateralAsset, debtAsset, "", journal);
    }

    function test_revertsOnStaleRegistrySnapshot() public {
        // Snapshot doesn't match the registry's current (empty) accumulator — as if the proof
        // was built against some other, non-existent registry state.
        bytes memory journal = _journal(_positionHash(), true, keccak256("not the real accumulator"));

        vm.prank(executor);
        vm.expectRevert(MaatVerifier.StaleRegistrySnapshot.selector);
        maatVerifier.verifyAndRegister(borrower, collateralAsset, debtAsset, "", journal);
    }

    // ---------------------------------------------------------------------
    // Happy path + double-liquidation race
    // ---------------------------------------------------------------------

    function test_verifyAndRegister_success() public {
        bytes32 positionHash = _positionHash();
        bytes memory journal = _journal(positionHash, true, bytes32(0));

        vm.prank(executor);
        bytes32 returnedHash = maatVerifier.verifyAndRegister(borrower, collateralAsset, debtAsset, "", journal);

        assertEq(returnedHash, positionHash);
        assertTrue(registry.isLiquidated(positionHash));
        assertEq(registry.registryHash(), keccak256(abi.encodePacked(bytes32(0), positionHash)));
    }

    function test_revertsOnDoubleLiquidation_SameBlockSnapshot() public {
        // Two "racing" liquidators both built their proof against the same (empty) registry
        // snapshot. The first lands and registers; replaying the second's identical proof must
        // fail even though its journal looks internally valid, because the registry has moved on.
        bytes32 positionHash = _positionHash();
        bytes memory journal = _journal(positionHash, true, bytes32(0));

        vm.prank(executor);
        maatVerifier.verifyAndRegister(borrower, collateralAsset, debtAsset, "", journal);

        vm.prank(executor);
        vm.expectRevert(MaatVerifier.StaleRegistrySnapshot.selector);
        maatVerifier.verifyAndRegister(borrower, collateralAsset, debtAsset, "", journal);
    }

    function test_freshProofAfterRegistration_succeedsForDifferentPosition() public {
        bytes32 firstHash = _positionHash();
        vm.prank(executor);
        maatVerifier.verifyAndRegister(borrower, collateralAsset, debtAsset, "", _journal(firstHash, true, bytes32(0)));

        // A different position, proved against the now-updated registry snapshot, still works.
        address otherBorrower = makeAddr("otherBorrower");
        bytes32 secondHash = keccak256(abi.encodePacked(otherBorrower, collateralAsset, debtAsset, block.chainid));
        bytes32 currentSnapshot = registry.registryHash();

        vm.prank(executor);
        bytes32 returnedHash =
            maatVerifier.verifyAndRegister(otherBorrower, collateralAsset, debtAsset, "", _journal(secondHash, true, currentSnapshot));

        assertEq(returnedHash, secondHash);
        assertTrue(registry.isLiquidated(secondHash));
    }

    // ---------------------------------------------------------------------
    // LiquidationRegistry direct access control
    // ---------------------------------------------------------------------

    function test_registry_onlyVerifierCanRegister() public {
        vm.prank(stranger);
        vm.expectRevert(LiquidationRegistry.Unauthorized.selector);
        registry.register(bytes32(uint256(1)));
    }

    function test_registry_setVerifier_lockedAfterFirstSet() public {
        vm.prank(owner);
        vm.expectRevert(LiquidationRegistry.VerifierAlreadySet.selector);
        registry.setVerifier(stranger);
    }
}
