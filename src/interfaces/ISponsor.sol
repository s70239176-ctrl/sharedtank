// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title ISponsor: the Pharos native sponsorship (tx type 0x53) payer interface
/// @notice The node calls `willPay` while validating a 0x53 transaction that names this contract as `payer`.
///         The call is non-static, `msg.sender == tx.origin == sender`, value is 0, and depth is 1.
///         Writes persist if the call returns canonical `true`, even when the transaction body later reverts.
/// @dev Field order follows PharosNetwork/pharos-proposal `proposals/sponsored_transaction.md`.
///      Verified on Atlantic: field 4 is the transaction gas limit. The starter kit's `contextFlags` /
///      `gasLimit` / `maxFeePerGas` labelling of fields 4–6 is wrong. Both layouts share the selector
///      0x1e0cf379 because their ABI types are identical, so a mislabelled struct compiles and fails silently.
interface ISponsor {
    struct Call {
        address to; // zero address for contract creation
        uint256 value;
        bytes data;
    }

    struct PaymentContext {
        uint256 chainId;
        address sender; // recovered transaction sender
        uint64 nonce; // sender nonce of this transaction
        uint64 gasLimit; // transaction gas limit
        uint256 maxFeePerGas;
        uint256 maxPriorityFeePerGas;
        Call[] calls; // exactly one element per the spec
        bytes payerData; // passed through unchanged; interpreted by the payer
    }

    /// @return willing Authorization succeeds only on the canonical ABI encoding of `true`.
    function willPay(PaymentContext calldata ctx) external returns (bool willing);
}
