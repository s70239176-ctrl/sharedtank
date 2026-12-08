// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {SharedTankPayer} from "../src/SharedTankPayer.sol";
import {ISponsorRegistry} from "../src/interfaces/ISponsorRegistry.sol";

/// @notice Deploy SharedTankPayer to Pharos Atlantic. The broadcaster becomes the owner (operator).
///         Funding is separate: the vault needs >= W = 1000 * 20M * P locked before any 0x53 tx is admitted.
///         forge script script/Deploy.s.sol --rpc-url <rpc> --account <keystore> --broadcast
contract Deploy is Script {
    uint256 constant ATLANTIC = 688689;
    ISponsorRegistry constant REGISTRY = ISponsorRegistry(0x6971878D08a820dCd2ac83a879752788aDE4F6C5);
    uint256 constant VAULT_MAX_GAS_PRICE = 1.2 gwei; // W = 24 PHRS. Base fee is 1 gwei, tip 0.

    function run() external returns (SharedTankPayer tank) {
        require(block.chainid == ATLANTIC, "not Pharos Atlantic");
        require(address(REGISTRY).code.length != 0, "registry missing");

        vm.startBroadcast();
        address operator = msg.sender;
        tank = new SharedTankPayer(REGISTRY, operator);
        tank.setVaultMaxGasPrice(VAULT_MAX_GAS_PRICE);
        vm.stopBroadcast();

        require(tank.owner() == operator, "owner");
        require(REGISTRY.maxGasPriceOf(address(tank)) == VAULT_MAX_GAS_PRICE, "max gas price");
        require(tank.supportsInterface(0x1e0cf379) && tank.supportsInterface(0x01ffc9a7), "erc165");

        console.log("SharedTankPayer:", address(tank));
        console.log("operator:       ", operator);
        console.log("vault P (wei):  ", VAULT_MAX_GAS_PRICE);
        console.log("water level W:  ", 1000 * 20_000_000 * VAULT_MAX_GAS_PRICE);
    }
}
