// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {Script, console} from "forge-std/Script.sol";
import {AaveLiquidator} from "../src/AaveLiquidator.sol";
import {MockERC20, MockPool, MockAddressesProvider} from "../test/mocks/MockAave.sol";

/// @notice Testnet-only demo deploy: stands up the same mock Aave V3 surface used by
///         test/AaveLiquidator.t.sol (MockPool + MockAddressesProvider + two MockERC20s) so a
///         KeeperHub workflow has a real liquidation call to trigger without depending on an
///         organically undercollateralized position existing on a public Aave testnet market.
///         MockPool.liquidationCall always succeeds regardless of the `user` param, so any
///         address can be passed as the "borrower" for demo purposes.
contract DeployMockDemo is Script {
    function run()
        external
        returns (
            AaveLiquidator liquidator,
            MockPool pool,
            MockAddressesProvider provider,
            MockERC20 debtToken,
            MockERC20 collateralToken
        )
    {
        address owner = vm.envAddress("OWNER");

        vm.startBroadcast();
        pool = new MockPool();
        provider = new MockAddressesProvider(address(pool));
        liquidator = new AaveLiquidator(address(provider), owner);
        debtToken = new MockERC20("DEMO_DEBT");
        collateralToken = new MockERC20("DEMO_COLLATERAL");
        vm.stopBroadcast();

        console.log("MockPool:", address(pool));
        console.log("MockAddressesProvider:", address(provider));
        console.log("AaveLiquidator:", address(liquidator));
        console.log("Debt token (DEMO_DEBT):", address(debtToken));
        console.log("Collateral token (DEMO_COLLATERAL):", address(collateralToken));
    }
}
