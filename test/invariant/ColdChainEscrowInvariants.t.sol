// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Test} from "forge-std/Test.sol";
import {ColdChainEscrow} from "../../contracts/ColdChainEscrow.sol";
import {EscrowHandler} from "./EscrowHandler.t.sol";

/// @dev Invariant suite for ColdChainEscrow v0.4 (device-attested quorum oracle).
///   I1 Token conservation: escrow + buyer + seller balances always equal total supply.
///   I2 No release without clean evidence: a completed, clean-verdict, non-timed-out
///      trip required >= `minReadings` readings from NON-breached sensors.
///   I3 Completed escrows hold zero balance (settlement is all-or-nothing).
///   I4 Seller receives exactly the amounts released to it (never overpaid).
///   I5 Past-deadline in-progress trips are always refundable (funds never stuck).
///   I6 Ghost state stays in sync with on-chain counters (no missed transitions),
///      including the breached-sensor count that drives the quorum verdict.
contract ColdChainEscrowInvariants is StdInvariant, Test {
    EscrowHandler internal handler;

    function setUp() public {
        handler = new EscrowHandler();
        targetContract(address(handler));
    }

    // I1
    function invariant_tokenConservation() public view {
        uint256 total = handler.token().balanceOf(address(handler.escrow()))
            + handler.token().balanceOf(handler.buyer())
            + handler.token().balanceOf(handler.seller());
        assertEq(total, handler.SUPPLY(), "token supply leaked");
    }

    // I2
    function invariant_noReleaseWithoutCleanEvidence() public view {
        if (
            uint8(handler.escrow().state()) == uint8(ColdChainEscrow.TripState.Completed)
                && !handler.ghostBreached() && !handler.escrow().timedOut()
        ) {
            uint256 clean = _cleanReadings(handler.escrow());
            assertGe(clean, handler.escrow().minReadings(), "released without enough clean readings");
        }
    }

    // I3
    function invariant_completedHoldsZeroBalance() public view {
        if (uint8(handler.escrow().state()) == uint8(ColdChainEscrow.TripState.Completed)) {
            assertEq(handler.escrow().getBalance(), 0, "completed escrow still holds funds");
        }
    }

    // I4
    function invariant_sellerPaidMatches() public view {
        assertEq(
            handler.token().balanceOf(handler.seller()),
            handler.ghostSellerPaid(),
            "seller balance diverges from released amounts"
        );
    }

    // I5
    function invariant_pastDeadlineIsAlwaysRefundable() public {
        if (
            uint8(handler.escrow().state()) == uint8(ColdChainEscrow.TripState.InProgress)
                && block.timestamp > handler.escrow().deadline()
        ) {
            // must not revert — anyone can trigger the refund
            handler.escrow().timeoutRefund();
            assertEq(uint8(handler.escrow().state()), uint8(ColdChainEscrow.TripState.Completed));
        }
    }

    // I6
    function invariant_ghostSync() public view {
        assertEq(handler.ghostReadings(), handler.escrow().readingsRecorded(), "reading counter desync");
        assertEq(handler.ghostBreachedSensors(), handler.escrow().breachedSensors(), "breached-sensor desync");
        assertEq(handler.ghostBreached(), handler.escrow().majorityBreached(), "verdict desync");
        if (handler.ghostSettlementCount() > 0) {
            assertEq(
                uint8(handler.escrow().state()),
                uint8(ColdChainEscrow.TripState.Completed),
                "ghost settlement without on-chain completion"
            );
        }
    }

    /// @dev Recompute the clean-reading count from on-chain per-sensor state.
    function _cleanReadings(ColdChainEscrow e) internal view returns (uint256 total) {
        uint256 n = e.oracleCount();
        for (uint256 i = 0; i < n; i++) {
            address sensor = e.oracleList(i);
            (uint256 readings, bool breached, ) = e.sensors(sensor);
            if (!breached) total += readings;
        }
    }
}
