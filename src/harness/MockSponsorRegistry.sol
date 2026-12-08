// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ISponsorRegistry} from "../interfaces/ISponsorRegistry.sol";

/// @title MockSponsorRegistry: a local model of the Atlantic SponsorRegistry for payer tests
/// @notice Models what a payer author needs: ERC-165 probes on deposit, per-payer max gas price, full-balance
///         withdrawals with a 256-block claim delay, and block-level settlement with
///         `charged = min(owed, L_prev, L_final)` (spec "Settlement and fee split").
/// @dev Each behaviour is tagged with where the model comes from:
///      [SPEC] pharos-proposal sponsored_transaction.md · [LIVE] observed on Atlantic · [FORK] the real registry
///      bytecode run on a local fork (test/fork) · [REPORTED] other builders.
contract MockSponsorRegistry is ISponsorRegistry {
    uint256 public constant CLAIM_DELAY_BLOCKS = 256; // [FORK] withdrawalOf readyBlock = request block + 256

    mapping(address => uint256) public lockedBalanceOf;
    mapping(address => uint256) public maxGasPriceOf;

    struct Withdrawal {
        uint256 amount;
        uint256 readyBlock;
    }

    mapping(address => Withdrawal) internal _withdrawal;

    // Settlement bookkeeping for the current block
    mapping(address => uint256) public owed;
    mapping(address => uint256) public lockedAtBlockStart; // L_prev
    mapping(address => uint256) internal _snapBlock;
    address[] internal _owedPayers;

    event Locked(address indexed payer, uint256 amount, uint256 newBalance);
    event Settled(address indexed payer, uint256 owed, uint256 charged);

    error InterfaceProbeFailed(bytes4 id);
    error MustWithdrawFullBalance();
    error WithdrawalPending();
    error NotReady();
    error NothingToClaim();

    function lock() external payable {
        _lock(msg.sender);
    }

    function lockFor(address payer) external payable {
        _lock(payer);
    }

    function _lock(address payer) internal {
        if (payer.code.length != 0) _probe(payer); // [SPEC] empty-code payers skip detection
        _snapshot(payer);
        lockedBalanceOf[payer] += msg.value;
        emit Locked(payer, msg.value, lockedBalanceOf[payer]);
    }

    /// @dev [SPEC] three STATICCALL probes, 30k gas each, exact canonical booleans, in this order.
    ///      [FORK] the live registry's lockFor made no probe calls, so the probe may happen elsewhere (e.g. in the
    ///      node). Kept here as the stricter check: a payer that passes it passes either way.
    function _probe(address payer) internal view {
        _expect(payer, 0x01ffc9a7, true);
        _expect(payer, 0xffffffff, false);
        _expect(payer, 0x1e0cf379, true);
    }

    function _expect(address payer, bytes4 id, bool want) internal view {
        (bool ok, bytes memory ret) = payer.staticcall{gas: 30_000}(abi.encodeWithSelector(0x01ffc9a7, id));
        if (!ok || ret.length != 32 || keccak256(ret) != keccak256(abi.encode(want))) {
            revert InterfaceProbeFailed(id);
        }
    }

    function setMaxGasPrice(uint256 p) external {
        maxGasPriceOf[msg.sender] = p;
    }

    /// @dev [REPORTED] the amount must equal the whole locked balance.
    ///      [FORK] the balance stays locked until `claim`; the pending request alone makes the vault ineligible.
    function withdraw(uint256 amount) external {
        if (_withdrawal[msg.sender].amount != 0) revert WithdrawalPending();
        if (amount != lockedBalanceOf[msg.sender] || amount == 0) revert MustWithdrawFullBalance();
        _withdrawal[msg.sender] = Withdrawal(amount, block.number + CLAIM_DELAY_BLOCKS);
    }

    function claim() external {
        Withdrawal memory w = _withdrawal[msg.sender];
        if (w.amount == 0) revert NothingToClaim();
        if (block.number < w.readyBlock) revert NotReady();
        delete _withdrawal[msg.sender];
        _snapshot(msg.sender);
        lockedBalanceOf[msg.sender] -= w.amount;
        (bool ok,) = msg.sender.call{value: w.amount}("");
        require(ok, "claim transfer failed");
    }

    function withdrawalOf(address payer) external view returns (uint256 amount, uint256 readyBlock) {
        Withdrawal memory w = _withdrawal[payer];
        return (w.amount, w.readyBlock);
    }

    // ---------------------------------------------------------------------------------------- harness hooks

    /// @notice Record a fee obligation for `payer` in the current block (called by PayerHarness).
    function recordObligation(address payer, uint256 amount) external {
        _snapshot(payer);
        if (owed[payer] == 0) _owedPayers.push(payer);
        owed[payer] += amount;
    }

    /// @notice [SPEC] block-level settlement: charged = min(owed, L_prev, L_final).
    function settleBlock() external {
        for (uint256 i; i < _owedPayers.length; ++i) {
            address p = _owedPayers[i];
            uint256 lFinal = lockedBalanceOf[p];
            uint256 lPrev = lockedAtBlockStart[p];
            uint256 o = owed[p];
            uint256 charged = o < lPrev ? o : lPrev;
            if (lFinal < charged) charged = lFinal;
            lockedBalanceOf[p] = lFinal - charged;
            owed[p] = 0;
            emit Settled(p, o, charged);
        }
        delete _owedPayers;
    }

    function _snapshot(address payer) internal {
        if (_snapBlock[payer] != block.number + 1) {
            _snapBlock[payer] = block.number + 1;
            lockedAtBlockStart[payer] = lockedBalanceOf[payer];
        }
    }

    function isWithdrawalPending(address payer) external view returns (bool) {
        return _withdrawal[payer].amount != 0;
    }
}
