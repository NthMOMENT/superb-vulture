// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {Test} from "forge-std/Test.sol";
import {AaveLiquidator} from "../src/AaveLiquidator.sol";
import {LiquidationRegistry} from "../src/LiquidationRegistry.sol";
import {MaatVerifier} from "../src/MaatVerifier.sol";
import {IRiscZeroVerifier, Receipt} from "risc0-ethereum/IRiscZeroVerifier.sol";
import {MockERC20, MockPool, MockAddressesProvider} from "./mocks/MockAave.sol";

/// @dev Accepts any seal unconditionally, so these tests exercise AaveLiquidator/MaatVerifier
///      wiring without needing a genuine Groth16 proof from the Rule 1 circuit.
contract MockRiscZeroVerifier is IRiscZeroVerifier {
    function verify(bytes calldata, bytes32, bytes32) external pure override {}
    function verifyIntegrity(Receipt calldata) external pure override {}
}

contract AaveLiquidatorTest is Test {
    AaveLiquidator liquidator;
    MockPool pool;
    MockERC20 debtToken;
    MockERC20 collateralToken;
    LiquidationRegistry registry;
    MaatVerifier maatVerifier;

    address owner = makeAddr("owner");
    address borrower = makeAddr("borrower");
    address stranger = makeAddr("stranger");

    function setUp() public {
        pool = new MockPool();
        MockAddressesProvider provider = new MockAddressesProvider(address(pool));

        registry = new LiquidationRegistry(owner);
        MockRiscZeroVerifier mockVerifier = new MockRiscZeroVerifier();
        maatVerifier = new MaatVerifier(owner, address(mockVerifier), bytes32(uint256(1)), address(registry));
        vm.prank(owner);
        registry.setVerifier(address(maatVerifier));

        liquidator = new AaveLiquidator(address(provider), owner, address(maatVerifier));

        vm.prank(owner);
        maatVerifier.setExecutor(address(liquidator));

        debtToken = new MockERC20("DEBT");
        collateralToken = new MockERC20("COLLATERAL");
    }

    /// @dev Builds a journal MaatVerifier accepts as the first-ever liquidation of this position
    ///      (registry snapshot hash 0x00 = this test's fresh, empty LiquidationRegistry).
    function _buildProof(address borrower_, address collateralAsset, address debtAsset)
        internal
        view
        returns (bytes memory seal, bytes memory journal)
    {
        bytes32 positionHash = keccak256(abi.encodePacked(borrower_, collateralAsset, debtAsset, block.chainid));
        seal = "";
        journal = abi.encode(positionHash, true, bytes32(0));
    }

    function _baseParams() internal view returns (AaveLiquidator.LiquidationParams memory) {
        return AaveLiquidator.LiquidationParams({
            collateralAsset: address(debtToken),
            debtAsset: address(debtToken),
            user: borrower,
            debtToCover: 1_000e18,
            minProfit: 1,
            swapTarget: address(0),
            swapCalldata: ""
        });
    }

    function test_revertsForNonOwner() public {
        AaveLiquidator.LiquidationParams memory p = _baseParams();
        vm.prank(stranger);
        vm.expectRevert(AaveLiquidator.Unauthorized.selector);
        liquidator.liquidate(p, "", "");
    }

    function test_executeOperationRejectsNonPoolCaller() public {
        vm.expectRevert(AaveLiquidator.Unauthorized.selector);
        liquidator.executeOperation(address(debtToken), 1_000e18, 1e15, address(liquidator), "");
    }

    /// @dev Same-asset liquidation (collateral == debt): 5% Aave bonus vs 0.09% flash premium
    ///      should leave the contract profitable and emit the right accounting.
    function test_liquidateSameAsset_profitable() public {
        AaveLiquidator.LiquidationParams memory p = _baseParams();
        (bytes memory seal, bytes memory journal) = _buildProof(borrower, address(debtToken), address(debtToken));

        vm.prank(owner);
        liquidator.liquidate(p, seal, journal);

        // bonus 5% of 1000 = 50; premium 0.09% of 1000 = 0.9 -> profit ~49.1
        uint256 expectedProfit = 1_000e18 + (1_000e18 * 500) / 10_000 - 1_000e18 - (1_000e18 * 9) / 10_000;
        assertEq(debtToken.balanceOf(address(liquidator)), expectedProfit);
    }

    function test_liquidateRevertsWhenBelowMinProfit() public {
        AaveLiquidator.LiquidationParams memory p = _baseParams();
        p.minProfit = 1_000e18; // demand far more profit than the 5% bonus yields
        (bytes memory seal, bytes memory journal) = _buildProof(borrower, address(debtToken), address(debtToken));

        vm.prank(owner);
        vm.expectRevert();
        liquidator.liquidate(p, seal, journal);
    }

    function test_sweep_onlyOwner() public {
        AaveLiquidator.LiquidationParams memory p = _baseParams();
        (bytes memory seal, bytes memory journal) = _buildProof(borrower, address(debtToken), address(debtToken));
        vm.prank(owner);
        liquidator.liquidate(p, seal, journal);

        uint256 profit = debtToken.balanceOf(address(liquidator));

        vm.prank(stranger);
        vm.expectRevert(AaveLiquidator.Unauthorized.selector);
        liquidator.sweep(address(debtToken), profit);

        vm.prank(owner);
        liquidator.sweep(address(debtToken), profit);
        assertEq(debtToken.balanceOf(owner), profit);
    }
}
