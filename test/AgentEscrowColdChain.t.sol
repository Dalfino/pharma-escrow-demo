// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {AgentEscrow} from "../contracts/AgentEscrow.sol";
import {ColdChainEscrow} from "../contracts/ColdChainEscrow.sol";
import {ColdChainTripVerifier} from "../contracts/verifiers/ColdChainTripVerifier.sol";
import {EscrowBase} from "./EscrowBase.t.sol";

/// @dev End-to-end bridge between the two building blocks: a Verifier-mode mandate
///      whose verifier is the cold-chain adapter. The trip escrow carries a nominal
///      bond so the hardware-attested verdict lands on-chain; the invoice itself
///      travels through the mandate.
contract AgentEscrowColdChainTest is EscrowBase {
    AgentEscrow internal agentEscrow;
    ColdChainTripVerifier internal tripVerifier;

    /// @dev forge-std `makeAddr("buyer")` derives the key as keccak256(name).
    uint256 internal constant BUYER_PK = uint256(keccak256(abi.encodePacked("buyer")));
    uint256 internal constant BOND = 1e6; // 1 USDC — the trip escrow's nominal stake
    uint256 internal constant INVOICE = 1_000e6; // the payment that travels through the mandate
    /// @dev Longer than any trip (DURATION = 1 h) so an on-time trip can still settle.
    uint64 internal constant MANDATE_EXPIRY = 2 days;
    bytes32 internal constant OFFER = keccak256("offer: compliant cold-chain shipment");

    function setUp() public override {
        super.setUp();
        agentEscrow = new AgentEscrow();
        tripVerifier = new ColdChainTripVerifier(address(agentEscrow), escrow);
    }

    function test_BuyerKeyMatchesFixture() public view {
        assertEq(buyer, vm.addr(BUYER_PK)); // the mandate signer is the trip's buyer
    }

    function test_AttestedTripSettlesTheMandate() public {
        // 1. the buyer's agent opens and funds the mandate before anything ships
        bytes32 id = _openAndFund(_mandate(buyer, seller, 1), BUYER_PK);

        // 2. the goods travel under the device-attested 3-sensor panel
        _startTrip(BOND, DURATION);
        _recordSafeReadings(4); // 12 in-band readings
        bytes32 commitment = escrow.evidenceHash();
        assertFalse(tripVerifier.preview(commitment, buyer, seller)); // still in transit
        vm.prank(sensor1);
        escrow.endTrip(); // clean verdict: the trip's bond is released
        assertTrue(tripVerifier.preview(commitment, buyer, seller));

        // 3. the seller's agent redeems the attested trip as the delivery proof
        vm.prank(seller);
        vm.expectEmit(true, true, true, true);
        emit AgentEscrow.MandateReleased(
            id, seller, INVOICE, AgentEscrow.ProofKind.Verifier, uint64(block.number)
        );
        agentEscrow.releaseWithVerifier(id, abi.encode(commitment));

        assertTrue(tripVerifier.consumed(commitment)); // one trip, one payment
        assertFalse(tripVerifier.preview(commitment, buyer, seller));
        assertEq(usdc.balanceOf(seller), BOND + INVOICE);
        assertEq(usdc.balanceOf(buyer), 1_000_000e6 - BOND - INVOICE);
        assertEq(agentEscrow.held(address(usdc)), 0);
    }

    function test_InProgressTripIsNotADelivery() public {
        bytes32 id = _openAndFund(_mandate(buyer, seller, 1), BUYER_PK);
        _startTrip(BOND, DURATION);
        _recordSafeReadings(4);
        bytes32 commitment = escrow.evidenceHash();

        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, id));
        agentEscrow.releaseWithVerifier(id, abi.encode(commitment)); // still in transit
        assertEq(agentEscrow.held(address(usdc)), INVOICE); // frozen, not paid
        assertFalse(tripVerifier.consumed(commitment)); // and the proof is not burned

        vm.prank(sensor1);
        escrow.endTrip();
        vm.prank(seller);
        agentEscrow.releaseWithVerifier(id, abi.encode(commitment)); // now it is a delivery
        assertEq(usdc.balanceOf(seller), BOND + INVOICE);
    }

    function test_TimedOutTripIsNotADelivery() public {
        bytes32 id = _openAndFund(_mandate(buyer, seller, 1), BUYER_PK);
        _startTrip(BOND, DURATION);
        _record(sensor1, DEV1_PRIV, 4 * DEGREE);
        vm.warp(block.timestamp + DURATION + 1);
        escrow.timeoutRefund(); // the panel went silent: the buyer is refunded
        bytes32 commitment = escrow.evidenceHash();

        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, id));
        agentEscrow.releaseWithVerifier(id, abi.encode(commitment));
        assertEq(agentEscrow.held(address(usdc)), INVOICE);

        vm.warp(block.timestamp + MANDATE_EXPIRY);
        agentEscrow.expireRefund(id); // a silent panel cannot trap the invoice
        assertEq(usdc.balanceOf(buyer), 1_000_000e6);
    }

    function test_BreachedTripIsNotADelivery() public {
        bytes32 id = _openAndFund(_mandate(buyer, seller, 1), BUYER_PK);
        _startTrip(BOND, DURATION);
        _record(sensor2, DEV2_PRIV, 9 * DEGREE); // above the 2-8 °C band
        _record(sensor3, DEV3_PRIV, 1 * DEGREE); // below it: 2 of 3 breached
        vm.prank(sensor1);
        escrow.endTrip(); // majority breach: the buyer is refunded
        assertTrue(escrow.majorityBreached());
        bytes32 commitment = escrow.evidenceHash();

        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, id));
        agentEscrow.releaseWithVerifier(id, abi.encode(commitment));
        assertEq(agentEscrow.held(address(usdc)), INVOICE);

        vm.warp(block.timestamp + MANDATE_EXPIRY);
        agentEscrow.expireRefund(id);
        assertEq(usdc.balanceOf(buyer), 1_000_000e6);
        assertEq(usdc.balanceOf(seller), 0);
    }

    /// @dev One attested shipment settles exactly one mandate, even when the buyer
    ///      signed a second mandate against the same trip.
    function test_OneTripSettlesOnlyOneMandate() public {
        _cleanTrip();
        bytes32 first = _openAndFund(_mandate(buyer, seller, 1), BUYER_PK);
        bytes32 second = _openAndFund(_mandate(buyer, seller, 2), BUYER_PK);
        bytes memory proof = abi.encode(escrow.evidenceHash());

        vm.prank(seller);
        agentEscrow.releaseWithVerifier(first, proof);
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, second));
        agentEscrow.releaseWithVerifier(second, proof); // the trip is already spent

        vm.warp(block.timestamp + MANDATE_EXPIRY);
        agentEscrow.expireRefund(second); // the surplus mandate unwinds
        assertEq(usdc.balanceOf(seller), BOND + INVOICE);
        assertEq(usdc.balanceOf(buyer), 1_000_000e6 - BOND - INVOICE);
        assertEq(agentEscrow.releasedCount(), 1);
        assertEq(agentEscrow.refundedCount(), 1);
    }

    /// @dev The trip must belong to the same two parties: a mandate paying someone
    ///      else, or signed by someone else, cannot ride on it.
    function test_MismatchedPartiesAreNotADelivery() public {
        _cleanTrip();
        bytes memory proof = abi.encode(escrow.evidenceHash());

        address impostor = makeAddr("impostor-seller");
        bytes32 wrongPayee = _openAndFund(_mandate(buyer, impostor, 1), BUYER_PK);
        vm.prank(impostor);
        vm.expectRevert(
            abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, wrongPayee)
        );
        agentEscrow.releaseWithVerifier(wrongPayee, proof);

        address otherBuyer = vm.addr(0xB0B); // a different payer for the same seller
        usdc.mint(otherBuyer, 1_000_000e6);
        bytes32 wrongPayer = _openAndFund(_mandate(otherBuyer, seller, 1), 0xB0B);
        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, wrongPayer)
        );
        agentEscrow.releaseWithVerifier(wrongPayer, proof);

        bytes32 genuine = _openAndFund(_mandate(buyer, seller, 2), BUYER_PK);
        vm.prank(seller);
        agentEscrow.releaseWithVerifier(genuine, proof); // failed attempts consume nothing
        assertEq(usdc.balanceOf(seller), BOND + INVOICE);

        // the strangers' mandates are untouched by the failures, and refundable
        vm.warp(block.timestamp + MANDATE_EXPIRY);
        agentEscrow.expireRefund(wrongPayee);
        agentEscrow.expireRefund(wrongPayer);
        assertEq(usdc.balanceOf(buyer), 1_000_000e6 - BOND - INVOICE);
        assertEq(usdc.balanceOf(otherBuyer), 1_000_000e6);
        assertEq(usdc.balanceOf(impostor), 0);
    }

    function test_StaleOrMalformedProofRejected() public {
        bytes32 id = _openAndFund(_mandate(buyer, seller, 1), BUYER_PK);
        _startTrip(BOND, DURATION);
        _recordSafeReadings(2);
        bytes32 stale = escrow.evidenceHash(); // the chain after 6 readings
        _recordSafeReadings(2);
        vm.prank(sensor1);
        escrow.endTrip();
        bytes32 finalCommitment = escrow.evidenceHash();

        vm.startPrank(seller);
        bytes[] memory bad = new bytes[](5);
        bad[0] = abi.encode(stale); // an earlier state of the same trip
        bad[1] = abi.encode(bytes32(0));
        bad[2] = abi.encodePacked(finalCommitment, uint8(1)); // 33 bytes
        bad[3] = hex"";
        bad[4] = hex"deadbeef";
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, id));
            agentEscrow.releaseWithVerifier(id, bad[i]);
        }
        vm.stopPrank();

        vm.prank(seller);
        agentEscrow.releaseWithVerifier(id, abi.encode(finalCommitment)); // the real one
        assertEq(usdc.balanceOf(seller), BOND + INVOICE);
    }

    /// @dev Only the bound AgentEscrow may consume a proof: a griefer calling the
    ///      adapter directly, or a second escrow, cannot strand the seller's payment.
    function test_OnlyTheBoundEscrowCanConsumeProof() public {
        _cleanTrip();
        bytes memory proof = abi.encode(escrow.evidenceHash());

        address griefer = makeAddr("griefer");
        vm.prank(griefer);
        vm.expectRevert(
            abi.encodeWithSelector(ColdChainTripVerifier.OnlyAgentEscrow.selector, griefer)
        );
        tripVerifier.verify(bytes32("any"), buyer, seller, proof);

        AgentEscrow stranger = new AgentEscrow();
        AgentEscrow.Mandate memory m = _mandate(buyer, seller, 1);
        bytes32 id = stranger.mandateId(m);
        stranger.open(m, _sign(BUYER_PK, id));
        vm.startPrank(buyer);
        usdc.approve(address(stranger), m.amount);
        stranger.fund(id);
        vm.stopPrank();
        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(
                ColdChainTripVerifier.OnlyAgentEscrow.selector, address(stranger)
            )
        );
        stranger.releaseWithVerifier(id, proof);

        bytes32 genuine = _openAndFund(_mandate(buyer, seller, 2), BUYER_PK);
        vm.prank(seller);
        agentEscrow.releaseWithVerifier(genuine, proof);
        assertEq(usdc.balanceOf(seller), BOND + INVOICE);
    }

    /// @dev A trip that finishes after the mandate expired is a late delivery: the
    ///      buyer is refunded and the seller can no longer collect.
    function test_ProofAfterMandateExpiryIsTooLate() public {
        bytes32 id = _openAndFund(_mandate(buyer, seller, 1), BUYER_PK);
        _startTrip(BOND, DURATION);
        _recordSafeReadings(4);
        vm.warp(block.timestamp + MANDATE_EXPIRY); // exactly at the mandate's expiry
        // `endTrip` itself has no deadline check (only `timeoutRefund` does), so the
        // sensors can still close a clean trip — the mandate, however, is already over.
        vm.prank(sensor1);
        escrow.endTrip();
        bytes memory proof = abi.encode(escrow.evidenceHash());

        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(
                AgentEscrow.MandateExpired.selector, uint64(block.timestamp), block.timestamp
            )
        );
        agentEscrow.releaseWithVerifier(id, proof);
        agentEscrow.expireRefund(id); // permissionless
        assertEq(usdc.balanceOf(buyer), 1_000_000e6 - BOND);
        assertEq(usdc.balanceOf(seller), BOND);
    }

    function test_AdapterRejectsZeroAddresses() public {
        vm.expectRevert(ColdChainTripVerifier.ZeroAddress.selector);
        new ColdChainTripVerifier(address(0), escrow);
        vm.expectRevert(ColdChainTripVerifier.ZeroAddress.selector);
        new ColdChainTripVerifier(address(agentEscrow), ColdChainEscrow(address(0)));
    }

    // ----------------------------------------------------------------- helpers

    /// @dev A fully settled, clean trip under attestation (bond released to seller).
    function _cleanTrip() internal {
        _startTrip(BOND, DURATION);
        _recordSafeReadings(4);
        vm.prank(sensor1);
        escrow.endTrip();
        assertEq(uint8(escrow.state()), uint8(ColdChainEscrow.TripState.Completed));
        assertFalse(escrow.majorityBreached());
    }

    function _mandate(address payer, address payee, uint256 nonce)
        internal
        view
        returns (AgentEscrow.Mandate memory m)
    {
        m = AgentEscrow.Mandate({
            buyer: payer,
            seller: payee,
            token: address(usdc),
            amount: INVOICE,
            expiry: uint64(block.timestamp + MANDATE_EXPIRY),
            reviewWindow: 0,
            scope: keccak256("pharma shipment LOT-2026-7731, 2-8 C, 3-sensor panel"),
            deliverableHash: OFFER,
            verifier: address(tripVerifier),
            nonce: nonce
        });
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _openAndFund(AgentEscrow.Mandate memory m, uint256 pk)
        internal
        returns (bytes32 id)
    {
        id = agentEscrow.mandateId(m);
        agentEscrow.open(m, _sign(pk, id));
        vm.startPrank(m.buyer);
        usdc.approve(address(agentEscrow), m.amount);
        agentEscrow.fund(id);
        vm.stopPrank();
    }
}
