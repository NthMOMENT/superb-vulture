// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {Script, console} from "forge-std/Script.sol";
import {AaveLiquidator} from "../src/AaveLiquidator.sol";

/// @notice Deploys AaveLiquidator. Set ADDRESSES_PROVIDER and OWNER env vars per network
///         before running (see README for per-chain Aave PoolAddressesProvider addresses).
contract Deploy is Script {
    function run() external returns (AaveLiquidator liquidator) {
        address addressesProvider = vm.envAddress("ADDRESSES_PROVIDER");
        address owner = vm.envOr("OWNER", msg.sender);

        vm.startBroadcast();
        liquidator = new AaveLiquidator(addressesProvider, owner);
        vm.stopBroadcast();

        console.log("AaveLiquidator deployed at:", address(liquidator));
    }
}
