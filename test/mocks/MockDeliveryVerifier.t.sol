// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IDeliveryVerifier} from "../../contracts/AgentEscrow.sol";

/// @dev Configurable verifier for the invariant suite (keeps fuzzing light — the real
///      ColdChainTripVerifier is exercised by the unit tests). Accepts a proof only
///      when it matches the valid proof registered for that mandate; `broken` makes
///      every call revert, proving a failing verifier can never release funds.
contract MockDeliveryVerifier is IDeliveryVerifier {
    error Broken();

    mapping(bytes32 => bytes) public validProof;
    bool public broken;

    function setValidProof(bytes32 mandateId, bytes calldata proof) external {
        validProof[mandateId] = proof;
    }

    function setBroken(bool broken_) external {
        broken = broken_;
    }

    function verify(bytes32 mandateId, address, address, bytes calldata proof)
        external
        view
        returns (bool)
    {
        if (broken) revert Broken();
        return proof.length != 0 && keccak256(validProof[mandateId]) == keccak256(proof);
    }
}
