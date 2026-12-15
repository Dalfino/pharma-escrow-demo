// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Malicious ERC20 that reenters the escrow's `endTrip()` from within `transfer`.
///      Used to prove the reentrancy guard blocks partial settlement.
contract ReentrantUSDC is ERC20 {
    address public immutable escrowTarget;

    constructor(address escrowTarget_) ERC20("Reentrant USDC", "rUSDC") {
        escrowTarget = escrowTarget_;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        (bool ok, ) = escrowTarget.call(abi.encodeWithSignature("endTrip()"));
        ok; // result irrelevant: endTrip must revert via nonReentrant
        return super.transfer(to, amount);
    }
}
