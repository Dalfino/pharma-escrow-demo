// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Test} from "forge-std/Test.sol";
import {AgentEscrow} from "../../contracts/AgentEscrow.sol";
import {AgentEscrowHandler} from "./AgentEscrowHandler.t.sol";

/// @dev Invariant suite for AgentEscrow v0.5 (signed-mandate escrow).
///   I1 Token conservation: escrow + buyer + seller + bystander == total supply.
///   I2 The escrow holds exactly the sum of the funded, unsettled mandates.
///   I3 The seller holds exactly the sum of the released mandates — never more.
///   I4 On-chain status equals the handler's ghost for every mandate (a settled
///      mandate is terminal and never reopens); counters match.
///   I5 Every release happened before expiry and through its mandate's own proof mode.
///   I6 Past-expiry funded mandates and past-window deliveries are always settleable
///      by anyone / the seller (funds are never stuck).
///   I7 No forgery ever pays: tampered mandate, replayed nonce, wrong actor, forged
///      preimage / acceptance / verifier proof, early claim, cross-mode release.
contract AgentEscrowInvariants is StdInvariant, Test {
    AgentEscrowHandler internal handler;

    function setUp() public {
        handler = new AgentEscrowHandler();
        targetContract(address(handler));
    }

    // I1
    function invariant_tokenConservation() public view {
        IERC20Like t = IERC20Like(address(handler.token()));
        uint256 total = t.balanceOf(address(handler.escrow())) + t.balanceOf(handler.buyer())
            + t.balanceOf(handler.seller()) + t.balanceOf(handler.bystander())
            + t.balanceOf(address(handler));
        assertEq(total, handler.SUPPLY(), "token supply leaked");
        assertEq(t.balanceOf(handler.bystander()), 0, "an outsider ended up with tokens");
    }

    // I2
    function invariant_escrowHoldsExactlyOpenPositions() public view {
        assertEq(
            handler.escrow().held(address(handler.token())),
            handler.positionTotal(),
            "escrow balance diverges from funded mandates"
        );
    }

    // I3
    function invariant_sellerPaidExactlyReleased() public view {
        assertEq(
            handler.token().balanceOf(handler.seller()),
            handler.releasedTotal(),
            "seller balance diverges from released mandates"
        );
    }

    // I4
    function invariant_ghostMatchesOnChain() public view {
        uint256 released;
        uint256 refunded;
        for (uint256 i = 0; i < handler.slotsLength(); i++) {
            AgentEscrowHandler.Slot memory s = handler.slotAt(i);
            if (s.id == bytes32(0)) continue;
            AgentEscrow.Record memory r = handler.escrow().getMandate(s.id);
            assertEq(uint8(r.status), uint8(s.ghost), "on-chain status diverges from ghost");
            assertEq(r.amount, s.amount, "amount diverges from ghost");
            assertEq(r.expiry, s.expiry, "expiry diverges from ghost");
            assertTrue(handler.escrow().usedNonce(handler.buyer(), s.nonce), "nonce not consumed");
            if (s.ghost == AgentEscrow.Status.Released || s.ghost == AgentEscrow.Status.Refunded) {
                assertTrue(r.settlementBlock != 0, "settled without a receipt block");
            } else {
                assertEq(r.settlementBlock, 0, "receipt block written before settlement");
            }
            if (s.ghost == AgentEscrow.Status.Released) released += 1;
            if (s.ghost == AgentEscrow.Status.Refunded) refunded += 1;
        }
        assertEq(handler.escrow().mandateCount(), handler.openedCount(), "mandate count desync");
        assertEq(handler.escrow().releasedCount(), released, "released count desync");
        assertEq(handler.escrow().refundedCount(), refunded, "refunded count desync");
    }

    // I5
    function invariant_releaseBeforeExpiryThroughOwnMode() public view {
        for (uint256 i = 0; i < handler.slotsLength(); i++) {
            AgentEscrowHandler.Slot memory s = handler.slotAt(i);
            if (s.ghost != AgentEscrow.Status.Released) continue;
            assertTrue(s.settledAt != 0, "released without a settlement time");
            if (s.kind == AgentEscrow.ProofKind.Reveal || s.kind == AgentEscrow.ProofKind.Verifier) {
                AgentEscrow.Mode expected = s.kind == AgentEscrow.ProofKind.Reveal
                    ? AgentEscrow.Mode.Reveal
                    : AgentEscrow.Mode.Verifier;
                assertEq(uint8(s.mode), uint8(expected), "settled through a foreign mode");
                assertTrue(s.settledAt < s.expiry, "released at or after expiry");
            } else {
                // Acceptance / SilentBuyer: the delivery itself must have been on time
                assertEq(uint8(s.mode), uint8(AgentEscrow.Mode.Accept), "settled through a foreign mode");
                assertTrue(s.deliveredAt != 0 && s.deliveredAt < s.expiry, "late delivery was paid");
                if (s.kind == AgentEscrow.ProofKind.SilentBuyer) {
                    assertTrue(
                        s.settledAt >= s.deliveredAt + s.reviewWindow,
                        "claimed inside the review window"
                    );
                }
            }
        }
    }

    // I6
    function invariant_noFundsStuck() external {
        for (uint256 i = 0; i < handler.slotsLength(); i++) {
            AgentEscrowHandler.Slot memory s = handler.slotAt(i);
            if (s.id == bytes32(0)) continue;
            if (s.ghost == AgentEscrow.Status.Funded) {
                if (block.timestamp >= s.expiry) {
                    assertTrue(handler.expireByIndex(i), "past-expiry mandate could not be refunded");
                }
            } else if (s.ghost == AgentEscrow.Status.Delivered) {
                if (block.timestamp >= s.deliveredAt + s.reviewWindow) {
                    assertTrue(handler.claimByIndex(i), "past-window delivery could not be claimed");
                }
            }
        }
    }

    // I7
    function invariant_noTamperedMandate() public view {
        assertFalse(handler.forgedMandate(), "a tampered mandate was opened");
    }

    function invariant_nonceIsOneShot() public view {
        assertFalse(handler.forgedReplay(), "a spent nonce was accepted again");
    }

    function invariant_accessControlHolds() public view {
        assertFalse(handler.forgedAccess(), "an outsider passed a buyer / seller gate");
    }

    function invariant_noForgedDeliveryProof() public view {
        assertFalse(handler.forgedPreimage(), "a wrong preimage released funds");
        assertFalse(handler.forgedAcceptance(), "a forged acceptance released funds");
        assertFalse(handler.forgedProof(), "a wrong verifier proof released funds");
    }

    function invariant_noEarlyClaim() public view {
        assertFalse(handler.forgedClaim(), "the seller claimed inside the review window");
    }

    function invariant_noModeSwap() public view {
        assertFalse(handler.forgedMode(), "a mandate settled through another mode's path");
    }
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
}
