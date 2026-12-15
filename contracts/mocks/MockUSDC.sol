// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title MockUSDC
/// @notice Local/test stand-in for Circle's USDC (6 decimals) with a public faucet mint.
///         Used by the Hardhat demo and Foundry tests; never used on Sepolia, where
///         the real Circle testnet USDC address is configured via .env.
contract MockUSDC is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_)
        ERC20(name_, symbol_)
    {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    /// @notice Open faucet for local demos and tests.
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
