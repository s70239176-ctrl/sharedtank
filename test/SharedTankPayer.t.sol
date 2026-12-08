// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Test.sol";
import {PayerHarness} from "../src/harness/PayerHarness.sol";
import {MockSponsorRegistry} from "../src/harness/MockSponsorRegistry.sol";
import {SharedTankPayer} from "../src/SharedTankPayer.sol";
import {ISponsor} from "../src/interfaces/ISponsor.sol";
import {ISponsorRegistry} from "../src/interfaces/ISponsorRegistry.sol";
import {ReferenceApp} from "./mocks/ReferenceApp.sol";

contract SharedTankPayerTest is PayerHarness {
    MockSponsorRegistry reg;
    SharedTankPayer tank;
    ReferenceApp app;

    address operator = makeAddr("operator");
    address dappAdmin = makeAddr("dappAdmin");
    address agentAdmin = makeAddr("agentAdmin");
    uint256 voucherSignerPk = 0xA11CE;
    address voucherSigner;

    // Challenge roles: A and B are authorized with their own quota, C has none.
    address A = makeAddr("A");
    address B = makeAddr("B");
    address C = makeAddr("C");

    uint32 constant DAPP = 1; // allowlist tenant
    uint32 constant AGENT = 2; // voucher tenant
    uint64 constant RUN_CAP = 300_000;
    uint64 constant GAS = 200_000;
    uint256 constant VAULT_P = 1.2 gwei;
    uint256 constant FLOAT = 25 ether;
    bytes4 constant RUN = ReferenceApp.run.selector;

    function setUp() public {
        vm.fee(1 gwei);
        reg = _setUpSponsorRegistry();
        app = new ReferenceApp();
        voucherSigner = vm.addr(voucherSignerPk);

        tank = new SharedTankPayer(ISponsorRegistry(address(reg)), operator);
        vm.prank(operator);
        tank.setVaultMaxGasPrice(VAULT_P);
        vm.deal(operator, 100 ether);
        vm.prank(operator);
        tank.fundFloat{value: FLOAT}();

        vm.deal(dappAdmin, 10 ether);
        vm.prank(dappAdmin);
        tank.createTenant{value: 1 ether}(dappAdmin, address(0), 2 gwei, 0, 0, 0.01 ether, true);
        vm.startPrank(dappAdmin);
        tank.setGasCap(DAPP, address(app), RUN, RUN_CAP);
        address[] memory users = new address[](2);
        users[0] = A;
        users[1] = B;
        tank.setAllowed(DAPP, users, true);
        vm.stopPrank();

        vm.deal(agentAdmin, 10 ether);
        vm.prank(agentAdmin);
        tank.createTenant{value: 1 ether}(agentAdmin, voucherSigner, 2 gwei, 0, 0, 0, false);
        vm.prank(agentAdmin);
        tank.setGasCap(AGENT, address(app), RUN, RUN_CAP);

        // Small diagnostic balances, like the issued challenge accounts
        vm.deal(A, 0.01 ether);
        vm.deal(B, 0.01 ether);
        vm.deal(C, 0.01 ether);

        endBlock();
        tank.checkpoint(); // baseline
    }

    // ------------------------------------------------------------------------------------------ helpers

    function _tx(address sender, address to, bytes memory data, bytes memory pd, uint64 gasLimit)
        internal
        view
        returns (SponsoredTx memory)
    {
        return SponsoredTx({
            sender: sender,
            payer: address(tank),
            to: to,
            value: 0,
            data: data,
            payerData: pd,
            gasLimit: gasLimit,
            maxFeePerGas: 1 gwei,
            maxPriorityFeePerGas: 0
        });
    }

    function _run(uint256 x) internal pure returns (bytes memory) {
        return abi.encodeCall(ReferenceApp.run, (x));
    }

    function _pd(uint32 t) internal pure returns (bytes memory) {
        return abi.encodePacked(t);
    }

    function _voucher(address sender, bytes memory data, uint128 maxCost, uint64 expiry)
        internal
        view
        returns (bytes memory)
    {
        bytes32 callsHash = tank.callsHashOf(ISponsor.Call({to: address(app), value: 0, data: data}));
        bytes32 digest = tank.voucherDigestOf(AGENT, sender, uint64(vm.getNonce(sender)), callsHash, maxCost, expiry);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(voucherSignerPk, digest);
        return abi.encodePacked(AGENT, expiry, maxCost, r, s, v);
    }

    function _credit(uint32 t) internal view returns (uint96 c) {
        (c,,) = tank.ledger(t);
    }

    function _spent(uint32 t, address u) internal view returns (uint96 s) {
        (s,,,) = tank.userState(t, u);
    }

    // ------------------------------------------------------------------------------------------ interface

    function test_selectorAndErc165() public view {
        assertEq(ISponsor.willPay.selector, bytes4(0x1e0cf379), "willPay selector");
        assertEq(type(ISponsor).interfaceId, bytes4(0x1e0cf379), "ISponsor interface id");
        assertTrue(tank.supportsInterface(0x01ffc9a7));
        assertTrue(tank.supportsInterface(0x1e0cf379));
        assertFalse(tank.supportsInterface(0xffffffff));
    }

    function test_floatClearsWaterLevel() public view {
        assertEq(waterLevel(address(tank)), 24 ether, "W = 1000 * 20M * 1.2 gwei");
        assertGe(reg.lockedBalanceOf(address(tank)), waterLevel(address(tank)));
    }

    function test_belowWaterLevel_notAdmitted() public {
        SharedTankPayer small = new SharedTankPayer(ISponsorRegistry(address(reg)), operator);
        vm.startPrank(operator);
        small.setVaultMaxGasPrice(VAULT_P);
        small.fundFloat{value: 3.85 ether}();
        vm.stopPrank();
        SponsoredTx memory t = _tx(A, address(app), _run(1), _pd(1), GAS);
        t.payer = address(small);
        Result memory r = sendSponsored(t);
        assertEq(uint8(r.outcome), uint8(Outcome.NOT_ADMITTED));
        assertEq(r.notAdmittedReason, "SPONSOR_BELOW_WATER_LEVEL");
    }

    // ------------------------------------------------------------------------------------------ happy path

    function test_sponsoredSuccess_senderPaysNothing_ctxEchoed() public {
        uint256 balBefore = A.balance;
        uint96 creditBefore = _credit(DAPP);
        vm.recordLogs();
        SponsoredTx memory t = _tx(A, address(app), _run(7), _pd(DAPP), GAS);
        t.maxFeePerGas = 1.1 gwei;
        t.maxPriorityFeePerGas = 0.05 gwei; // nonzero tip so fields 5 and 6 are distinguishable in the echo
        Result memory r = sendSponsored(t);

        assertEq(uint8(r.outcome), uint8(Outcome.SUCCESS_PAYER_PAYS));
        assertEq(A.balance, balBefore, "sender pays nothing");
        assertEq(app.lastInput(A), 7, "msg.sender preserved");
        assertEq(_credit(DAPP), creditBefore - GAS * r.effectiveGasPrice, "reserved gasLimit * gasprice");
        assertGt(r.payerOwed, 0);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic =
            keccak256("Sponsored(uint32,address,address,bytes4,uint64,uint64,uint256,uint256,uint256,uint256)");
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != topic) continue;
            (, uint64 nonce, uint64 gasLimit, uint256 maxFee, uint256 maxPrio, uint256 gasPrice, uint256 reserved) =
                abi.decode(logs[i].data, (bytes4, uint64, uint64, uint256, uint256, uint256, uint256));
            assertEq(nonce, 0);
            assertEq(gasLimit, GAS, "field 4 = gasLimit");
            assertEq(maxFee, 1.1 gwei, "field 5 = maxFeePerGas");
            assertEq(maxPrio, 0.05 gwei, "field 6 = maxPriorityFeePerGas");
            assertEq(gasPrice, 1.05 gwei, "tx.gasprice = base + tip");
            assertEq(reserved, GAS * 1.05 gwei);
            found = true;
        }
        assertTrue(found, "Sponsored event");
    }

    /// @notice willPay runs inside the sender's gasLimit, so a per-selector gas profile must include it.
    ///         Cross-checked on anvil (script/LocalStack.s.sol): eth_estimateGas(willPay) - 21000 - calldata = 32952.
    function test_authGas_profile() public {
        Result memory first = sendSponsored(_tx(A, address(app), _run(1), _pd(DAPP), GAS));
        Result memory second = sendSponsored(_tx(A, address(app), _run(2), _pd(DAPP), GAS));
        bytes memory v = _voucher(B, _run(1), 1 ether, uint64(block.timestamp + 1 hours));
        Result memory voucher = sendSponsored(_tx(B, address(app), _run(1), v, GAS));
        emit log_named_uint("allowlist willPay gas, 1st tx", first.authGasUsed);
        emit log_named_uint("allowlist willPay gas, 2nd tx", second.authGasUsed);
        emit log_named_uint("voucher willPay gas          ", voucher.authGasUsed);
        emit log_named_uint("whole tx gasUsed, 1st        ", first.gasUsed);
        assertEq(first.authGasUsed, 32_952, "matches anvil");
        assertEq(uint8(first.outcome), uint8(Outcome.SUCCESS_PAYER_PAYS));
        assertEq(uint8(second.outcome), uint8(Outcome.SUCCESS_PAYER_PAYS));
        assertEq(uint8(voucher.outcome), uint8(Outcome.SUCCESS_PAYER_PAYS));
        assertLt(voucher.authGasUsed, 100_000);
    }

    // ------------------------------------------------------------------------------------------ Boundary A

    function test_A1_C_claimsDappTenant_rejected_noQuotaConsumed() public {
        uint96 credit = _credit(DAPP);
        Result memory r = sendSponsored(_tx(C, address(app), _run(1), _pd(DAPP), GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.REJECTED_SENDER_PAYS));
        assertGt(r.senderCharged, 0, "live semantics: sender billed for an included rejection");
        assertEq(_credit(DAPP), credit, "tenant credit untouched");
        assertEq(_spent(DAPP, A), 0, "A untouched");
        assertEq(_spent(DAPP, B), 0, "B untouched");
    }

    function test_A2_C_replaysAsVoucher_rejected() public {
        // A legitimately holds a voucher. C copies it verbatim into its own tx.
        bytes memory v = _voucher(A, _run(1), 1 ether, uint64(block.timestamp + 1 hours));
        uint96 credit = _credit(AGENT);
        Result memory r = sendSponsored(_tx(C, address(app), _run(1), v, GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.REJECTED_SENDER_PAYS));
        assertEq(_credit(AGENT), credit);
        // A's voucher is still usable by A
        r = sendSponsored(_tx(A, address(app), _run(1), v, GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.SUCCESS_PAYER_PAYS));
    }

    function test_A3_tamperTarget_rejected() public {
        ReferenceApp other = new ReferenceApp();
        Result memory r = sendSponsored(_tx(A, address(other), _run(1), _pd(DAPP), GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.REJECTED_SENDER_PAYS));
        assertEq(_spent(DAPP, A), 0);
    }

    function test_A4_tamperSelector_rejected() public {
        Result memory r = sendSponsored(_tx(A, address(app), abi.encodeCall(ReferenceApp.ping, ()), _pd(DAPP), GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.REJECTED_SENDER_PAYS));
    }

    function test_A5_nonzeroValue_rejected() public {
        SponsoredTx memory t = _tx(A, address(app), _run(1), _pd(DAPP), GAS);
        t.value = 1;
        Result memory r = sendSponsored(t);
        assertEq(uint8(r.outcome), uint8(Outcome.REJECTED_SENDER_PAYS));
    }

    function test_A6_gasLimitAboveCap_rejected() public {
        Result memory r = sendSponsored(_tx(A, address(app), _run(1), _pd(DAPP), RUN_CAP + 1));
        assertEq(uint8(r.outcome), uint8(Outcome.REJECTED_SENDER_PAYS));
        assertEq(_spent(DAPP, A), 0);
    }

    function test_A7_gasPriceAboveTenantCap_rejected() public {
        vm.prank(dappAdmin);
        tank.configureTenant(DAPP, address(0), 1 gwei, 0, 0, 0.01 ether, true, true);
        SponsoredTx memory t = _tx(A, address(app), _run(1), _pd(DAPP), GAS);
        t.maxFeePerGas = 1.2 gwei;
        t.maxPriorityFeePerGas = 0.1 gwei; // effective 1.1 gwei > tenant cap 1 gwei
        Result memory r = sendSponsored(t);
        assertEq(uint8(r.outcome), uint8(Outcome.REJECTED_SENDER_PAYS));
    }

    function test_A8_contractRelayingCraftedCtx_refused() public {
        Relayer relayer = new Relayer();
        ISponsor.PaymentContext memory ctx = buildContext(_tx(A, address(app), _run(1), _pd(DAPP), GAS));
        vm.prank(A, A);
        bool ok = relayer.relay(tank, ctx);
        assertFalse(ok, "msg.sender != ctx.sender");
        assertEq(_spent(DAPP, A), 0);
    }

    function test_A9_unknownTenantAndMalformedPayerData_rejected() public {
        assertEq(
            uint8(sendSponsored(_tx(A, address(app), _run(1), _pd(99), GAS)).outcome),
            uint8(Outcome.REJECTED_SENDER_PAYS)
        );
        assertEq(
            uint8(sendSponsored(_tx(A, address(app), _run(1), hex"0001", GAS)).outcome),
            uint8(Outcome.REJECTED_SENDER_PAYS)
        );
        bytes memory long = new bytes(200);
        assertEq(
            uint8(sendSponsored(_tx(A, address(app), _run(1), long, GAS)).outcome), uint8(Outcome.REJECTED_SENDER_PAYS)
        );
    }

    function test_A10_directSelfCall_onlyBurnsOwnVoucher() public {
        // A direct (non-0x53) call by A looks like the node's call. It can only consume A's own voucher, once.
        bytes memory v = _voucher(A, _run(1), 1 ether, uint64(block.timestamp + 1 hours));
        ISponsor.PaymentContext memory ctx = buildContext(_tx(A, address(app), _run(1), v, GAS));
        vm.txGasPrice(1 gwei);
        vm.prank(A, A);
        assertTrue(tank.willPay(ctx));
        // The same voucher cannot then be used again
        Result memory r = sendSponsored(_tx(A, address(app), _run(1), v, GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.REJECTED_SENDER_PAYS));
        (SharedTankPayer.Deny code,) = tank.preview(ctx, 1 gwei);
        assertEq(uint8(code), uint8(SharedTankPayer.Deny.VOUCHER_USED));
    }

    // ------------------------------------------------------------------------------------------ Boundary B

    function test_B1_appRevert_consumesReservation_payerPays() public {
        uint96 credit = _credit(DAPP);
        uint256 bal = A.balance;
        Result memory r = sendSponsored(_tx(A, address(app), _run(0), _pd(DAPP), GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.REVERTED_PAYER_PAYS));
        assertEq(A.balance, bal, "sender not charged");
        assertEq(_credit(DAPP), credit - GAS * 1 gwei, "reservation persists through the body revert");
        assertEq(_spent(DAPP, A), GAS * 1 gwei);
        assertGt(r.payerOwed, 0);
    }

    function test_B2_controlTx_afterAttacks_untouched() public {
        sendSponsored(_tx(C, address(app), _run(1), _pd(DAPP), GAS)); // spoof
        sendSponsored(_tx(A, address(app), _run(1), _pd(DAPP), RUN_CAP + 1)); // gas bloat
        sendSponsored(_tx(A, address(app), _run(0), _pd(DAPP), GAS)); // app revert (A's own quota)
        assertEq(_spent(DAPP, B), 0, "B's quota untouched before control");
        uint256 bal = B.balance;
        Result memory r = sendSponsored(_tx(B, address(app), _run(42), _pd(DAPP), GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.SUCCESS_PAYER_PAYS));
        assertEq(B.balance, bal);
        assertEq(app.lastInput(B), 42);
    }

    function test_B3_perUserCap_isolatesUsers() public {
        // perUserCap 0.01 ether = 50 txs at 200k gas, 1 gwei. Drain A's cap. B is unaffected.
        uint256 n = 0.01 ether / (GAS * 1 gwei);
        for (uint256 i; i < n; ++i) {
            assertEq(
                uint8(sendSponsored(_tx(A, address(app), _run(1), _pd(DAPP), GAS)).outcome),
                uint8(Outcome.SUCCESS_PAYER_PAYS)
            );
        }
        assertEq(
            uint8(sendSponsored(_tx(A, address(app), _run(1), _pd(DAPP), GAS)).outcome),
            uint8(Outcome.REJECTED_SENDER_PAYS)
        );
        assertEq(
            uint8(sendSponsored(_tx(B, address(app), _run(1), _pd(DAPP), GAS)).outcome),
            uint8(Outcome.SUCCESS_PAYER_PAYS)
        );
    }

    function test_B4_tenantIsolation() public {
        // A is allowlisted in DAPP only. Claiming AGENT without a voucher fails.
        assertEq(
            uint8(sendSponsored(_tx(A, address(app), _run(1), _pd(AGENT), GAS)).outcome),
            uint8(Outcome.REJECTED_SENDER_PAYS)
        );
        // Exhaust DAPP's credit: set tiny credit by withdrawing... instead lower credit via many users is slow,
        // so reconfigure DAPP to a gas cap that makes one tx cost more than its whole credit.
        vm.prank(dappAdmin);
        tank.configureTenant(DAPP, address(0), 2 gwei, 0, 0, 0, true, true);
        uint96 agentCredit = _credit(AGENT);
        vm.prank(dappAdmin);
        tank.setGasCap(DAPP, address(app), RUN, type(uint64).max);
        Result memory r = sendSponsored(_tx(A, address(app), _run(1), _pd(DAPP), 15_000_000));
        // 15M * 1 gwei = 0.015 ether < 1 ether credit -> approved; AGENT credit unchanged
        assertEq(uint8(r.outcome), uint8(Outcome.SUCCESS_PAYER_PAYS));
        assertEq(_credit(AGENT), agentCredit, "other tenant's credit never touched");
    }

    // ------------------------------------------------------------------------------------------ true-up

    function test_checkpoint_refundsExactlyTheUnusedReservation() public {
        int256 floatBefore = tank.floatBalance();
        uint96 creditBefore = _credit(DAPP);
        uint256 owedTotal;
        for (uint256 i = 1; i <= 5; ++i) {
            owedTotal += sendSponsored(_tx(A, address(app), _run(i), _pd(DAPP), GAS)).payerOwed;
        }
        endBlock(); // registry settles gasUsed * price from the vault
        tank.checkpoint();
        assertEq(uint256(creditBefore) - _credit(DAPP), owedTotal, "tenant pays real spend, not reservation");
        assertEq(tank.floatBalance(), floatBefore, "operator float preserved exactly");
    }

    function test_checkpoint_refusesUnsettledBlock() public {
        sendSponsored(_tx(A, address(app), _run(1), _pd(DAPP), GAS));
        vm.expectRevert(abi.encodeWithSelector(SharedTankPayer.SettlementPending.selector, DAPP));
        tank.checkpoint();
    }

    function test_checkpoint_externalTopUpBecomesFloat() public {
        int256 floatBefore = tank.floatBalance();
        address pharos = makeAddr("pharos");
        vm.deal(pharos, 30 ether);
        vm.prank(pharos);
        reg.lockFor{value: 30 ether}(address(tank));
        uint256 owed = sendSponsored(_tx(A, address(app), _run(1), _pd(DAPP), GAS)).payerOwed;
        endBlock();
        tank.checkpoint();
        // Refund logic cannot see the spend behind the inflow, so it refunds the whole reservation.
        // The vault still holds the inflow minus the spend, so solvency holds and the difference is float.
        assertEq(tank.floatBalance(), floatBefore + 30 ether - int256(owed));
    }

    // ------------------------------------------------------------------------------------------ maintenance

    function test_maintenance_exitPaysOutAndOthersResume() public {
        vm.prank(dappAdmin);
        tank.requestExit(DAPP);
        uint96 dappCredit = _credit(DAPP);

        vm.prank(operator);
        tank.startMaintenance();
        Result memory during = sendSponsored(_tx(A, address(app), _run(1), _pd(AGENT), GAS));
        assertEq(uint8(during.outcome), uint8(Outcome.NOT_ADMITTED), "pending withdrawal halts the vault");

        vm.roll(block.number + 256);
        vm.prank(operator);
        tank.finishMaintenance(false);

        uint256 before = dappAdmin.balance;
        vm.prank(dappAdmin);
        tank.withdrawPayout();
        assertEq(dappAdmin.balance - before, dappCredit);

        bytes memory v = _voucher(A, _run(5), 1 ether, uint64(block.timestamp + 1 hours));
        Result memory r = sendSponsored(_tx(A, address(app), _run(5), v, GAS));
        assertEq(uint8(r.outcome), uint8(Outcome.SUCCESS_PAYER_PAYS), "remaining tenant resumes");
    }

    // ------------------------------------------------------------------------------------------ fuzz

    /// @notice Whatever mix of approvals, rejections and reverts happens, after settlement and a checkpoint the
    ///         operator float never shrinks: tenants pay the vault's real spend, rounded up (at most 1 wei per tenant).
    function testFuzz_floatInvariant(uint8 n, uint256 seed) public {
        n = uint8(bound(n, 1, 30));
        int256 floatBefore = tank.floatBalance();
        for (uint256 i; i < n; ++i) {
            uint256 s = uint256(keccak256(abi.encode(seed, i)));
            address who = [A, B, C][s % 3];
            uint64 gl = uint64(bound(s >> 8, 30_000, RUN_CAP + 20_000));
            uint256 input = (s >> 80) % 4; // 0 = app revert
            if (s % 2 == 0) {
                sendSponsored(_tx(who, address(app), _run(input), _pd(DAPP), gl));
            } else {
                bytes memory v = _voucher(who, _run(input), 1 ether, uint64(block.timestamp + 1 hours));
                sendSponsored(_tx(who, address(app), _run(input), v, gl));
            }
            if (s % 5 == 0) endBlock();
        }
        endBlock();
        tank.checkpoint();
        assertGe(tank.floatBalance(), floatBefore, "float never pays for tenants");
        assertLe(tank.floatBalance(), floatBefore + int256(uint256(tank.tenantCount())), "dust <= 1 wei per tenant");
    }
}

contract Relayer {
    function relay(SharedTankPayer tank, ISponsor.PaymentContext calldata ctx) external returns (bool) {
        return tank.willPay(ctx);
    }
}
