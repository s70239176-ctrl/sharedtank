// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title ISponsorRegistry: the subset of the Atlantic SponsorRegistry a payer uses
/// @notice Atlantic: 0x6971878d08a820dcd2ac83a879752788ade4f6c5 (ERC-1967 proxy).
/// @dev Selectors were checked against the deployed implementation. Behaviour notes and their status:
///      - `lock` / `lockFor` probe a code-bearing payer with ERC-165 (0x01ffc9a7 true, 0xffffffff false,
///        0x1e0cf379 true) before accepting funds. Source: spec.
///      - A payer is eligible only while `lockedBalanceOf >= W = 1000 * 20_000_000 * maxGasPriceOf` and no
///        withdrawal is pending. M = 1000 is read from chain config. G = 20M is reported by other builders,
///        and the formula matches the official sponsors' 1000 PHRS at 20 gwei.
///      - `withdraw` must be the full locked balance; `claim` works 256 blocks later. Reported by other builders, unverified.
interface ISponsorRegistry {
    function lock() external payable;
    function lockFor(address payer) external payable;
    function setMaxGasPrice(uint256 maxGasPrice) external;
    function withdraw(uint256 amount) external;
    function claim() external;
    function lockedBalanceOf(address payer) external view returns (uint256);
    function maxGasPriceOf(address payer) external view returns (uint256);
    function withdrawalOf(address payer) external view returns (uint256 amount, uint256 readyBlock);
}
