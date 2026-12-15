// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title ComplianceCertificate
/// @notice ERC-721 "certificate of compliance" minted by the ColdChainEscrow when a
///         shipment completes with a clean temperature log. Each certificate pins the
///         escrow's final evidence commitment (the keccak hash chain over all readings),
///         so the token metadata is anchored to verifiable on-chain evidence.
contract ComplianceCertificate is ERC721, Ownable {
    error OnlyMinter();
    error MinterAlreadySet();

    /// @notice Contract allowed to mint (assigned once to the ColdChainEscrow address).
    address public minter;

    /// @dev token id => final evidence commitment of the certified shipment.
    mapping(uint256 => bytes32) public evidenceCommitments;

    string private _baseTokenURI;
    uint256 private _nextTokenId;

    event CertificateMinted(address indexed to, uint256 indexed tokenId, bytes32 evidenceCommitment);
    event MinterSet(address indexed minter);

    constructor(string memory baseTokenURI_) ERC721("ColdChain Compliance Certificate", "CCC") Ownable(msg.sender) {
        _baseTokenURI = baseTokenURI_;
    }

    /// @notice Assign the escrow contract as the sole minter. One-shot: resolves the
    ///         escrow <-> certificate deployment circular dependency.
    function setMinter(address minter_) external onlyOwner {
        if (minter != address(0)) revert MinterAlreadySet();
        if (minter_ == address(0)) revert OnlyMinter(); // zero minter is meaningless
        minter = minter_;
        emit MinterSet(minter_);
    }

    function setBaseTokenURI(string calldata baseTokenURI_) external onlyOwner {
        _baseTokenURI = baseTokenURI_;
    }

    /// @notice Mint a compliance certificate for a completed, compliant shipment.
    ///         Called only by the escrow contract after it releases payment.
    function mintCertificate(address to, bytes32 evidenceCommitment) external {
        if (msg.sender != minter) revert OnlyMinter();
        uint256 tokenId = _nextTokenId++;
        evidenceCommitments[tokenId] = evidenceCommitment;
        _safeMint(to, tokenId);
        // emit after the state effects complete (checks-effects-interactions)
        emit CertificateMinted(to, tokenId, evidenceCommitment);
    }

    function _baseURI() internal view override returns (string memory) {
        return _baseTokenURI;
    }

    /// @notice Total certificates minted so far.
    function totalMinted() external view returns (uint256) {
        return _nextTokenId;
    }
}
