// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Malicious ERC20 that re-enters the escrow from inside `transfer` /
///      `transferFrom`. The attack payload is configurable so one mock covers both
///      settlement paths (fund via transferFrom, release via transfer).
contract ReentrantAgentToken is ERC20 {
    address public attackTarget;
    bytes public attackData;

    constructor() ERC20("Reentrant Agent Token", "rAGENT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setAttack(address target, bytes calldata data) external {
        attackTarget = target;
        attackData = data;
    }

    function _reenter() private {
        if (attackTarget != address(0)) {
            (bool ok, ) = attackTarget.call(attackData);
            ok; // result irrelevant: the inner call must revert via nonReentrant
        }
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        _reenter();
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        _reenter();
        return super.transferFrom(from, to, amount);
    }
}
