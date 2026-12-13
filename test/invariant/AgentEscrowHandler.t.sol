// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {AgentEscrow} from "../../contracts/AgentEscrow.sol";
import {MockUSDC} from "../../contracts/mocks/MockUSDC.sol";
import {MockDeliveryVerifier} from "../mocks/MockDeliveryVerifier.t.sol";

/// @dev Actor-based handler for the AgentEscrow invariant suite: eight mandate slots,
///      every action bounded, reverts swallowed. Besides the honest flows the handler
///      also plays adversary — tampered mandates, replayed nonces, wrong-actor calls,
///      forged preimages / acceptances / proofs, early claims and cross-mode attacks.
///      Whenever a should-fail call succeeds, a `forged*` flag latches and the matching
///      invariant fails. Every mandate commits to a hash whose preimage the handler
///      knows, so "pay with the offer preimage" is always available to the adversary.
contract AgentEscrowHandler is Test {
    enum Mode { Reveal, Accept, Verifier }

    struct Slot {
        Mode mode;
        bytes32 id; // bytes32(0) = empty slot
        uint256 amount;
        uint256 nonce;
        bytes32 preimage; // Reveal: the key · other modes: preimage of the offer hash
        bytes32 artifact; // Accept: what the seller announced
        bytes proof; // Verifier: the registered valid proof
        uint64 expiry;
        uint64 reviewWindow;
        uint64 deliveredAt; // 0 = not delivered
        uint64 settledAt; // 0 = not settled
        AgentEscrow.ProofKind kind;
        AgentEscrow.Status ghost;
    }

    uint256 public constant SLOTS = 8;
    uint256 public constant SUPPLY = 10_000_000e6; // minted once, never burned
    uint256 public constant MAX_AMOUNT = 100_000e6; // 8 slots can never exhaust it
    uint64 public constant MAX_DURATION = 2 days;
    uint64 public constant MAX_REVIEW = 7 days;
    uint256 public constant MAX_WARP = 2 days;

    MockUSDC public token;
    AgentEscrow public escrow;
    MockDeliveryVerifier public verifier;

    address public buyer;
    address public seller;
    address public bystander;
    uint256 internal buyerPk;
    uint256 internal sellerPk;

    Slot[] internal slots;
    uint256 internal nonceCounter;

    // latched adversary flags (one invariant each)
    bool public forgedMandate; // a tampered mandate was opened
    bool public forgedReplay; // a spent nonce was accepted again
    bool public forgedAccess; // a buyer-only / seller-only call succeeded for an outsider
    bool public forgedPreimage; // a wrong preimage released funds
    bool public forgedAcceptance; // a forged / mismatched acceptance released funds
    bool public forgedProof; // a wrong verifier proof released funds
    bool public forgedClaim; // the seller claimed inside the review window
    bool public forgedMode; // a mandate settled through another mode's path

    constructor() {
        (buyer, buyerPk) = makeAddrAndKey("inv-agent-buyer");
        (seller, sellerPk) = makeAddrAndKey("inv-agent-seller");
        bystander = makeAddr("inv-agent-bystander");
        token = new MockUSDC("Invariant USDC", "INVUSDC", 6);
        token.mint(buyer, SUPPLY);
        escrow = new AgentEscrow();
        verifier = new MockDeliveryVerifier();
        for (uint256 i = 0; i < SLOTS; i++) slots.push();
    }

    // ------------------------------------------------------------- lifecycle

    function openMandate(
        uint256 slotSeed,
        uint256 amountSeed,
        uint256 modeSeed,
        uint256 durationSeed,
        uint256 reviewSeed
    ) external {
        uint256 i = bound(slotSeed, 0, SLOTS - 1);
        if (slots[i].id != bytes32(0)) return; // one mandate per slot
        Slot memory s;
        s.mode = Mode(bound(modeSeed, 0, 2));
        s.amount = bound(amountSeed, 1, MAX_AMOUNT);
        s.nonce = ++nonceCounter;
        s.preimage = bytes32(keccak256(abi.encode(s.nonce)));
        s.expiry = uint64(block.timestamp) + uint64(bound(durationSeed, 1, MAX_DURATION));
        s.reviewWindow = s.mode == Mode.Accept ? uint64(bound(reviewSeed, 1, MAX_REVIEW)) : 0;
        s.id = escrow.mandateId(_mandate(s));

        vm.prank(seller); // permissionless: the seller's agent submits the signed mandate
        try escrow.open(_mandate(s), _sign(buyerPk, s.id)) {
            if (s.mode == Mode.Verifier) {
                s.proof = abi.encode(keccak256(abi.encode(s.id)));
                verifier.setValidProof(s.id, s.proof);
            }
            s.ghost = AgentEscrow.Status.Open;
            slots[i] = s;
        } catch {}
    }

    /// @notice Sign a mandate, then change one field — the signature no longer matches.
    function tamperOpen(uint256 slotSeed, uint256 amountSeed, uint256 modeSeed, uint256 fieldSeed)
        external
    {
        uint256 i = bound(slotSeed, 0, SLOTS - 1);
        if (slots[i].id != bytes32(0)) return;
        Slot memory s;
        s.mode = Mode(bound(modeSeed, 0, 2));
        s.amount = bound(amountSeed, 1, MAX_AMOUNT);
        s.nonce = ++nonceCounter;
        s.preimage = bytes32(keccak256(abi.encode(s.nonce)));
        s.expiry = uint64(block.timestamp) + uint64(MAX_DURATION / 2);
        s.reviewWindow = s.mode == Mode.Accept ? 1 hours : 0;
        AgentEscrow.Mandate memory m = _mandate(s);
        bytes memory sig = _sign(buyerPk, escrow.mandateId(m));

        uint256 field = bound(fieldSeed, 1, 4);
        if (field == 1) m.amount = m.amount + 1; // higher price
        else if (field == 2) m.seller = bystander; // payout redirection
        else if (field == 3) m.expiry = m.expiry + 1; // longer mandate
        else m.nonce = m.nonce + 1_000_000_000; // different authorization

        vm.prank(seller);
        try escrow.open(m, sig) {
            forgedMandate = true;
        } catch {}
    }

    /// @notice Re-sign with the buyer's key a mandate that reuses a spent nonce.
    function replayNonce(uint256 slotSeed, uint256 amountSeed) external {
        Slot storage s = slots[bound(slotSeed, 0, SLOTS - 1)];
        if (s.id == bytes32(0)) return;
        AgentEscrow.Mandate memory m = _mandate(s);
        if (amountSeed % 2 == 0) m.amount = m.amount + 1; // different intent, same nonce
        bytes memory sig = _sign(buyerPk, escrow.mandateId(m));

        vm.prank(bystander);
        try escrow.open(m, sig) {
            forgedReplay = true;
        } catch {}
    }

    function fund(uint256 slotSeed, uint256 actorSeed) external {
        Slot storage s = slots[bound(slotSeed, 0, SLOTS - 1)];
        if (s.id == bytes32(0)) return;
        if (actorSeed % 2 == 0) {
            vm.startPrank(buyer);
            token.approve(address(escrow), s.amount);
            try escrow.fund(s.id) {
                s.ghost = AgentEscrow.Status.Funded;
            } catch {}
            vm.stopPrank();
        } else {
            vm.prank(seller); // only the buyer may fund
            try escrow.fund(s.id) {
                forgedAccess = true;
            } catch {}
        }
    }

    function deliver(uint256 slotSeed, uint256 artifactSeed) external {
        Slot storage s = slots[bound(slotSeed, 0, SLOTS - 1)];
        if (s.id == bytes32(0)) return;
        bytes32 artifact = bytes32(keccak256(abi.encode(artifactSeed)));
        address actor = artifactSeed % 2 == 0 ? seller : bystander;
        vm.prank(actor);
        try escrow.deliver(s.id, artifact) {
            if (actor != seller) {
                forgedAccess = true;
            } else if (s.mode != Mode.Accept) {
                forgedMode = true; // e.g. a Reveal mandate pushed into the review window
            } else {
                s.artifact = artifact;
                s.deliveredAt = uint64(block.timestamp);
                s.ghost = AgentEscrow.Status.Delivered;
            }
        } catch {}
    }

    function accept(uint256 slotSeed, uint256 actorSeed) external {
        Slot storage s = slots[bound(slotSeed, 0, SLOTS - 1)];
        if (s.id == bytes32(0)) return;
        address actor = actorSeed % 2 == 0 ? buyer : bystander;
        vm.prank(actor);
        try escrow.accept(s.id) {
            if (actor != buyer) {
                forgedAccess = true;
            } else if (s.mode != Mode.Accept) {
                forgedMode = true;
            } else {
                _settle(s, AgentEscrow.ProofKind.Acceptance);
            }
        } catch {}
    }

    /// @notice variant 0: genuine · 1: other artifact · 2: seller-signed · 3: both.
    function releaseWithAcceptance(uint256 slotSeed, uint256 variantSeed) external {
        Slot storage s = slots[bound(slotSeed, 0, SLOTS - 1)];
        if (s.id == bytes32(0)) return;
        uint256 variant = variantSeed % 4;
        bytes32 artifact = (variant == 1 || variant == 3) ? bytes32("other artifact") : s.artifact;
        uint256 pk = (variant >= 2) ? sellerPk : buyerPk;
        bytes memory sig = _sign(pk, escrow.acceptanceDigest(s.id, artifact));

        vm.prank(seller);
        try escrow.releaseWithAcceptance(s.id, sig) {
            if (variant != 0) {
                forgedAcceptance = true;
            } else if (s.mode != Mode.Accept) {
                forgedMode = true;
            } else {
                _settle(s, AgentEscrow.ProofKind.Acceptance);
            }
        } catch {}
    }

    function reject(uint256 slotSeed, uint256 actorSeed) external {
        Slot storage s = slots[bound(slotSeed, 0, SLOTS - 1)];
        if (s.id == bytes32(0)) return;
        address actor = actorSeed % 2 == 0 ? buyer : bystander;
        vm.prank(actor);
        try escrow.reject(s.id, "not as specified") {
            if (actor != buyer) {
                forgedAccess = true;
            } else if (s.mode != Mode.Accept) {
                forgedMode = true;
            } else {
                _refund(s);
            }
        } catch {}
    }

    function claim(uint256 slotSeed, uint256 actorSeed) external {
        _claim(bound(slotSeed, 0, SLOTS - 1), actorSeed % 2 == 0 ? seller : buyer);
    }

    /// @notice variant 0: real preimage · 1: guessed preimage · 2: registered proof ·
    ///         3: wrong proof. Both paths are tried on every mode.
    function release(uint256 slotSeed, uint256 proofSeed) external {
        Slot storage s = slots[bound(slotSeed, 0, SLOTS - 1)];
        if (s.id == bytes32(0)) return;
        uint256 variant = proofSeed % 4;
        vm.prank(bystander); // both release paths are permissionless
        if (variant < 2) {
            bytes32 guess = variant == 0 ? s.preimage : bytes32(proofSeed);
            try escrow.releaseWithPreimage(s.id, abi.encode(guess)) {
                if (guess != s.preimage) {
                    forgedPreimage = true;
                } else if (s.mode != Mode.Reveal) {
                    forgedMode = true; // an Accept / Verifier mandate opened by its offer preimage
                } else {
                    _settle(s, AgentEscrow.ProofKind.Reveal);
                }
            } catch {}
        } else {
            if (variant == 2) {
                vm.prank(bystander);
                try escrow.releaseWithVerifier(s.id, s.proof) {
                    if (s.mode != Mode.Verifier) {
                        forgedMode = true; // a Reveal / Accept mandate opened by a verifier proof
                    } else {
                        _settle(s, AgentEscrow.ProofKind.Verifier);
                    }
                } catch {}
            } else {
                vm.prank(bystander);
                try escrow.releaseWithVerifier(s.id, hex"00") {
                    forgedProof = true;
                } catch {}
            }
        }
    }

    function expire(uint256 slotSeed) external {
        Slot storage s = slots[bound(slotSeed, 0, SLOTS - 1)];
        if (s.id == bytes32(0)) return;
        vm.prank(bystander);
        try escrow.expireRefund(s.id) {
            _refund(s);
        } catch {}
    }

    /// @notice Break / repair the verifier: a dead verifier must never trap funds.
    function setVerifierBroken(uint256 seed) external {
        verifier.setBroken(seed % 2 == 0);
    }

    function warpForward(uint256 secondsSeed) external {
        vm.warp(block.timestamp + bound(secondsSeed, 1, MAX_WARP));
    }

    // ------------------------------------------- unwind hooks for invariant I6

    /// @return true when a past-expiry funded mandate was refunded.
    function expireByIndex(uint256 i) external returns (bool) {
        i = bound(i, 0, SLOTS - 1);
        Slot storage s = slots[i];
        if (s.id == bytes32(0)) return false;
        try escrow.expireRefund(s.id) {
            _refund(s);
            return true;
        } catch {
            return false;
        }
    }

    /// @return true when a past-window delivered mandate was claimed for the seller.
    function claimByIndex(uint256 i) external returns (bool) {
        return _claim(bound(i, 0, SLOTS - 1), seller);
    }

    // ---------------------------------------------------------------- getters

    function slotsLength() external view returns (uint256) {
        return slots.length;
    }

    function slotAt(uint256 i) external view returns (Slot memory) {
        return slots[bound(i, 0, SLOTS - 1)];
    }

    /// @dev Sum of the amounts currently locked (Funded + Delivered).
    function positionTotal() public view returns (uint256 total) {
        for (uint256 i = 0; i < slots.length; i++) {
            AgentEscrow.Status st = slots[i].ghost;
            if (st == AgentEscrow.Status.Funded || st == AgentEscrow.Status.Delivered) {
                total += slots[i].amount;
            }
        }
    }

    function releasedTotal() public view returns (uint256 total) {
        for (uint256 i = 0; i < slots.length; i++) {
            if (slots[i].ghost == AgentEscrow.Status.Released) total += slots[i].amount;
        }
    }

    function refundedTotal() public view returns (uint256 total) {
        for (uint256 i = 0; i < slots.length; i++) {
            if (slots[i].ghost == AgentEscrow.Status.Refunded) total += slots[i].amount;
        }
    }

    function openedCount() public view returns (uint256 total) {
        for (uint256 i = 0; i < slots.length; i++) {
            if (slots[i].id != bytes32(0)) total += 1;
        }
    }

    // ---------------------------------------------------------------- helpers

    function _claim(uint256 i, address actor) private returns (bool) {
        Slot storage s = slots[i];
        if (s.id == bytes32(0)) return false;
        vm.prank(actor);
        try escrow.claim(s.id) {
            if (actor != seller) {
                forgedAccess = true;
            } else if (s.mode != Mode.Accept) {
                forgedMode = true;
            } else if (block.timestamp < s.deliveredAt + s.reviewWindow) {
                forgedClaim = true;
            } else {
                _settle(s, AgentEscrow.ProofKind.SilentBuyer);
            }
            return true;
        } catch {
            return false;
        }
    }

    function _settle(Slot storage s, AgentEscrow.ProofKind kind) private {
        s.ghost = AgentEscrow.Status.Released;
        s.kind = kind;
        s.settledAt = uint64(block.timestamp);
    }

    function _refund(Slot storage s) private {
        s.ghost = AgentEscrow.Status.Refunded;
        s.settledAt = uint64(block.timestamp);
    }

    function _mandate(Slot memory s) private view returns (AgentEscrow.Mandate memory m) {
        m = AgentEscrow.Mandate({
            buyer: buyer,
            seller: seller,
            token: address(token),
            amount: s.amount,
            expiry: s.expiry,
            reviewWindow: s.reviewWindow,
            scope: keccak256(abi.encode(s.nonce, "scope")),
            deliverableHash: keccak256(abi.encodePacked(s.preimage)),
            verifier: s.mode == Mode.Verifier ? address(verifier) : address(0),
            nonce: s.nonce
        });
    }

    function _sign(uint256 pk, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }
}
