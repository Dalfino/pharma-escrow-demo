// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @dev Minimal smart-contract wallet (ERC-1271) controlled by one secp256k1 key:
///      proves that mandates signed for contract-wallet buyers verify on-chain.
contract ERC1271Wallet {
    using ECDSA for bytes32;

    /// @dev Key that signs on the wallet's behalf (the mandate signer in the tests).
    address public immutable owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        return owner == hash.recover(signature) ? this.isValidSignature.selector : bytes4(0);
    }

    /// @dev Test-only executor (e.g. token approvals).
    function exec(address target, bytes calldata data) external {
        (bool ok, ) = target.call(data);
        require(ok, "wallet call failed");
    }
}
