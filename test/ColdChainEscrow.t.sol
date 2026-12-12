// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {EscrowBase} from "./EscrowBase.t.sol";
import {ColdChainEscrow} from "../contracts/ColdChainEscrow.sol";
import {ReentrantUSDC} from "./mocks/ReentrantUSDC.t.sol";
import {FailingCertificate} from "./mocks/FailingCertificate.t.sol";

/// @dev Unit tests for ColdChainEscrow v0.2 — the settlement rules and access control.
contract ColdChainEscrowTest is EscrowBase {
    function test_HappyPathReleasesToSeller() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(MIN_READINGS);
        vm.prank(oracle);
        escrow.endTrip();

        assertEq(uint8(escrow.state()), uint8(ColdChainEscrow.TripState.Completed));
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
        assertEq(usdc.balanceOf(address(escrow)), 0);
        assertFalse(escrow.tempBreached());
    }

    function test_ReleasesWithMoreThanMinReadings() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(MIN_READINGS + 3);
        vm.prank(oracle);
        escrow.endTrip();
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
    }

    function test_EndTripWithoutEnoughReadingsReverts() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(MIN_READINGS - 1);
        vm.prank(oracle);
        vm.expectRevert(
            abi.encodeWithSignature("InsufficientReadings(uint256,uint256)", MIN_READINGS - 1, MIN_READINGS)
        );
        escrow.endTrip();
        // escrow must still be funded
        assertEq(usdc.balanceOf(address(escrow)), TRIP_AMOUNT);
    }

    function test_BreachRefundsBuyerEvenWithFewReadings() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(2);
        vm.prank(oracle);
        escrow.recordTemperature(9 * DEGREE); // 9 °C — out of band
        vm.prank(oracle);
        escrow.endTrip();

        assertTrue(escrow.tempBreached());
        assertEq(usdc.balanceOf(buyer), 1_000_000e6); // fully refunded
        assertEq(usdc.balanceOf(address(escrow)), 0);
    }

    function test_MilliDegreeBoundary_Temps() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.startPrank(oracle);
        escrow.recordTemperature(2_000); // exactly min — safe
        escrow.recordTemperature(8_000); // exactly max — safe
        escrow.recordTemperature(1_999); // just below — breach
        vm.stopPrank();
        assertTrue(escrow.tempBreached());

        // and a fresh trip: 8_001 breaches too
        setUp();
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.prank(oracle);
        escrow.recordTemperature(8_001);
        assertTrue(escrow.tempBreached());
    }

    function test_OnlyBuyerCanStartTrip() public {
        vm.prank(seller);
        usdc.approve(address(escrow), TRIP_AMOUNT);
        vm.prank(seller);
        vm.expectRevert(ColdChainEscrow.OnlyBuyer.selector);
        escrow.startTrip(TRIP_AMOUNT, DURATION);
    }

    function test_CannotStartTripTwice() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.prank(buyer);
        usdc.approve(address(escrow), TRIP_AMOUNT);
        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSignature("InvalidState(uint8,uint8)", 0, 1)
        );
        escrow.startTrip(TRIP_AMOUNT, DURATION);
    }

    function test_OnlyOracleCanRecordAndEnd() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.startPrank(seller);
        vm.expectRevert(ColdChainEscrow.OnlyOracle.selector);
        escrow.recordTemperature(4 * DEGREE);
        vm.expectRevert(ColdChainEscrow.OnlyOracle.selector);
        escrow.endTrip();
        vm.stopPrank();
    }

    function test_ZeroAmountAndBadDurationRevert() public {
        vm.prank(buyer);
        usdc.approve(address(escrow), TRIP_AMOUNT);
        vm.prank(buyer);
        vm.expectRevert(ColdChainEscrow.ZeroAmount.selector);
        escrow.startTrip(0, DURATION);
        vm.prank(buyer);
        vm.expectRevert(ColdChainEscrow.ZeroDuration.selector);
        escrow.startTrip(TRIP_AMOUNT, 0);
        vm.prank(buyer);
        vm.expectRevert(ColdChainEscrow.DurationTooLong.selector);
        escrow.startTrip(TRIP_AMOUNT, MAX_DURATION + 1);
    }

    function test_TimeoutRefundsBuyerAfterDeadline() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(3); // oracle goes silent mid-trip
        vm.warp(block.timestamp + DURATION + 1);
        // permissionless: anyone (here: seller, an adversary) can trigger the refund
        vm.prank(seller);
        escrow.timeoutRefund();

        assertTrue(escrow.timedOut());
        assertEq(usdc.balanceOf(buyer), 1_000_000e6);
        assertEq(usdc.balanceOf(address(escrow)), 0);
    }

    function test_TimeoutRevertsBeforeDeadline() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.warp(block.timestamp + DURATION);
        vm.expectRevert(
            abi.encodeWithSignature("DeadlineNotReached(uint64,uint256)", uint64(block.timestamp), block.timestamp)
        );
        escrow.timeoutRefund();
    }

    function test_EvidenceHashChainBuilds() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        bytes32 expected;
        uint64 ts = uint64(block.timestamp);
        vm.prank(oracle);
        escrow.recordTemperature(4 * DEGREE);
        expected = keccak256(abi.encode(expected, 4 * DEGREE, ts));
        assertEq(escrow.evidenceHash(), expected);

        vm.prank(oracle);
        escrow.recordTemperature(5 * DEGREE);
        expected = keccak256(abi.encode(expected, 5 * DEGREE, ts));
        assertEq(escrow.evidenceHash(), expected);
    }

    function test_ReentrancyGuardBlocksMaliciousToken() public {
        ReentrantUSDC rUsdc = new ReentrantUSDC(address(escrow));
        // escrow's paymentToken is immutable, so deploy a fresh escrow on rUsdc
        vm.prank(buyer);
        ColdChainEscrow rEscrow = new ColdChainEscrow(rUsdc, seller, oracle, address(0), MIN_READINGS, MAX_DURATION);
        rUsdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        rUsdc.approve(address(rEscrow), TRIP_AMOUNT);
        vm.prank(buyer);
        rEscrow.startTrip(TRIP_AMOUNT, DURATION);
        for (uint256 i = 0; i < MIN_READINGS; i++) {
            vm.prank(oracle);
            rEscrow.recordTemperature(4 * DEGREE);
        }
        vm.prank(oracle);
        rEscrow.endTrip(); // settlement tx must not revert: reentrant call is swallowed
        assertEq(rUsdc.balanceOf(seller), TRIP_AMOUNT);
        assertEq(rUsdc.balanceOf(address(rEscrow)), 0);
    }

    function test_FailingCertificateDoesNotBlockRelease() public {
        setUpWithCertificate();
        FailingCertificate bad = new FailingCertificate();
        // deploy an escrow wired to the failing cert, prove release still lands
        vm.prank(buyer);
        ColdChainEscrow escrow2 =
            new ColdChainEscrow(usdc, seller, oracle, address(bad), MIN_READINGS, MAX_DURATION);
        vm.prank(buyer);
        usdc.approve(address(escrow2), TRIP_AMOUNT);
        vm.prank(buyer);
        escrow2.startTrip(TRIP_AMOUNT, DURATION);
        for (uint256 i = 0; i < MIN_READINGS; i++) {
            vm.prank(oracle);
            escrow2.recordTemperature(4 * DEGREE);
        }
        vm.prank(oracle);
        escrow2.endTrip();
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
    }

    function test_CertificateMintedOnRelease() public {
        setUpWithCertificate();
        vm.prank(buyer);
        usdc.approve(address(escrow), TRIP_AMOUNT);
        vm.prank(buyer);
        escrow.startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(MIN_READINGS);
        vm.prank(oracle);
        escrow.endTrip();

        assertEq(cert.totalMinted(), 1);
        assertEq(cert.ownerOf(0), buyer);
        assertEq(cert.evidenceCommitments(0), escrow.evidenceHash());
    }
}
