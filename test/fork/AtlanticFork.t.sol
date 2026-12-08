// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {SharedTankPayer} from "../../src/SharedTankPayer.sol";
import {ISponsorRegistry} from "../../src/interfaces/ISponsorRegistry.sol";

/// @notice Runs the payer's funding and exit lifecycle against the REAL Atlantic SponsorRegistry bytecode on a
///         local fork. Read-only against the RPC: nothing is broadcast. Skipped unless PHAROS_RPC_URL is set.
///         FOUNDRY_PROFILE=fork PHAROS_RPC_URL=<rpc> forge test --match-path "test/fork/*"
///         The registry uses Cancun opcodes (the fork profile sets evm_version = cancun). Atlantic's RPC rejects
///         EIP-1898 block objects, which Foundry's fork backend sends, so point PHAROS_RPC_URL at a proxy that
///         rewrites them to hex numbers.
contract AtlanticForkTest is Test {
    ISponsorRegistry constant REG = ISponsorRegistry(0x6971878D08a820dCd2ac83a879752788aDE4F6C5);
    uint256 constant P = 1.2 gwei;
    address owner = makeAddr("owner");
    address pharos = makeAddr("pharos");
    SharedTankPayer tank;
    bool forked;

    function setUp() public {
        string memory rpc = vm.envOr("PHAROS_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        // Atlantic rejects EIP-1898 block objects; a pinned number keeps the fork backend on plain hex numbers.
        uint256 pin = vm.envOr("PHAROS_FORK_BLOCK", uint256(0));
        if (pin == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, pin);
        forked = true;
        assertEq(block.chainid, 688689, "not Atlantic");
        tank = new SharedTankPayer(REG, owner);
    }

    function test_fork_fullLifecycle_fundsReturn() public {
        vm.skip(!forked);
        // 1. Price cap and ERC-165 probes on lockFor (what Pharos would call)
        vm.prank(owner);
        tank.setVaultMaxGasPrice(P);
        assertEq(REG.maxGasPriceOf(address(tank)), P, "setMaxGasPrice");
        vm.deal(pharos, 30 ether);
        vm.prank(pharos);
        REG.lockFor{value: 30 ether}(address(tank));
        assertEq(REG.lockedBalanceOf(address(tank)), 30 ether, "lockFor probes pass");

        // 2. A tenant deposit goes through tank -> registry.lock
        address admin = makeAddr("tenantAdmin");
        vm.deal(admin, 1 ether);
        vm.prank(admin);
        tank.createTenant{value: 0.5 ether}(admin, address(0), 2 gwei, 0, 0, 0, true);
        assertEq(REG.lockedBalanceOf(address(tank)), 30.5 ether);
        vm.roll(block.number + 1);
        tank.checkpoint();
        assertEq(tank.floatBalance(), 30 ether, "Pharos top-up is float");

        // 3. Exit: full withdrawal, wait, claim, pay everyone out
        vm.prank(owner);
        tank.startMaintenance();
        // [LIVE, fork] the balance stays locked while the withdrawal is pending; the pending request alone
        // makes the vault ineligible. (Other builders reported that funds leave at once: they do not.)
        assertEq(REG.lockedBalanceOf(address(tank)), 30.5 ether, "still locked while pending");
        (uint256 amount, uint256 ready) = _withdrawal();
        assertEq(amount, 30.5 ether, "pending withdrawal recorded");
        emit log_named_uint("withdrawal ready block - now", ready > block.number ? ready - block.number : 0);

        vm.roll(block.number + 300);
        vm.warp(block.timestamp + 3600);
        vm.prank(owner);
        tank.finishMaintenance(true);
        assertEq(address(tank).balance, 30.5 ether, "claim paid the payer");

        uint256 o0 = owner.balance;
        vm.prank(owner);
        tank.withdrawPayout();
        assertEq(owner.balance - o0, 30 ether, "operator gets the float back to return to Pharos");
        uint256 a0 = admin.balance;
        vm.prank(admin);
        tank.withdrawPayout();
        assertEq(admin.balance - a0, 0.5 ether, "tenant gets its credit");
    }

    function _withdrawal() internal view returns (uint256 amount, uint256 ready) {
        (bool ok, bytes memory ret) =
            address(REG).staticcall(abi.encodeWithSignature("withdrawalOf(address)", address(tank)));
        require(ok, "withdrawalOf");
        if (ret.length >= 64) (amount, ready) = abi.decode(ret, (uint256, uint256));
        else if (ret.length >= 32) amount = abi.decode(ret, (uint256));
    }
}
