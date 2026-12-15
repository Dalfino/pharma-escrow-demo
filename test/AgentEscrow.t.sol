// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AgentEscrowBase} from "./AgentEscrowBase.t.sol";
import {AgentEscrow} from "../contracts/AgentEscrow.sol";
import {ERC1271Wallet} from "./mocks/ERC1271Wallet.t.sol";
import {MockDeliveryVerifier} from "./mocks/MockDeliveryVerifier.t.sol";
import {ReentrantAgentToken} from "./mocks/ReentrantAgentToken.t.sol";

/// @dev Unit tests for AgentEscrow v0.5 — signed-mandate escrow for agent trade.
contract AgentEscrowTest is AgentEscrowBase {
    bytes32 internal constant ARTIFACT = keccak256("exception-report-v1");

    // --------------------------------------------------- mandate + EIP-712

    function test_OpenRegistersSignedMandate() public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        bytes32 id = escrow.mandateId(m);

        vm.expectEmit(true, true, true, true);
        emit AgentEscrow.MandateOpened(
            id, buyer, seller, address(usdc), AMOUNT, AgentEscrow.Mode.Reveal, m.expiry
        );
        escrow.open(m, _sign(id));

        AgentEscrow.Record memory r = escrow.getMandate(id);
        assertEq(uint8(r.status), uint8(AgentEscrow.Status.Open));
        assertEq(r.amount, AMOUNT);
        assertTrue(escrow.usedNonce(buyer, 1));
        assertEq(escrow.mandateCount(), 1);
        assertEq(escrow.held(address(usdc)), 0); // opening alone locks nothing
    }

    /// @dev The digest is rebuilt straight from the EIP-712 spec, independently of the
    ///      contract's own helpers, so wallets and off-chain agents sign what the
    ///      contract verifies.
    function test_MandateDigestMatchesIndependentEip712() public view {
        AgentEscrow.Mandate memory m = _revealMandate(7);
        bytes32 domain = keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256("AgentEscrow"),
                keccak256("0.5.0"),
                block.chainid,
                address(escrow)
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "Mandate(address buyer,address seller,address token,uint256 amount,uint64 expiry,uint64 reviewWindow,bytes32 scope,bytes32 deliverableHash,address verifier,uint256 nonce)"
                ),
                buyer,
                seller,
                address(usdc),
                AMOUNT,
                m.expiry,
                uint64(0),
                SCOPE,
                KEY_HASH,
                address(0),
                uint256(7)
            )
        );
        assertEq(escrow.domainSeparator(), domain);
        assertEq(escrow.mandateId(m), keccak256(abi.encodePacked("\x19\x01", domain, structHash)));

        bytes32 id = escrow.mandateId(m);
        bytes32 acceptanceStruct = keccak256(
            abi.encode(keccak256("Acceptance(bytes32 mandateId,bytes32 artifactHash)"), id, ARTIFACT)
        );
        assertEq(
            escrow.acceptanceDigest(id, ARTIFACT),
            keccak256(abi.encodePacked("\x19\x01", domain, acceptanceStruct))
        );
    }

    function test_ModeIsChosenByTheMandate() public view {
        assertEq(uint8(escrow.modeOf(_revealMandate(1))), uint8(AgentEscrow.Mode.Reveal));
        assertEq(uint8(escrow.modeOf(_acceptMandate(1, REVIEW_WINDOW))), uint8(AgentEscrow.Mode.Accept));
        assertEq(uint8(escrow.modeOf(_verifierMandate(1))), uint8(AgentEscrow.Mode.Verifier));
    }

    /// @dev Every single-field tamper of a signed mandate (price, payee, token, goods,
    ///      scope, timing, mode, payer, nonce) must fail signature verification.
    function test_TamperedMandateCannotOpen() public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        bytes memory sig = _sign(escrow.mandateId(m));

        // Each tamper starts from a fresh copy (memory structs alias when assigned).
        AgentEscrow.Mandate memory t = _revealMandate(1);
        t.amount = AMOUNT * 1000; // price tampering
        _expectSignatureRevert(t, sig, buyer);
        t = _revealMandate(1);
        t.seller = makeAddr("thief"); // payout redirection
        _expectSignatureRevert(t, sig, buyer);
        t = _revealMandate(1);
        t.token = address(1);
        _expectSignatureRevert(t, sig, buyer);
        t = _revealMandate(1);
        t.deliverableHash = bytes32("different goods");
        _expectSignatureRevert(t, sig, buyer);
        t = _revealMandate(1);
        t.scope = bytes32("something else entirely");
        _expectSignatureRevert(t, sig, buyer);
        t = _revealMandate(1);
        t.expiry = m.expiry + 30 days; // outlive the mandate
        _expectSignatureRevert(t, sig, buyer);
        t = _revealMandate(1);
        t.reviewWindow = 1 hours; // switch the proof mode
        _expectSignatureRevert(t, sig, buyer);
        t = _revealMandate(1);
        t.verifier = address(verifier);
        _expectSignatureRevert(t, sig, buyer);
        t = _revealMandate(1);
        t.buyer = seller; // make someone else pay
        _expectSignatureRevert(t, sig, seller);
        t = _revealMandate(1);
        t.nonce = 2;
        _expectSignatureRevert(t, sig, buyer);

        assertEq(escrow.mandateCount(), 0); // no tampered mandate ever opened
        assertFalse(escrow.usedNonce(buyer, 1));
    }

    function testFuzz_TamperedMandateCannotOpen(
        uint256 amountSeed,
        uint256 payeeSeed,
        uint256 expirySeed
    ) public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        bytes memory sig = _sign(escrow.mandateId(m));
        uint256 originalExpiry = m.expiry;

        m.amount = bound(amountSeed, 1, type(uint256).max);
        vm.assume(m.amount != AMOUNT);
        m.seller = vm.addr(bound(payeeSeed, 1, type(uint128).max));
        vm.assume(m.seller != seller);
        m.expiry = uint64(bound(expirySeed, block.timestamp + 1, block.timestamp + 30 days));
        vm.assume(m.expiry != originalExpiry);

        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidMandateSignature.selector, buyer));
        escrow.open(m, sig);
    }

    function test_MandateSignedByImpostorCannotOpen() public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD5EED, escrow.mandateId(m));
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidMandateSignature.selector, buyer));
        escrow.open(m, abi.encodePacked(r, s, v));
    }

    function test_NonceIsOneShot() public {
        _open(_revealMandate(1));
        // same nonce, a different intent: the spent authorization cannot be reused
        AgentEscrow.Mandate memory m2 = _acceptMandate(1, REVIEW_WINDOW);
        bytes32 id2 = escrow.mandateId(m2);
        bytes memory sig2 = _sign(id2);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.NonceAlreadyUsed.selector, buyer, 1));
        escrow.open(m2, sig2);
    }

    function test_SameMandateCannotOpenTwice() public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        bytes32 id = _open(m);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.MandateAlreadyOpened.selector, id));
        escrow.open(m, _sign(id));
    }

    function test_OpenIsPermissionless() public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        vm.prank(seller);
        escrow.open(m, _sign(escrow.mandateId(m)));
        AgentEscrow.Mandate memory m2 = _revealMandate(2);
        vm.prank(makeAddr("relay"));
        escrow.open(m2, _sign(escrow.mandateId(m2)));
        assertEq(escrow.mandateCount(), 2);
    }

    function test_InvalidMandatesAreRejected() public {
        AgentEscrow.Mandate memory bad = _revealMandate(1);
        bytes memory sig = _sign(escrow.mandateId(bad));

        bad.seller = address(0);
        vm.expectRevert(AgentEscrow.ZeroAddress.selector);
        escrow.open(bad, sig);

        bad = _revealMandate(1);
        bad.amount = 0;
        vm.expectRevert(AgentEscrow.ZeroAmount.selector);
        escrow.open(bad, sig);

        bad = _revealMandate(1);
        bad.expiry = uint64(block.timestamp);
        vm.expectRevert(
            abi.encodeWithSelector(AgentEscrow.MandateExpired.selector, bad.expiry, block.timestamp)
        );
        escrow.open(bad, sig);

        bad = _revealMandate(1);
        bad.reviewWindow = escrow.MAX_REVIEW_WINDOW() + 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                AgentEscrow.ReviewWindowTooLong.selector, bad.reviewWindow, escrow.MAX_REVIEW_WINDOW()
            )
        );
        escrow.open(bad, sig);

        bad = _verifierMandate(1);
        bad.reviewWindow = 1; // a verifier mandate has no buyer review
        vm.expectRevert(AgentEscrow.VerifierWithReviewWindow.selector);
        escrow.open(bad, sig);

        assertEq(escrow.mandateCount(), 0); // rejected before any state was written
        assertFalse(escrow.usedNonce(buyer, 1));
    }

    /// @dev A smart-contract wallet buyer: the mandate is key-signed and the wallet
    ///      approves it through ERC-1271.
    function test_SmartWalletBuyerVerifiesViaErc1271() public {
        ERC1271Wallet wallet = new ERC1271Wallet(buyer); // signing key = buyer's
        usdc.mint(address(wallet), BUYER_SUPPLY);

        AgentEscrow.Mandate memory m = _revealMandate(1);
        m.buyer = address(wallet);
        bytes32 id = escrow.mandateId(m);
        escrow.open(m, _sign(id));
        wallet.exec(address(usdc), abi.encodeCall(IERC20.approve, (address(escrow), m.amount)));
        vm.prank(address(wallet));
        escrow.fund(id);

        vm.prank(makeAddr("anyone"));
        escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE));
        assertEq(usdc.balanceOf(seller), AMOUNT);
        assertEq(usdc.balanceOf(address(wallet)), BUYER_SUPPLY - AMOUNT);
    }

    // ---------------------------------------------------------------- funding

    function test_FundPullsExactAmountFromBuyer() public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        bytes32 id = _open(m);

        vm.startPrank(buyer);
        usdc.approve(address(escrow), m.amount);
        vm.expectEmit(true, true, false, true);
        emit AgentEscrow.MandateFunded(id, buyer, m.amount);
        escrow.fund(id);
        vm.stopPrank();

        assertEq(usdc.balanceOf(buyer), BUYER_SUPPLY - AMOUNT);
        assertEq(escrow.held(address(usdc)), AMOUNT);
        assertEq(uint8(escrow.getMandate(id).status), uint8(AgentEscrow.Status.Funded));
    }

    function test_FundAccessAndLifecycle() public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        bytes32 id = _open(m);
        vm.prank(buyer);
        usdc.approve(address(escrow), m.amount);

        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.OnlyBuyer.selector, seller));
        escrow.fund(id);

        vm.prank(buyer);
        escrow.fund(id);
        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(
                AgentEscrow.InvalidStatus.selector, AgentEscrow.Status.Open, AgentEscrow.Status.Funded
            )
        );
        escrow.fund(id); // no double funding

        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(
                AgentEscrow.InvalidStatus.selector, AgentEscrow.Status.Open, AgentEscrow.Status.Unused
            )
        );
        escrow.fund(bytes32("never opened"));
        assertEq(escrow.held(address(usdc)), AMOUNT);
    }

    function test_ExpiredMandateCannotBeFunded() public {
        AgentEscrow.Mandate memory m = _revealMandate(1);
        bytes32 id = _open(m);
        vm.prank(buyer);
        usdc.approve(address(escrow), m.amount);
        vm.warp(m.expiry);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.MandateExpired.selector, m.expiry, m.expiry));
        escrow.fund(id);
        assertEq(escrow.held(address(usdc)), 0);
    }

    // --------------------------------------------------- fulfillment: reveal

    function test_RevealReleasesToSellerInOneCall() public {
        bytes32 id = _openAndFund(_revealMandate(1));
        uint256 blockNow = block.number;

        vm.expectEmit(true, true, true, true);
        emit AgentEscrow.MandateReleased(
            id, seller, AMOUNT, AgentEscrow.ProofKind.Reveal, uint64(blockNow)
        );
        vm.prank(seller);
        escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE));

        // delivery and settlement share one call, hence one block
        assertEq(block.number, blockNow);
        AgentEscrow.Record memory r = escrow.getMandate(id);
        assertEq(uint8(r.status), uint8(AgentEscrow.Status.Released));
        assertEq(uint256(r.settlementBlock), blockNow);
        assertEq(usdc.balanceOf(seller), AMOUNT);
        assertEq(escrow.held(address(usdc)), 0);
        assertEq(escrow.releasedCount(), 1);
    }

    function test_AnyoneCanRedeemAValidPreimage() public {
        bytes32 id = _openAndFund(_revealMandate(1));
        // a buyer who learned the key off-chain can only pay the seller what it is owed
        vm.prank(buyer);
        escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE));
        assertEq(usdc.balanceOf(seller), AMOUNT);
    }

    function test_WrongPreimageCannotRelease() public {
        bytes32 id = _openAndFund(_revealMandate(1));
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, id));
        escrow.releaseWithPreimage(id, abi.encodePacked(bytes32("not the key")));
        assertEq(escrow.held(address(usdc)), AMOUNT); // frozen, not paid

        vm.warp(block.timestamp + EXPIRY);
        vm.prank(makeAddr("anyone"));
        escrow.expireRefund(id);
        assertEq(usdc.balanceOf(buyer), BUYER_SUPPLY); // and never stuck
    }

    function test_LateDeliveryAfterExpiryReverts() public {
        bytes32 id = _openAndFund(_revealMandate(1));
        vm.warp(block.timestamp + EXPIRY);
        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(
                AgentEscrow.MandateExpired.selector, uint64(block.timestamp), block.timestamp
            )
        );
        escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE));
        assertEq(escrow.held(address(usdc)), AMOUNT);
    }

    // --------------------------------------------------- fulfillment: accept

    function test_DeliverThenBuyerAccepts() public {
        bytes32 id = _openAndFund(_acceptMandate(1, REVIEW_WINDOW));

        vm.prank(seller);
        vm.expectEmit(true, true, true, true);
        emit AgentEscrow.DeliveryAnnounced(
            id, seller, ARTIFACT, uint64(block.timestamp) + REVIEW_WINDOW
        );
        escrow.deliver(id, ARTIFACT);
        assertEq(uint8(escrow.getMandate(id).status), uint8(AgentEscrow.Status.Delivered));

        vm.prank(buyer);
        escrow.accept(id);
        AgentEscrow.Record memory r = escrow.getMandate(id);
        assertEq(uint8(r.status), uint8(AgentEscrow.Status.Released));
        assertEq(r.deliveredHash, ARTIFACT);
        assertEq(usdc.balanceOf(seller), AMOUNT);
    }

    function test_ReleaseWithBuyerSignedAcceptance() public {
        bytes32 id = _openAndFund(_acceptMandate(1, REVIEW_WINDOW));
        vm.prank(seller);
        escrow.deliver(id, ARTIFACT);

        // the buyer signed the acceptance off-chain; the seller redeems it
        bytes memory acceptance = _sign(escrow.acceptanceDigest(id, ARTIFACT));
        vm.prank(seller);
        escrow.releaseWithAcceptance(id, acceptance);
        assertEq(usdc.balanceOf(seller), AMOUNT);
        assertEq(uint8(escrow.getMandate(id).status), uint8(AgentEscrow.Status.Released));
    }

    function test_ForgedOrMismatchedAcceptanceRejected() public {
        bytes32 id = _openAndFund(_acceptMandate(1, REVIEW_WINDOW));
        vm.prank(seller);
        escrow.deliver(id, ARTIFACT);

        // forged: the seller signed its own "acceptance"
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0x5E11, escrow.acceptanceDigest(id, ARTIFACT));
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidAcceptanceSignature.selector, buyer));
        escrow.releaseWithAcceptance(id, abi.encodePacked(r, s, v));

        // mismatched: a genuine buyer signature, but for a different artifact
        bytes memory wrongArtifact = _sign(escrow.acceptanceDigest(id, bytes32("other")));
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidAcceptanceSignature.selector, buyer));
        escrow.releaseWithAcceptance(id, wrongArtifact);

        assertEq(escrow.held(address(usdc)), AMOUNT);
    }

    function test_BuyerRejectRefunds() public {
        bytes32 id = _openAndFund(_acceptMandate(1, REVIEW_WINDOW));
        vm.prank(seller);
        escrow.deliver(id, ARTIFACT);

        vm.prank(buyer);
        vm.expectEmit(true, true, false, true);
        emit AgentEscrow.MandateRefunded(id, buyer, AMOUNT, "wrong lot number", uint64(block.number));
        escrow.reject(id, "wrong lot number");

        assertEq(usdc.balanceOf(buyer), BUYER_SUPPLY);
        assertEq(escrow.refundedCount(), 1);
        assertEq(usdc.balanceOf(seller), 0);
    }

    function test_SellerClaimsAfterSilentReviewWindow() public {
        bytes32 id = _openAndFund(_acceptMandate(1, REVIEW_WINDOW));
        vm.prank(seller);
        escrow.deliver(id, ARTIFACT);

        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(
                AgentEscrow.ReviewWindowStillOpen.selector, id, uint64(block.timestamp) + REVIEW_WINDOW
            )
        );
        escrow.claim(id); // the buyer's window is still open

        vm.warp(block.timestamp + REVIEW_WINDOW);
        vm.prank(seller);
        escrow.claim(id); // silence is acceptance
        assertEq(usdc.balanceOf(seller), AMOUNT);
        assertEq(uint8(escrow.getMandate(id).status), uint8(AgentEscrow.Status.Released));
    }

    function test_AcceptModeAccessControl() public {
        bytes32 id = _openAndFund(_acceptMandate(1, REVIEW_WINDOW));

        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.OnlySeller.selector, buyer));
        escrow.deliver(id, ARTIFACT);

        vm.prank(seller);
        escrow.deliver(id, ARTIFACT);
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.OnlyBuyer.selector, seller));
        escrow.accept(id);
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.OnlyBuyer.selector, seller));
        escrow.reject(id, "no");
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.OnlySeller.selector, buyer));
        escrow.claim(id);

        assertEq(escrow.held(address(usdc)), AMOUNT);
    }

    // ------------------------------------------------ fulfillment: verifier

    function test_VerifierProofReleases() public {
        AgentEscrow.Mandate memory m = _verifierMandate(1);
        bytes32 id = _openAndFund(m);
        bytes memory proof = abi.encode(bytes32("attested"));
        verifier.setValidProof(id, proof);

        vm.prank(makeAddr("anyone"));
        escrow.releaseWithVerifier(id, proof);
        AgentEscrow.Record memory r = escrow.getMandate(id);
        assertEq(uint8(r.status), uint8(AgentEscrow.Status.Released));
        assertEq(r.verifier, address(verifier));
        assertEq(usdc.balanceOf(seller), AMOUNT);
    }

    function test_VerifierRejectsWrongProof() public {
        bytes32 id = _openAndFund(_verifierMandate(1));
        vm.prank(seller);
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidDeliveryProof.selector, id));
        escrow.releaseWithVerifier(id, abi.encode(bytes32("forged attestation")));
        assertEq(escrow.held(address(usdc)), AMOUNT);
    }

    function test_RevertingVerifierDoesNotRelease() public {
        bytes32 id = _openAndFund(_verifierMandate(1));
        verifier.setBroken(true);

        vm.prank(seller);
        vm.expectRevert(MockDeliveryVerifier.Broken.selector);
        escrow.releaseWithVerifier(id, hex"00");
        assertEq(escrow.held(address(usdc)), AMOUNT);

        vm.warp(block.timestamp + EXPIRY);
        escrow.expireRefund(id); // a dead verifier cannot trap the deposit
        assertEq(usdc.balanceOf(buyer), BUYER_SUPPLY);
    }

    // ---------------------------------------------------------------- timeout

    function test_ExpireRefundIsPermissionless() public {
        bytes32 id = _openAndFund(_revealMandate(1));
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(
            abi.encodeWithSelector(
                AgentEscrow.MandateNotExpired.selector, uint64(block.timestamp + EXPIRY), block.timestamp
            )
        );
        escrow.expireRefund(id);

        vm.warp(block.timestamp + EXPIRY);
        vm.prank(makeAddr("anyone"));
        escrow.expireRefund(id);
        assertEq(usdc.balanceOf(buyer), BUYER_SUPPLY);
        assertEq(escrow.refundedCount(), 1);
    }

    /// @dev A delivery that arrived on time is not a timeout: it settles through
    ///      accept / reject / claim even after the mandate's expiry.
    function test_OnTimeDeliverySurvivesExpiry() public {
        bytes32 id = _openAndFund(_acceptMandate(1, REVIEW_WINDOW));
        vm.prank(seller);
        escrow.deliver(id, ARTIFACT);

        vm.warp(block.timestamp + EXPIRY + 1);
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(
            abi.encodeWithSelector(
                AgentEscrow.InvalidStatus.selector, AgentEscrow.Status.Funded, AgentEscrow.Status.Delivered
            )
        );
        escrow.expireRefund(id);

        vm.prank(buyer);
        escrow.accept(id);
        assertEq(usdc.balanceOf(seller), AMOUNT);
    }

    // ------------------------------------------------------------------ safety

    /// @dev A mandate settles only through its own proof mode: a seller cannot claim a
    ///      Reveal mandate through its zero-length review window, nor bypass the review
    ///      window or the verifier with the (publicly known) preimage of the offer hash.
    function test_ProofModeCannotBeSwapped() public {
        // Reveal mandate: no "deliver + instant claim" shortcut
        bytes32 reveal = _openAndFund(_revealMandate(1));
        vm.startPrank(seller);
        vm.expectRevert(_modeMismatch(AgentEscrow.Mode.Accept, AgentEscrow.Mode.Reveal));
        escrow.deliver(reveal, ARTIFACT);
        vm.expectRevert(_modeMismatch(AgentEscrow.Mode.Verifier, AgentEscrow.Mode.Reveal));
        escrow.releaseWithVerifier(reveal, hex"00");
        vm.stopPrank();

        // Accept mandate: its offer hash has a known preimage — that must not open it
        bytes32 accept = _openAndFund(_acceptMandate(2, REVIEW_WINDOW));
        vm.startPrank(seller);
        vm.expectRevert(_modeMismatch(AgentEscrow.Mode.Reveal, AgentEscrow.Mode.Accept));
        escrow.releaseWithPreimage(accept, abi.encodePacked("offer: cold-chain exception report"));
        vm.expectRevert(_modeMismatch(AgentEscrow.Mode.Verifier, AgentEscrow.Mode.Accept));
        escrow.releaseWithVerifier(accept, hex"00");
        vm.stopPrank();

        // Verifier mandate: neither the review-window path nor the preimage path
        bytes32 verified = _openAndFund(_verifierMandate(3));
        vm.startPrank(seller);
        vm.expectRevert(_modeMismatch(AgentEscrow.Mode.Accept, AgentEscrow.Mode.Verifier));
        escrow.deliver(verified, ARTIFACT);
        vm.expectRevert(_modeMismatch(AgentEscrow.Mode.Reveal, AgentEscrow.Mode.Verifier));
        escrow.releaseWithPreimage(verified, abi.encodePacked("offer: compliant cold-chain shipment"));
        vm.stopPrank();

        assertEq(escrow.held(address(usdc)), 3 * AMOUNT); // nothing leaked out

        // ...and each mandate still settles through its own path
        escrow.releaseWithPreimage(reveal, abi.encodePacked(PREIMAGE));
        vm.prank(seller);
        escrow.deliver(accept, ARTIFACT);
        vm.prank(buyer);
        escrow.accept(accept);
        verifier.setValidProof(verified, hex"aa");
        escrow.releaseWithVerifier(verified, hex"aa");
        assertEq(usdc.balanceOf(seller), 3 * AMOUNT);
        assertEq(escrow.held(address(usdc)), 0);
    }

    /// @dev Once settled, a mandate is terminal: no transition can move its funds again.
    function test_SettledMandateIsTerminal() public {
        bytes32 released = _openAndFund(_revealMandate(1));
        escrow.releaseWithPreimage(released, abi.encodePacked(PREIMAGE));
        bytes32 refunded = _openAndFund(_acceptMandate(2, REVIEW_WINDOW));
        vm.prank(seller);
        escrow.deliver(refunded, ARTIFACT);
        vm.prank(buyer);
        escrow.reject(refunded, "not as specified");
        vm.prank(buyer);
        usdc.approve(address(escrow), AMOUNT);
        bytes memory preimage = abi.encodePacked(PREIMAGE);

        for (uint256 i = 0; i < 2; i++) {
            bytes32 id = i == 0 ? released : refunded;
            AgentEscrow.Status settled =
                i == 0 ? AgentEscrow.Status.Released : AgentEscrow.Status.Refunded;
            vm.prank(buyer);
            vm.expectRevert(_invalidStatus(AgentEscrow.Status.Open, settled));
            escrow.fund(id);
            vm.prank(seller);
            vm.expectRevert(_invalidStatus(AgentEscrow.Status.Funded, settled));
            escrow.releaseWithPreimage(id, preimage);
            vm.prank(seller);
            vm.expectRevert(_invalidStatus(AgentEscrow.Status.Funded, settled));
            escrow.deliver(id, ARTIFACT);
            vm.prank(makeAddr("anyone"));
            vm.expectRevert(_invalidStatus(AgentEscrow.Status.Funded, settled));
            escrow.releaseWithVerifier(id, hex"00");
            vm.prank(makeAddr("anyone"));
            vm.expectRevert(_invalidStatus(AgentEscrow.Status.Funded, settled));
            escrow.expireRefund(id);
            vm.prank(buyer);
            vm.expectRevert(_invalidStatus(AgentEscrow.Status.Delivered, settled));
            escrow.accept(id);
            vm.prank(seller);
            vm.expectRevert(_invalidStatus(AgentEscrow.Status.Delivered, settled));
            escrow.claim(id);
        }
        assertEq(usdc.balanceOf(seller), AMOUNT); // the released mandate, once
        assertEq(usdc.balanceOf(buyer), BUYER_SUPPLY - AMOUNT); // the refunded one came back
        assertEq(escrow.held(address(usdc)), 0);
    }

    function test_ReentrancyGuardBlocksMaliciousToken() public {
        ReentrantAgentToken evil = new ReentrantAgentToken();
        AgentEscrow target = new AgentEscrow();
        evil.mint(buyer, BUYER_SUPPLY);

        bytes32 idA = _openOn(target, evil, 1);
        bytes32 idB = _openOn(target, evil, 2);
        bytes32 idC = _openOn(target, evil, 3);
        vm.startPrank(buyer);
        evil.approve(address(target), type(uint256).max);
        target.fund(idA);
        target.fund(idB);
        vm.stopPrank();

        // from inside A's payout transfer, re-enter and try to settle B as well
        evil.setAttack(
            address(target),
            abi.encodeCall(AgentEscrow.releaseWithPreimage, (idB, abi.encodePacked(PREIMAGE)))
        );
        target.releaseWithPreimage(idA, abi.encodePacked(PREIMAGE));
        assertEq(uint8(target.getMandate(idB).status), uint8(AgentEscrow.Status.Funded));
        assertEq(evil.balanceOf(seller), AMOUNT); // exactly one settlement

        // from inside C's fund transfer, re-enter the funding path
        evil.setAttack(address(target), abi.encodeCall(AgentEscrow.fund, (idC)));
        vm.prank(buyer);
        target.fund(idC);
        assertEq(evil.balanceOf(address(target)), 2 * AMOUNT); // B + C, no double pull

        // everything settles normally once the payload is gone
        evil.setAttack(address(0), "");
        target.releaseWithPreimage(idB, abi.encodePacked(PREIMAGE));
        target.releaseWithPreimage(idC, abi.encodePacked(PREIMAGE));
        assertEq(evil.balanceOf(seller), 3 * AMOUNT);
        assertEq(evil.balanceOf(address(target)), 0);
    }

    function test_DonatedTokensAreNeverPaidOut() public {
        bytes32 id = _openAndFund(_revealMandate(1));
        usdc.mint(address(escrow), 5_000e6); // someone dumps tokens into the escrow
        escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE));
        assertEq(usdc.balanceOf(seller), AMOUNT); // exactly the mandated amount
        assertEq(escrow.held(address(usdc)), 5_000e6); // the donation is not swept
    }

    // ----------------------------------------------------------------- helpers

    function _invalidStatus(AgentEscrow.Status expected, AgentEscrow.Status actual)
        private
        pure
        returns (bytes memory)
    {
        return abi.encodeWithSelector(AgentEscrow.InvalidStatus.selector, expected, actual);
    }

    function _modeMismatch(AgentEscrow.Mode expected, AgentEscrow.Mode actual)
        private
        pure
        returns (bytes memory)
    {
        return abi.encodeWithSelector(AgentEscrow.ProofModeMismatch.selector, expected, actual);
    }

    function _expectSignatureRevert(AgentEscrow.Mandate memory t, bytes memory sig, address signer)
        private
    {
        vm.expectRevert(abi.encodeWithSelector(AgentEscrow.InvalidMandateSignature.selector, signer));
        escrow.open(t, sig);
    }

    /// @dev Open a Reveal-mode mandate payable in `token` on another AgentEscrow.
    function _openOn(AgentEscrow target, IERC20 token, uint256 nonce) private returns (bytes32 id) {
        AgentEscrow.Mandate memory m = AgentEscrow.Mandate(
            buyer,
            seller,
            address(token),
            AMOUNT,
            uint64(block.timestamp + EXPIRY),
            0,
            SCOPE,
            KEY_HASH,
            address(0),
            nonce
        );
        id = target.mandateId(m);
        target.open(m, _sign(id));
    }
}
