// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev Certificate stand-in whose mint always reverts, proving that a broken
///      certificate contract can never trap an already-released payment.
contract FailingCertificate {
    error AlwaysFails();

    function mintCertificate(address, bytes32) external pure {
        revert AlwaysFails();
    }
}
