// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ColdChainEscrow} from "../ColdChainEscrow.sol";
import {IDeliveryVerifier} from "../AgentEscrow.sol";

/// @title ColdChainTripVerifier
/// @notice Turns a device-attested, quorum-approved cold-chain trip into an objective
///         delivery proof for a Verifier-mode mandate. The proof is the trip's final
///         evidence commitment; the adapter accepts it only when the linked
///         ColdChainEscrow actually RELEASED (clean panel majority, no timeout), to the
///         same seller, for the same buyer, with exactly that keccak evidence chain.
///         The mandate's buyer therefore pays a seller's agent only when attested
///         hardware evidence says the goods arrived compliant.
///
///         Two hardening rules:
///           - **One trip, one payment.** A consumed evidence commitment never
///             verifies again, so one attested shipment cannot settle several mandates.
///           - **Only the bound AgentEscrow can consume a proof.** Otherwise anyone
///             could call the adapter directly, burn the commitment and strand the
///             seller's payment until the mandate expired.
contract ColdChainTripVerifier is IDeliveryVerifier {
    error ZeroAddress();
    error OnlyAgentEscrow(address sender);

    /// @dev The one AgentEscrow allowed to redeem this trip's evidence.
    address public immutable agentEscrow;
    ColdChainEscrow public immutable escrow;

    /// @dev evidence commitment => already settled a mandate.
    mapping(bytes32 => bool) public consumed;

    constructor(address agentEscrow_, ColdChainEscrow tripEscrow_) {
        if (agentEscrow_ == address(0) || address(tripEscrow_) == address(0)) {
            revert ZeroAddress();
        }
        agentEscrow = agentEscrow_;
        escrow = tripEscrow_;
    }

    /// @notice proof = abi.encode(bytes32 evidenceCommitment) of the trip.
    ///         Marks the commitment as consumed when it verifies.
    function verify(bytes32, address buyer, address seller, bytes calldata proof)
        external
        returns (bool)
    {
        if (msg.sender != agentEscrow) revert OnlyAgentEscrow(msg.sender);
        if (proof.length != 32) return false;
        bytes32 commitment = abi.decode(proof, (bytes32));
        if (commitment == bytes32(0) || consumed[commitment]) return false;

        ColdChainEscrow e = escrow;
        bool delivered = e.state() == ColdChainEscrow.TripState.Completed
            && !e.timedOut() && !e.majorityBreached()
            && e.buyer() == buyer && e.seller() == seller
            && e.evidenceHash() == commitment;
        if (delivered) consumed[commitment] = true;

        return delivered;
    }

    /// @notice Read-only check: would this trip commitment verify right now? Lets a
    ///         seller's agent wait for the right moment without touching state.
    function preview(bytes32 commitment, address buyer, address seller)
        external
        view
        returns (bool)
    {
        if (commitment == bytes32(0) || consumed[commitment]) return false;
        ColdChainEscrow e = escrow;
        return e.state() == ColdChainEscrow.TripState.Completed
            && !e.timedOut() && !e.majorityBreached()
            && e.buyer() == buyer && e.seller() == seller
            && e.evidenceHash() == commitment;
    }
}
