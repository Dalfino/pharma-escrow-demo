// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/// @title EvidenceMerkle
/// @notice Privacy-preserving cold-chain evidence: a seller commits ONE Merkle
///         root per trip instead of publishing every temperature reading.
///         Later, individual readings are disclosed with inclusion proofs —
///         to a regulator, an insurer, a buyer's auditor — without exposing
///         the whole trip. Anyone (or any contract) can verify a disclosed
///         reading on-chain, which makes conditional logic possible: an
///         insurance payout gated on proving "reading #42 was 8.3 °C at 14:05".
///
/// Selective disclosure is the gap in most supply-chain ledger designs: they
/// publish everything (competitors lose commercial sensitivity) or nothing
/// (auditors get nothing). A commitment + paid proofs is the middle path —
/// and the proof itself becomes an x402-sellable resource.
///
/// Leaves are DOUBLE-HASHED (keccak256(bytes.concat(keccak256(data)))) — the
/// OpenZeppelin convention — so a leaf value can never double as an interior
/// node (second-preimage / fraud-proof ambiguity).
contract EvidenceMerkle {
    /// @notice tripId -> merkle root over the canonical reading set
    mapping(bytes32 => bytes32) public roots;
    /// @notice tripId -> number of readings under the root (self-describing disclosures)
    mapping(bytes32 => uint256) public leafCounts;
    /// @notice who committed (the seller's agent wallet at delivery time)
    mapping(bytes32 => address) public committer;

    uint256 public tripsCommitted;

    event RootCommitted(
        bytes32 indexed tripId, bytes32 indexed root, uint256 leafCount,
        address indexed committer, uint64 blockTimestamp);

    error RootAlreadyCommitted(bytes32 tripId);
    error EmptyRoot();

    /// @notice Canonical leaf for one reading. `sensor` is the device address
    ///         (P-256 attested identity); `celsiusMilli` is the temperature in
    ///         thousandths of a degree (int32, e.g. 4100 = 4.100 °C, -2500 = −2.5 °C);
    ///         `takenAt` the unix second the reading was taken; `tag` free-form
    ///         linkage (e.g. keccak of the ML-DSA signature over the reading).
    function readingLeaf(address sensor, int32 celsiusMilli, uint64 takenAt, bytes32 tag)
        external pure returns (bytes32)
    {
        return _leaf(abi.encode(sensor, celsiusMilli, takenAt, tag));
    }

    /// @notice Commit the whole trip privately. One commit per trip, ever —
    ///         re-committing would let a seller shop for a flattering tree.
    function commit(bytes32 tripId, bytes32 root, uint256 leafCount) external {
        if (root == bytes32(0)) revert EmptyRoot();
        if (roots[tripId] != bytes32(0)) revert RootAlreadyCommitted(tripId);
        roots[tripId] = root;
        leafCounts[tripId] = leafCount;
        committer[tripId] = msg.sender;
        tripsCommitted += 1;
        emit RootCommitted(tripId, root, leafCount, msg.sender, uint64(block.timestamp));
    }

    /// @notice Verify that `leaf` (a disclosed reading, canonical form) is
    ///         part of the committed trip. Permissionless and view — other
    ///         contracts can gate money on it.
    function verifyReading(bytes32 tripId, bytes32[] calldata proof, bytes32 leaf)
        external view returns (bool)
    {
        bytes32 root = roots[tripId];
        if (root == bytes32(0)) return false;
        return MerkleProof.verify(proof, root, leaf);
    }

    /// @notice Convenience: verify a raw reading against a committed trip.
    function verifyReading(
        bytes32 tripId,
        bytes32[] calldata proof,
        address sensor, int32 celsiusMilli, uint64 takenAt, bytes32 tag
    ) external view returns (bool) {
        return this.verifyReading(tripId, proof, _leaf(abi.encode(sensor, celsiusMilli, takenAt, tag)));
    }

    function _leaf(bytes memory data) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(data)));
    }
}
