// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {AgentEscrow} from "../contracts/AgentEscrow.sol";
import {MockUSDC} from "../contracts/mocks/MockUSDC.sol";
import {MockDeliveryVerifier} from "./mocks/MockDeliveryVerifier.t.sol";

/// @dev Shared fixtures for all AgentEscrow tests: one buyer wallet key that signs
///      mandates, a seller, and the three mandate modes (Reveal / Accept / Verifier).
abstract contract AgentEscrowBase is Test {
    MockUSDC internal usdc;
    AgentEscrow internal escrow;
    MockDeliveryVerifier internal verifier;

    address internal buyer;
    uint256 internal constant BUYER_PK = 0xA11CE5; // the buyer's wallet key
    address internal seller = makeAddr("agent-seller");

    // Reveal mode: the deliverable is a decryption key; the mandate commits to its hash
    bytes32 internal constant PREIMAGE = keccak256("qc-report-decryption-key");
    bytes32 internal constant KEY_HASH = keccak256(abi.encodePacked(PREIMAGE));
    bytes32 internal constant SCOPE = keccak256("QC stability report Q-7731");
    uint256 internal constant AMOUNT = 1_000e6; // 1,000 USDC (6 decimals)
    uint64 internal constant EXPIRY = 1 days;
    uint64 internal constant REVIEW_WINDOW = 1 hours;
    uint256 internal constant BUYER_SUPPLY = 1_000_000e6;

    function setUp() public virtual {
        buyer = vm.addr(BUYER_PK);
        usdc = new MockUSDC("Mock USDC", "USDC", 6);
        escrow = new AgentEscrow();
        verifier = new MockDeliveryVerifier();
        usdc.mint(buyer, BUYER_SUPPLY);
    }

    function _mandate(uint256 nonce) private view returns (AgentEscrow.Mandate memory m) {
        m = AgentEscrow.Mandate({
            buyer: buyer,
            seller: seller,
            token: address(usdc),
            amount: AMOUNT,
            expiry: uint64(block.timestamp + EXPIRY),
            reviewWindow: 0,
            scope: SCOPE,
            deliverableHash: KEY_HASH,
            verifier: address(0),
            nonce: nonce
        });
    }

    function _revealMandate(uint256 nonce) internal view returns (AgentEscrow.Mandate memory m) {
        m = _mandate(nonce);
    }

    function _acceptMandate(uint256 nonce, uint64 reviewWindow)
        internal
        view
        returns (AgentEscrow.Mandate memory m)
    {
        m = _mandate(nonce);
        m.reviewWindow = reviewWindow;
        m.deliverableHash = keccak256("offer: cold-chain exception report");
    }

    function _verifierMandate(uint256 nonce) internal view returns (AgentEscrow.Mandate memory m) {
        m = _mandate(nonce);
        m.verifier = address(verifier);
        m.deliverableHash = keccak256("offer: compliant cold-chain shipment");
    }

    function _sign(bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(BUYER_PK, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev Buyer-signed mandate submitted by the buyer.
    function _open(AgentEscrow.Mandate memory m) internal returns (bytes32 id) {
        id = escrow.mandateId(m);
        escrow.open(m, _sign(id));
    }

    /// @dev Open + approve + fund in one step.
    function _openAndFund(AgentEscrow.Mandate memory m) internal returns (bytes32 id) {
        id = _open(m);
        vm.startPrank(buyer);
        usdc.approve(address(escrow), m.amount);
        escrow.fund(id);
        vm.stopPrank();
    }
}
