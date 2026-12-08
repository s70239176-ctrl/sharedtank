// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Script, console} from "forge-std/Script.sol";
import {MockSponsorRegistry} from "../src/harness/MockSponsorRegistry.sol";
import {SharedTankPayer} from "../src/SharedTankPayer.sol";
import {ISponsorRegistry} from "../src/interfaces/ISponsorRegistry.sol";
import {ReferenceApp} from "../test/mocks/ReferenceApp.sol";

/// @notice Local anvil only. Deploys registry model, app and payer so willPay gas can be checked with
///         `cast estimate` against the harness figures. Never point this at Atlantic: it deploys the mock registry.
contract LocalStack is Script {
    function run(address user) external {
        vm.startBroadcast();
        MockSponsorRegistry reg = new MockSponsorRegistry();
        ReferenceApp app = new ReferenceApp();
        SharedTankPayer tank = new SharedTankPayer(ISponsorRegistry(address(reg)), msg.sender);
        tank.setVaultMaxGasPrice(1.2 gwei);
        tank.fundFloat{value: 25 ether}();
        tank.createTenant{value: 1 ether}(msg.sender, address(0), 2 gwei, 0, 0, 0.01 ether, true);
        tank.setGasCap(1, address(app), ReferenceApp.run.selector, 300_000);
        address[] memory u = new address[](1);
        u[0] = user;
        tank.setAllowed(1, u, true);
        vm.stopBroadcast();
        console.log("TANK", address(tank));
        console.log("APP", address(app));
    }
}
