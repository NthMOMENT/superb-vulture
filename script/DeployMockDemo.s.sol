// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {Script, console} from "forge-std/Script.sol";
import {AaveLiquidator} from "../src/AaveLiquidator.sol";
import {LiquidationRegistry} from "../src/LiquidationRegistry.sol";
import {MaatVerifier} from "../src/MaatVerifier.sol";
import {ImageID} from "../src/ImageID.sol";
import {MockERC20, MockPool, MockAddressesProvider} from "../test/mocks/MockAave.sol";

/// @notice Testnet-only demo deploy: stands up the same mock Aave V3 surface used by
///         test/AaveLiquidator.t.sol (MockPool + MockAddressesProvider + two MockERC20s), plus
///         LiquidationRegistry + MaatVerifier, so a KeeperHub workflow has a real, ZK-gated
///         liquidation call to trigger without depending on an organically undercollateralized
///         position existing on a public Aave testnet market. MockPool.liquidationCall always
///         succeeds regardless of the `user` param, so any address can be passed as the
///         "borrower" for demo purposes.
contract DeployMockDemo is Script {
    function run()
        external
        returns (
            AaveLiquidator liquidator,
            MaatVerifier maatVerifier,
            LiquidationRegistry registry,
            MockPool pool,
            MockAddressesProvider provider,
            MockERC20 debtToken,
            MockERC20 collateralToken
        )
    {
        address owner = vm.envAddress("OWNER");
        address risc0Verifier = vm.envAddress("RISC0_VERIFIER");

        vm.startBroadcast();
        pool = new MockPool();
        provider = new MockAddressesProvider(address(pool));

        // See Deploy.s.sol: registry/verifier "owner" is a deploy-time-only bootstrapping role,
        // separate from AaveLiquidator's `owner` (KeeperHub's wallet). Image ID comes from the
        // auto-generated src/ImageID.sol, not an env var — see Deploy.s.sol's NatSpec.
        registry = new LiquidationRegistry(msg.sender);
        maatVerifier = new MaatVerifier(msg.sender, risc0Verifier, ImageID.LIQUIDATION_GUEST_ID, address(registry));
        registry.setVerifier(address(maatVerifier));

        liquidator = new AaveLiquidator(address(provider), owner, address(maatVerifier));
        maatVerifier.setExecutor(address(liquidator));

        debtToken = new MockERC20("DEMO_DEBT");
        collateralToken = new MockERC20("DEMO_COLLATERAL");
        vm.stopBroadcast();

        console.log("LiquidationRegistry:", address(registry));
        console.log("MaatVerifier:", address(maatVerifier));
        console.log("MockPool:", address(pool));
        console.log("MockAddressesProvider:", address(provider));
        console.log("AaveLiquidator:", address(liquidator));
        console.log("Debt token (DEMO_DEBT):", address(debtToken));
        console.log("Collateral token (DEMO_COLLATERAL):", address(collateralToken));
    }
}
