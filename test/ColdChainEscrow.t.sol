// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {EscrowBase} from "./EscrowBase.t.sol";
import {ColdChainEscrow} from "../contracts/ColdChainEscrow.sol";
import {ReentrantUSDC} from "./mocks/ReentrantUSDC.t.sol";
import {FailingCertificate} from "./mocks/FailingCertificate.t.sol";

/// @dev Unit tests for ColdChainEscrow v0.4 — device-attested quorum oracle.
contract ColdChainEscrowTest is EscrowBase {
    function test_HappyPathReleasesToSeller() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(4); // 12 clean readings >= 10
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
        // sensor3 is compromised/malfunctioning: it attests an out-of-band reading
        _record(sensor3, DEV3_PRIV, 9 * DEGREE);
        // sensors 1-2 keep clean logs covering minReadings on their own
        for (uint256 i = 0; i < 5; i++) {
            _record(sensor1, DEV1_PRIV, 4 * DEGREE);
            _record(sensor2, DEV2_PRIV, 4 * DEGREE);
        }
        assertEq(escrow.breachedSensors(), 1);
        assertFalse(escrow.majorityBreached()); // 1*2 <= 3
        assertEq(escrow.cleanReadings(), 10); // the compromised sensor's logs don't count

        vm.prank(sensor2);
        escrow.endTrip();
        // majority clean => seller is still paid
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
        assertEq(usdc.balanceOf(address(escrow)), 0);
    }

    function test_MajorityBreachRefundsBuyer() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _record(sensor2, DEV2_PRIV, 9 * DEGREE);
        _record(sensor3, DEV3_PRIV, 1 * DEGREE);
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
        ColdChainEscrow.DeviceKey[] memory dk = new ColdChainEscrow.DeviceKey[](1);
        dk[0] = ColdChainEscrow.DeviceKey(sensor1, DEV1_QX, DEV1_QY);
        vm.prank(buyer);
        ColdChainEscrow soloEscrow =
            new ColdChainEscrow(usdc, seller, solo, dk, address(0), MIN_READINGS, MAX_DURATION);
        vm.prank(buyer);
        usdc.approve(address(soloEscrow), TRIP_AMOUNT);
        vm.prank(buyer);
        soloEscrow.startTrip(TRIP_AMOUNT, DURATION);
        (uint256 idx, , ) = soloEscrow.sensors(sensor1);
        uint64 ts = uint64(block.timestamp);
        (bytes32 r, bytes32 s) = _signReading(DEV1_PRIV, _readingDigest(sensor1, 9 * DEGREE, ts, idx));
        vm.prank(sensor1);
        soloEscrow.recordTemperature(9 * DEGREE, ts, r, s);
        assertTrue(soloEscrow.majorityBreached());
        vm.prank(sensor1);
        soloEscrow.endTrip();
        assertEq(usdc.balanceOf(buyer), 1_000_000e6);
    }

    function test_ConstructorRejectsBadPanelsAndDevices() public {
        address[] memory p = new address[](2);
        p[0] = sensor1;
        p[1] = sensor1;
        ColdChainEscrow.DeviceKey[] memory dk2 = new ColdChainEscrow.DeviceKey[](2);
        dk2[0] = ColdChainEscrow.DeviceKey(sensor1, DEV1_QX, DEV1_QY);
        dk2[1] = ColdChainEscrow.DeviceKey(sensor2, DEV2_QX, DEV2_QY);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(ColdChainEscrow.DuplicateOracle.selector, sensor1));
        new ColdChainEscrow(usdc, seller, p, dk2, address(0), MIN_READINGS, MAX_DURATION);

        // device list shorter than panel
        address[] memory p3 = new address[](3);
        p3[0] = sensor1;
        p3[1] = sensor2;
        p3[2] = sensor3;
        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(ColdChainEscrow.PanelDeviceMismatch.selector, 3, 2)
        );
        new ColdChainEscrow(usdc, seller, p3, dk2, address(0), MIN_READINGS, MAX_DURATION);

        // device key not on the P-256 curve (0,0)
        ColdChainEscrow.DeviceKey[] memory dkBad = new ColdChainEscrow.DeviceKey[](3);
        dkBad[0] = ColdChainEscrow.DeviceKey(sensor1, DEV1_QX, DEV1_QY);
        dkBad[1] = ColdChainEscrow.DeviceKey(sensor2, DEV2_QX, DEV2_QY);
        dkBad[2] = ColdChainEscrow.DeviceKey(sensor3, bytes32(0), bytes32(0));
        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(ColdChainEscrow.InvalidDevicePublicKey.selector, bytes32(0), bytes32(0))
        );
        new ColdChainEscrow(usdc, seller, p3, dkBad, address(0), MIN_READINGS, MAX_DURATION);

        // device bound to an address that is not a panel sensor
        ColdChainEscrow.DeviceKey[] memory dkOut = new ColdChainEscrow.DeviceKey[](3);
        dkOut[0] = ColdChainEscrow.DeviceKey(sensor1, DEV1_QX, DEV1_QY);
        dkOut[1] = ColdChainEscrow.DeviceKey(sensor2, DEV2_QX, DEV2_QY);
        dkOut[2] = ColdChainEscrow.DeviceKey(seller, DEV3_QX, DEV3_QY);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(ColdChainEscrow.DeviceNotInPanel.selector, seller));
        new ColdChainEscrow(usdc, seller, p3, dkOut, address(0), MIN_READINGS, MAX_DURATION);
    }

    // ------------------------------------------------------ settlement rules

    function test_ReleasesWithMoreThanMinReadings() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(4);
        vm.prank(sensor3);
        escrow.endTrip();
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
    }

    function test_EndTripWithoutEnoughCleanReadingsReverts() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(3); // 9 clean readings < 10
        vm.prank(sensor1);
        vm.expectRevert(
            abi.encodeWithSignature("InsufficientCleanReadings(uint256,uint256)", 9, MIN_READINGS)
        );
        escrow.endTrip();
        assertEq(usdc.balanceOf(address(escrow)), TRIP_AMOUNT);
    }

    function test_ChattyCompromisedSensorCannotBackEvidence() public {
        // the v0.4 hole-fix: sensor3 floods 15 clean readings, then breaches —
        // its 15 disowned readings must NOT satisfy the minReadings gate
        _startTrip(TRIP_AMOUNT, DURATION);
        for (uint256 i = 0; i < 15; i++) {
            _record(sensor3, DEV3_PRIV, 4 * DEGREE);
        }
        _record(sensor3, DEV3_PRIV, 9 * DEGREE); // its one breach
        _record(sensor1, DEV1_PRIV, 4 * DEGREE);
        _record(sensor2, DEV2_PRIV, 4 * DEGREE);
        // aggregate = 18, clean = 2 → far below minReadings
        assertEq(escrow.readingsRecorded(), 18);
        assertEq(escrow.cleanReadings(), 2);
        (, bool s3Breached, ) = escrow.sensors(sensor3);
        assertTrue(s3Breached);
        vm.prank(sensor1);
        vm.expectRevert(
            abi.encodeWithSignature("InsufficientCleanReadings(uint256,uint256)", 2, MIN_READINGS)
        );
        escrow.endTrip();

        // honest sensors top up to 10 clean readings → release proceeds
        for (uint256 i = 0; i < 4; i++) {
            _record(sensor1, DEV1_PRIV, 4 * DEGREE);
            _record(sensor2, DEV2_PRIV, 4 * DEGREE);
        }
        assertEq(escrow.cleanReadings(), 10);
        vm.prank(sensor2);
        escrow.endTrip();
        assertEq(usdc.balanceOf(seller), TRIP_AMOUNT);
    }

    function test_BreachMajorityRefundsEvenWithFewReadings() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _record(sensor1, DEV1_PRIV, 9 * DEGREE);
        _record(sensor2, DEV2_PRIV, 1_500); // 1.5 °C — below band
        vm.prank(sensor1);
        escrow.endTrip();
        assertTrue(escrow.majorityBreached());
        assertEq(usdc.balanceOf(buyer), 1_000_000e6);
    }

    function test_MilliDegreeBoundary_Temps() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _record(sensor1, DEV1_PRIV, 2_000); // exactly min — safe
        _record(sensor1, DEV1_PRIV, 8_000); // exactly max — safe
        _record(sensor1, DEV1_PRIV, 1_999); // just below — breach
        (, bool s1Breached, ) = escrow.sensors(sensor1);
        assertTrue(s1Breached);
        assertFalse(escrow.majorityBreached()); // one sensor cannot flip the verdict

        // fresh trip: 8_001 breaches too
        setUp();
        _startTrip(TRIP_AMOUNT, DURATION);
        _record(sensor1, DEV1_PRIV, 8_001);
        (, bool s1Breached2, ) = escrow.sensors(sensor1);
        assertTrue(s1Breached2);
    }

    // ------------------------------------------------- device attestation

    function test_StolenSensorEoaCannotForgeReadings() public {
        // the sensor EOA key is stolen; without the DEVICE key (DEV1_PRIV) no
        // reading can be accepted — signatures against DEV1_QX/QY fail
        _startTrip(TRIP_AMOUNT, DURATION);
        uint64 ts = uint64(block.timestamp);
        (bytes32 r, bytes32 s) = _signReading(DEV2_PRIV, _readingDigest(sensor1, 4 * DEGREE, ts, 0));
        vm.prank(sensor1);
        vm.expectRevert(abi.encodeWithSelector(ColdChainEscrow.BadDeviceSignature.selector, sensor1));
        escrow.recordTemperature(4 * DEGREE, ts, r, s);

        // same device key, but a tampered temperature in the calldata: digest differs
        (bytes32 r2, bytes32 s2) = _signReading(DEV1_PRIV, _readingDigest(sensor1, 4 * DEGREE, ts, 0));
        vm.prank(sensor1);
        vm.expectRevert(abi.encodeWithSelector(ColdChainEscrow.BadDeviceSignature.selector, sensor1));
        escrow.recordTemperature(5 * DEGREE, ts, r2, s2); // signed 4.0, submits 5.0

        // valid signature works
        vm.prank(sensor1);
        escrow.recordTemperature(4 * DEGREE, ts, r2, s2);
        assertEq(escrow.readingsRecorded(), 1);
    }

    function test_ReplayedSignatureRejectedByReadingIndex() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        uint64 ts = uint64(block.timestamp);
        (bytes32 r, bytes32 s) = _signReading(DEV1_PRIV, _readingDigest(sensor1, 4 * DEGREE, ts, 0));
        vm.prank(sensor1);
        escrow.recordTemperature(4 * DEGREE, ts, r, s);
        // same signature again: readingIndex is now 1, digest no longer matches
        vm.prank(sensor1);
        vm.expectRevert(abi.encodeWithSelector(ColdChainEscrow.BadDeviceSignature.selector, sensor1));
        escrow.recordTemperature(4 * DEGREE, ts, r, s);
    }

    function test_DeviceTimestampSkewReverts() public {
        _startTrip(TRIP_AMOUNT, DURATION);
        _recordSafeReadings(1);
        // device clock 16 minutes ahead of the chain — beyond the 15 min tolerance
        uint64 skewed = uint64(block.timestamp + 16 minutes + 1);
        (bytes32 r, bytes32 s) = _signReading(
            DEV2_PRIV, _readingDigest(sensor2, 4 * DEGREE, skewed, 0)
        );
        vm.prank(sensor2);
        vm.expectRevert(
            abi.encodeWithSelector(
                ColdChainEscrow.DeviceTimestampSkew.selector, skewed, uint64(block.timestamp)
            )
        );
        escrow.recordTemperature(4 * DEGREE, skewed, r, s);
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
        escrow.recordTemperature(4 * DEGREE, uint64(block.timestamp), bytes32(0), bytes32(0));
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
        _record(sensor1, DEV1_PRIV, 4 * DEGREE);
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
        _record(sensor1, DEV1_PRIV, 4 * DEGREE);
        expected = keccak256(abi.encode(expected, sensor1, 4 * DEGREE, ts));
        assertEq(escrow.evidenceHash(), expected);

        _record(sensor2, DEV2_PRIV, 5 * DEGREE);
        expected = keccak256(abi.encode(expected, sensor2, 5 * DEGREE, ts));
        assertEq(escrow.evidenceHash(), expected);
    }

    function test_ReentrancyGuardBlocksMaliciousToken() public {
        ReentrantUSDC rUsdc = new ReentrantUSDC(address(escrow));
        vm.prank(buyer);
        ColdChainEscrow rEscrow =
            new ColdChainEscrow(rUsdc, seller, panel, _deviceKeys(), address(0), MIN_READINGS, MAX_DURATION);
        rUsdc.mint(buyer, 1_000_000e6);
        vm.prank(buyer);
        rUsdc.approve(address(rEscrow), TRIP_AMOUNT);
        vm.prank(buyer);
        rEscrow.startTrip(TRIP_AMOUNT, DURATION);
        for (uint256 i = 0; i < 4; i++) {
            _recordOn(rEscrow, sensor1, DEV1_PRIV, 4 * DEGREE);
            _recordOn(rEscrow, sensor2, DEV2_PRIV, 4 * DEGREE);
            _recordOn(rEscrow, sensor3, DEV3_PRIV, 4 * DEGREE);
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
            new ColdChainEscrow(usdc, seller, panel, _deviceKeys(), address(bad), MIN_READINGS, MAX_DURATION);
        vm.prank(buyer);
        usdc.approve(address(escrow2), TRIP_AMOUNT);
        vm.prank(buyer);
        escrow2.startTrip(TRIP_AMOUNT, DURATION);
        for (uint256 i = 0; i < 4; i++) {
            _recordOn(escrow2, sensor1, DEV1_PRIV, 4 * DEGREE);
            _recordOn(escrow2, sensor2, DEV2_PRIV, 4 * DEGREE);
            _recordOn(escrow2, sensor3, DEV3_PRIV, 4 * DEGREE);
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

    /// @dev like _record but against an arbitrary escrow instance.
    function _recordOn(ColdChainEscrow e, address sensor, uint256 devPriv, int256 temp) internal {
        (uint256 idx, , ) = e.sensors(sensor);
        uint64 ts = uint64(block.timestamp);
        (bytes32 r, bytes32 s) = _signReading(devPriv, _readingDigest(sensor, temp, ts, idx));
        vm.prank(sensor);
        e.recordTemperature(temp, ts, r, s);
    }
}
