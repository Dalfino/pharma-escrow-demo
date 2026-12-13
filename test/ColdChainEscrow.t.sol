// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {EscrowBase} from "./EscrowBase.t.sol";
import {ColdChainEscrow} from "../contracts/ColdChainEscrow.sol";
import {ReentrantUSDC} from "./mocks/ReentrantUSDC.t.sol";
import {FailingCertificate} from "./mocks/FailingCertificate.t.sol";

/// @dev Unit tests for ColdChainEscrow v0.3 — quorum oracle, settlement rules, access control.
contract ColdChainEscrowTest is EscrowBase {
    function test_HappyPathReleasesToSeller() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(4); // 12 aggregate readings >= 10
        vm.prank(sensor1);
        escrow.endTrip();

        assertEq(uint8(escrow.state()), uint8(ColdChainEscrow.TripState.Completed));
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
        assertEq(usdc.balanceOf(address(escrow)), 0);
        assertFalse(escrow.majorityBreached());
    }

    // ---------------------------------------------------------- quorum rules

    function test_OneTamperedSensorCannotKillPayment() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        // sensor3 is compromised/malfunctioning: it flags a breach
        vm.prank(sensor3);
        escrow.recordTemperature(9 * DEGREE);
        // sensors 1-2 keep clean logs covering minReadings aggregate
        vm.startPrank(sensor1);
        for (uint256 i = 0; i < 5; i++) escrow.recordTemperature(4 * DEGREE);
        vm.stopPrank();
        vm.startPrank(sensor2);
        for (uint256 i = 0; i < 5; i++) escrow.recordTemperature(4 * DEGREE);
        vm.stopPrank();
        assertEq(escrow.breachedSensors(), 1);
        assertFalse(escrow.majorityBreached()); // 1*2 <= 3

        vm.prank(sensor2);
        escrow.endTrip();
        // majority clean => seller is still paid
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
        assertEq(usdc.balanceOf(address(escrow)), 0);
    }

    function test_MajorityBreachRefundsBuyer() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.prank(sensor2);
        escrow.recordTemperature(9 * DEGREE);
        vm.prank(sensor3);
        escrow.recordTemperature(1 * DEGREE);
        assertTrue(escrow.majorityBreached()); // 2*2 > 3

        vm.prank(sensor1);
        escrow.endTrip();
        assertEq(usdc.balanceOf(buyer), 1_000_000e6); // refunded
        assertEq(usdc.balanceOf(address(escrow)), 0);
    }

    function test_PanelOfOneDegradesToV02Behavior() public {
        // single-sensor panel: 1*2 > 1, so one breach refunds (v0.2 semantics)
        address[] memory solo = new address[](1);
        solo[0] = sensor1;
        vm.prank(buyer);
        ColdChainEscrow soloEscrow =
            new ColdChainEscrow(usdc, seller, solo, address(0), MIN_READINGS, MAX_DURATION);
        vm.prank(buyer);
        usdc.approve(address(soloEscrow), TRIP_AMOUNT);
        vm.prank(buyer);
        soloEscrow.startTrip(TRIP_AMOUNT, DURATION);
        vm.prank(sensor1);
        soloEscrow.recordTemperature(9 * DEGREE);
        assertTrue(soloEscrow.majorityBreached());
        vm.prank(sensor1);
        soloEscrow.endTrip();
        assertEq(usdc.balanceOf(buyer), 1_000_000e6);
    }

    function test_ConstructorRejectsBadPanels() public {
        address[] memory p = new address[](2);
        p[0] = sensor1;
        p[1] = sensor1;
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(ColdChainEscrow.DuplicateOracle.selector, sensor1));
        new ColdChainEscrow(usdc, seller, p, address(0), MIN_READINGS, MAX_DURATION);

        address[] memory empty = new address[](0);
        vm.prank(buyer);
        vm.expectRevert(ColdChainEscrow.EmptyOraclePanel.selector);
        new ColdChainEscrow(usdc, seller, empty, address(0), MIN_READINGS, MAX_DURATION);
    }

    // ------------------------------------------------------ settlement rules

    function test_ReleasesWithMoreThanMinReadings() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(4);
        vm.prank(sensor3);
        escrow.endTrip();
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
    }

    function test_EndTripWithoutEnoughReadingsReverts() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(3); // 9 aggregate < 10
        vm.prank(sensor1);
        vm.expectRevert(
            abi.encodeWithSignature("InsufficientReadings(uint256,uint256)", 9, MIN_READINGS)
        );
        escrow.endTrip();
        assertEq(usdc.balanceOf(address(escrow)), TRIP_AMOUNT);
    }

    function test_BreachMajorityRefundsEvenWithFewReadings() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.prank(sensor1);
        escrow.recordTemperature(9 * DEGREE);
        vm.prank(sensor2);
        escrow.recordTemperature(1_500); // 1.5 °C — below band
        vm.prank(sensor1);
        escrow.endTrip();
        assertTrue(escrow.majorityBreached());
        assertEq(usdc.balanceOf(buyer), 1_000_000e6);
    }

    function test_MilliDegreeBoundary_Temps() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.startPrank(sensor1);
        escrow.recordTemperature(2_000); // exactly min — safe
        escrow.recordTemperature(8_000); // exactly max — safe
        escrow.recordTemperature(1_999); // just below — breach
        vm.stopPrank();
        (, bool s1Breached,) = escrow.sensors(sensor1);
        assertTrue(s1Breached);
        assertFalse(escrow.majorityBreached()); // one sensor cannot flip the verdict

        // fresh trip: 8_001 breaches too
        setUp();
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.prank(sensor1);
        escrow.recordTemperature(8_001);
        (, bool s1Breached2,) = escrow.sensors(sensor1);
        assertTrue(s1Breached2);
    }

    // ------------------------------------------------------- access control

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
        vm.expectRevert(abi.encodeWithSignature("InvalidState(uint8,uint8)", 0, 1));
        escrow.startTrip(TRIP_AMOUNT, DURATION);
    }

    function test_OnlyPanelSensorsCanRecordAndEnd() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.startPrank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(ColdChainEscrow.OnlyOracle.selector, seller)
        );
        escrow.recordTemperature(4 * DEGREE);
        vm.expectRevert(
            abi.encodeWithSelector(ColdChainEscrow.OnlyOracle.selector, seller)
        );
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

    // -------------------------------------------------------------- timeout

    function test_TimeoutRefundsBuyerAfterDeadline() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        vm.prank(sensor1);
        escrow.recordTemperature(4 * DEGREE);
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

    // ------------------------------------------------------------- evidence

    function test_EvidenceHashChainAttributesSensors() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        bytes32 expected;
        uint64 ts = uint64(block.timestamp);
        vm.prank(sensor1);
        escrow.recordTemperature(4 * DEGREE);
        expected = keccak256(abi.encode(expected, sensor1, 4 * DEGREE, ts));
        assertEq(escrow.evidenceHash(), expected);

        vm.prank(sensor2);
        escrow.recordTemperature(5 * DEGREE);
        expected = keccak256(abi.encode(expected, sensor2, 5 * DEGREE, ts));
        assertEq(escrow.evidenceHash(), expected);
    }

    function test_ReentrancyGuardBlocksMaliciousToken() public {
        ReentrantUSDC rUsdc = new ReentrantUSDC(address(escrow));
        vm.prank(buyer);
        ColdChainEscrow rEscrow =
            new ColdChainEscrow(rUsdc, seller, panel, address(0), MIN_READINGS, MAX_DURATION);
        rUsdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        rUsdc.approve(address(rEscrow), TRIP_AMOUNT);
        vm.prank(buyer);
        rEscrow.startTrip(TRIP_AMOUNT, DURATION);
        for (uint256 i = 0; i < 4; i++) {
            vm.prank(sensor1);
            rEscrow.recordTemperature(4 * DEGREE);
            vm.prank(sensor2);
            rEscrow.recordTemperature(4 * DEGREE);
            vm.prank(sensor3);
            rEscrow.recordTemperature(4 * DEGREE);
        }
        vm.prank(sensor1);
        rEscrow.endTrip(); // settlement tx must not revert: reentrant call is swallowed
        assertEq(rUsdc.balanceOf(seller), TRIP_AMOUNT);
        assertEq(rUsdc.balanceOf(address(rEscrow)), 0);
    }

    function test_FailingCertificateDoesNotBlockRelease() public {
        FailingCertificate bad = new FailingCertificate();
        vm.prank(buyer);
        ColdChainEscrow escrow2 =
            new ColdChainEscrow(usdc, seller, panel, address(bad), MIN_READINGS, MAX_DURATION);
        vm.prank(buyer);
        usdc.approve(address(escrow2), TRIP_AMOUNT);
        vm.prank(buyer);
        escrow2.startTrip(TRIP_AMOUNT, DURATION);
        for (uint256 i = 0; i < 4; i++) {
            vm.prank(sensor1);
            escrow2.recordTemperature(4 * DEGREE);
            vm.prank(sensor2);
            escrow2.recordTemperature(4 * DEGREE);
            vm.prank(sensor3);
            escrow2.recordTemperature(4 * DEGREE);
        }
        vm.prank(sensor1);
        escrow2.endTrip();
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
    }

    function test_CertificateMintedOnRelease() public {
        setUpWithCertificate();
        vm.prank(buyer);
        usdc.approve(address(escrow), TRIP_AMOUNT);
        vm.prank(buyer);
        escrow.startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(4);
        vm.prank(sensor1);
        escrow.endTrip();

        assertEq(cert.totalMinted(), 1);
        assertEq(cert.ownerOf(0), buyer);
        assertEq(cert.evidenceCommitments(0), escrow.evidenceHash());
    }
}
