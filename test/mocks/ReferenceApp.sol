// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Stand-in for the challenge reference app: positive integers succeed, 0 reverts at the application level.
contract ReferenceApp {
    mapping(address => uint256) public lastInput;
    uint256 public calls;

    error ZeroInput();

    function run(uint256 input) external returns (uint256) {
        if (input == 0) revert ZeroInput();
        lastInput[msg.sender] = input;
        ++calls;
        return input;
    }

    function ping() external pure returns (bool) {
        return true;
    }
}
