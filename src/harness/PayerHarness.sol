// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ISponsor} from "../interfaces/ISponsor.sol";
import {MockSponsorRegistry} from "./MockSponsorRegistry.sol";

/// @title PayerHarness: replay how a Pharos node drives a contract payer for a 0x53 transaction
/// @notice Inherit this in a Foundry test and call `sendSponsored` to run a sponsored transaction through any
///         `ISponsor` payer, with the node's validation, authorization and settlement semantics. No node needed.
/// @dev Semantics, and where each comes from:
///   [SPEC]     pharos-proposal sponsored_transaction.md
///   [LIVE]     observed on Atlantic (v18/v19)
///   [REPORTED] reported by other challenge builders, not yet re-verified by us
///   [MODEL]    a simplification of this harness
///
///   1. Admission: maxFee >= baseFee; vault locked >= W = M*G*P; no pending withdrawal; maxFee <= P.
///      Failure means the tx is not admitted and nothing is charged.                        [SPEC][REPORTED]
///   2. ctx is built from the tx in the EIP field order (field 4 = gasLimit).                 [SPEC][LIVE]
///   3. willPay is called with msg.sender == tx.origin == sender, value 0, and
///      gas = min(min(G, 20M), gasLimit - intrinsic).                                         [SPEC]
///   4. Authorization succeeds only on a canonical 32-byte `true`.                            [SPEC]
///   5. On failure the authorization frame is rolled back, BUT the tx is still included: status 0, the sender's
///      nonce is consumed and the SENDER pays gasUsed. The spec says such a tx is invalid.  [LIVE] (overrides SPEC)
///   6. On success willPay's writes persist. The body runs as sender; a body revert keeps the payer
///      obligation and the willPay writes.                                                   [SPEC]
///   7. The payer obligation gasUsed * effectiveGasPrice is settled from the vault at block end
///      (`endBlock`) as min(owed, L_prev, L_final).                                          [SPEC]
///   8. Gas: intrinsic = 21000 + calldata cost of data and payerData (EIP-2028 rates). No refunds, no
///      access-list or EIP-7623 floor pricing. The SELFDESTRUCT ban is not enforced.         [MODEL]
///   9. Frame gas comes from `vm.lastFrameGas()`. Under Foundry's `isolate` mode (the default in recent
///      versions) each call from the test runs as its own tx: storage costs are realistic (cold first access, no
///      cross-tx dirty-slot discounts) but the figure includes 21000 + calldata, which the harness subtracts.
///      Checked on anvil: willPay frame = eth_estimateGas - 21000 - calldata, to the gas.
///      Without isolation, slots touched earlier in the same test look warm and dirty, so later frames are
///      under-counted; run harness tests with isolation on.                                  [MODEL]
abstract contract PayerHarness is Test {
    address public constant ATLANTIC_SPONSOR_REGISTRY = 0x6971878D08a820dCd2ac83a879752788aDE4F6C5;
    uint256 public constant MAX_TXS_PER_BLOCK = 1000; // M, Atlantic chain config consensus.max_block_txs_size
    uint256 public constant MAX_GAS_PER_TX = 20_000_000; // G [REPORTED]
    uint256 public constant AUTH_GAS_CAP = 20_000_000; // [SPEC]

    MockSponsorRegistry public sponsorRegistry;

    bool private _isolated; // Foundry runs each call from the test body as its own tx
    address private _noop;

    enum Outcome {
        NOT_ADMITTED, // funding or fee check failed: never included, nothing charged
        REJECTED_SENDER_PAYS, // willPay refused: included with status 0, sender billed   [LIVE]
        SUCCESS_PAYER_PAYS, // body succeeded
        REVERTED_PAYER_PAYS // body reverted after approval: payer still pays, quota stays consumed
    }

    struct SponsoredTx {
        address sender;
        address payer;
        address to;
        uint256 value;
        bytes data;
        bytes payerData;
        uint64 gasLimit;
        uint256 maxFeePerGas;
        uint256 maxPriorityFeePerGas;
    }

    struct Result {
        Outcome outcome;
        string notAdmittedReason;
        uint256 intrinsicGas;
        uint256 authGasUsed;
        uint256 bodyGasUsed;
        uint256 gasUsed;
        uint256 effectiveGasPrice;
        uint256 payerOwed; // recorded against the vault, settled at endBlock
        uint256 senderCharged; // only on REJECTED_SENDER_PAYS
        bytes bodyReturn;
    }

    /// @notice Deploy the registry model at the real Atlantic address, so payers with a hard-coded registry work.
    function _setUpSponsorRegistry() internal returns (MockSponsorRegistry) {
        MockSponsorRegistry impl = new MockSponsorRegistry();
        vm.etch(ATLANTIC_SPONSOR_REGISTRY, address(impl).code);
        sponsorRegistry = MockSponsorRegistry(ATLANTIC_SPONSOR_REGISTRY);
        _noop = address(new NoOp());
        return sponsorRegistry;
    }

    /// @dev Run in the test body, not setUp: Foundry isolates calls only there.
    function _calibrate() internal {
        (bool ok,) = _noop.call("");
        require(ok, "calibration");
        _isolated = vm.lastFrameGas().gasTotalUsed >= 21_000;
    }

    /// @dev Gas used inside the last call frame, net of the per-tx intrinsic that isolation adds.
    function _lastFrameGas(bytes memory callData) internal view returns (uint256 g) {
        g = vm.lastFrameGas().gasTotalUsed;
        uint256 overhead = _overheadFor(callData);
        g = g > overhead ? g - overhead : 0;
    }

    function waterLevel(address payer) public view returns (uint256) {
        return MAX_TXS_PER_BLOCK * MAX_GAS_PER_TX * sponsorRegistry.maxGasPriceOf(payer);
    }

    function buildContext(SponsoredTx memory t) public view returns (ISponsor.PaymentContext memory ctx) {
        ISponsor.Call[] memory calls = new ISponsor.Call[](1);
        calls[0] = ISponsor.Call({to: t.to, value: t.value, data: t.data});
        ctx = ISponsor.PaymentContext({
            chainId: block.chainid,
            sender: t.sender,
            nonce: uint64(vm.getNonce(t.sender)),
            gasLimit: t.gasLimit,
            maxFeePerGas: t.maxFeePerGas,
            maxPriorityFeePerGas: t.maxPriorityFeePerGas,
            calls: calls,
            payerData: t.payerData
        });
    }

    function intrinsicGas(bytes memory data, bytes memory payerData) public pure returns (uint256 g) {
        g = 21_000 + _calldataCost(data) + _calldataCost(payerData);
    }

    /// @notice Run one sponsored transaction through `t.payer` as a Pharos node would.
    function sendSponsored(SponsoredTx memory t) internal returns (Result memory r) {
        // 1. Admission [SPEC][REPORTED]
        r.notAdmittedReason = _admission(t);
        if (bytes(r.notAdmittedReason).length != 0) return r;
        r.intrinsicGas = intrinsicGas(t.data, t.payerData);
        if (t.gasLimit < r.intrinsicGas) {
            r.notAdmittedReason = "INTRINSIC_GAS_TOO_LOW";
            return r;
        }
        uint256 prio = t.maxPriorityFeePerGas;
        if (prio > t.maxFeePerGas - block.basefee) prio = t.maxFeePerGas - block.basefee;
        r.effectiveGasPrice = block.basefee + prio;

        // 2-4. Authorization [SPEC]
        _calibrate();
        uint256 snap = vm.snapshotState();
        if (!_authorize(t, r)) {
            // 5. [LIVE] rolled back, yet included: the sender pays and the nonce is consumed.
            vm.revertToState(snap);
            vm.txGasPrice(r.effectiveGasPrice);
            r.outcome = Outcome.REJECTED_SENDER_PAYS;
            r.gasUsed = r.intrinsicGas + r.authGasUsed;
            r.senderCharged = r.gasUsed * r.effectiveGasPrice;
            uint256 bal = t.sender.balance;
            vm.deal(t.sender, bal > r.senderCharged ? bal - r.senderCharged : 0);
            _bumpNonce(t.sender);
            return r;
        }
        vm.deleteStateSnapshot(snap); // accepted path: keep every willPay write

        // 6. Body [SPEC]
        _runBody(t, r);

        // 7. Obligation [SPEC]
        r.gasUsed = r.intrinsicGas + r.authGasUsed + r.bodyGasUsed;
        r.payerOwed = r.gasUsed * r.effectiveGasPrice;
        sponsorRegistry.recordObligation(t.payer, r.payerOwed);
        _bumpNonce(t.sender);
    }

    function _admission(SponsoredTx memory t) internal view returns (string memory) {
        if (t.maxFeePerGas < block.basefee || t.maxPriorityFeePerGas > t.maxFeePerGas) return "FEE_BELOW_BASE_FEE";
        uint256 w = waterLevel(t.payer);
        if (w == 0 || sponsorRegistry.lockedBalanceOf(t.payer) < w) return "SPONSOR_BELOW_WATER_LEVEL"; // 164
        if (sponsorRegistry.isWithdrawalPending(t.payer)) return "SPONSOR_WITHDRAWAL_PENDING";
        if (t.maxFeePerGas > sponsorRegistry.maxGasPriceOf(t.payer)) return "SPONSOR_GASPRICE_TOO_HIGH"; // 165
        return "";
    }

    function _authorize(SponsoredTx memory t, Result memory r) internal returns (bool authOk) {
        bytes memory callData = abi.encodeCall(ISponsor.willPay, (buildContext(t)));
        uint256 authGas = uint256(t.gasLimit) - r.intrinsicGas;
        if (authGas > AUTH_GAS_CAP) authGas = AUTH_GAS_CAP;
        address payer = t.payer;
        vm.txGasPrice(r.effectiveGasPrice);
        vm.prank(t.sender, t.sender);
        (bool ok, bytes memory ret) = payer.call{gas: authGas + _overheadFor(callData)}(callData);
        uint256 used = _lastFrameGas(callData);
        r.authGasUsed = used > authGas ? authGas : used;
        authOk = ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1;
    }

    function _runBody(SponsoredTx memory t, Result memory r) internal {
        uint256 bodyGas = uint256(t.gasLimit) - r.intrinsicGas - r.authGasUsed;
        if (t.value != 0) {
            vm.deal(t.sender, t.sender.balance - t.value); // value comes from the sender [SPEC]
            vm.deal(address(this), address(this).balance + t.value);
        }
        address to = t.to;
        bytes memory data = t.data;
        uint256 value = t.value;
        vm.prank(t.sender, t.sender);
        (bool bodyOk, bytes memory bodyRet) = to.call{value: value, gas: bodyGas + _overheadFor(data)}(data);
        uint256 used = _lastFrameGas(data);
        r.bodyGasUsed = used > bodyGas ? bodyGas : used;
        if (!bodyOk && value != 0) {
            vm.deal(t.sender, t.sender.balance + value); // value transfer reverts with the body [SPEC]
        }
        r.bodyReturn = bodyRet;
        r.outcome = bodyOk ? Outcome.SUCCESS_PAYER_PAYS : Outcome.REVERTED_PAYER_PAYS;
    }

    /// @dev Under isolate the forwarded gas must also cover the per-call tx intrinsic, or the frame starves.
    function _overheadFor(bytes memory callData) internal view returns (uint256) {
        return _isolated ? 21_000 + _calldataCost(callData) : 0;
    }

    function _bumpNonce(address a) internal {
        vm.setNonce(a, uint64(vm.getNonce(a) + 1));
    }

    /// @notice Settle all payer obligations for this block, then advance to the next block.
    function endBlock() internal {
        sponsorRegistry.settleBlock();
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
    }

    function _calldataCost(bytes memory b) internal pure returns (uint256 c) {
        for (uint256 i; i < b.length; ++i) {
            c += b[i] == 0 ? 4 : 16;
        }
    }
}

contract NoOp {
    fallback() external payable {}
}
