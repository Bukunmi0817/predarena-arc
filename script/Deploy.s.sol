// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/PredArena.sol";

contract DeployPredArena is Script {
    function run() external {
        address usdc     = vm.envAddress("USDC_ADDRESS");
        address treasury = vm.envAddress("TREASURY_ADDRESS");

        vm.startBroadcast();
        PredArena arena = new PredArena(usdc, treasury);
        vm.stopBroadcast();

        console.log("-------------------------------------");
        console.log("PredArena deployed at:", address(arena));
        console.log("USDC address:         ", usdc);
        console.log("Treasury:             ", treasury);
        console.log("-------------------------------------");
    }
}
