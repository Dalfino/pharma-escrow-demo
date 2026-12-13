// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ColdChainEscrow} from "../contracts/ColdChainEscrow.sol";
import {ComplianceCertificate} from "../contracts/ComplianceCertificate.sol";
import {MockUSDC} from "../contracts/mocks/MockUSDC.sol";

/// @dev Shared fixtures for all ColdChainEscrow tests (3-sensor panel, device-attested).
abstract contract EscrowBase is Test {
    MockUSDC internal usdc;
    ComplianceCertificate internal cert;
    ColdChainEscrow internal escrow;

    address internal buyer = makeAddr("buyer");
    address internal seller = makeAddr("seller");
    address internal sensor1 = makeAddr("sensor1");
    address internal sensor2 = makeAddr("sensor2");
    address internal sensor3 = makeAddr("sensor3");
    address[] internal panel;
    ColdChainEscrow.DeviceKey[] internal devices;

    // P-256 device keys for the ATECC608B story: the chip holds the private key
    // and signs SHA-256 digests; here the private scalars live in the test only.
    uint256 internal constant DEV1_PRIV = 0x00000000000000000000000000000000000000000000000000000000000a11ce;
    bytes32 internal constant DEV1_QX = 0x7268876e19db7d7a651d55d5f3cd08b0f14f0f2d99ac383d56e705cc58b2de09;
    bytes32 internal constant DEV1_QY = 0x272f3460d10844d9d8a77c0f6f5754c8e1c7fa3a58c6671f9199d8710af43878;
    uint256 internal constant DEV2_PRIV = 0x0000000000000000000000000000000000000000000000000000000000000b0b;
    bytes32 internal constant DEV2_QX = 0xdacc2598696d8feff1693a003a3324db9a6005da6a93d9bd7b780ca0583f4cbb;
    bytes32 internal constant DEV2_QY = 0x3af2478a720a762a6fe47f3243ed3a621e794aee55323aa2a7a96048a06bbd3c;
    uint256 internal constant DEV3_PRIV = 0x0000000000000000000000000000000000000000000000000000000000c0ffee;
    bytes32 internal constant DEV3_QX = 0xd360332fad9bc83afaff4a740de8a516bf1b8fb3fde360ff1d03979c1f943ee2;
    bytes32 internal constant DEV3_QY = 0xe8a66007fd276b0271265c6db092c4a0c5eb8c45fdc436502c8a095f5d5745f2;

    /// @dev secp256r1 group order (OZ P256.N) — used for low-s normalization.
    uint256 internal constant P256_N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551;

    uint256 internal constant MIN_READINGS = 10;
    uint256 internal constant MAX_DURATION = 7 days;
    uint256 internal constant TRIP_AMOUNT = 1_000e6; // 1,000 USDC
    uint256 internal constant DURATION = 1 hours;
    int256 internal constant DEGREE = 1_000; // 1 °C in milli-degrees

    function setUp() public virtual {
        panel = new address[](3);
        panel[0] = sensor1;
        panel[1] = sensor2;
        panel[2] = sensor3;
        usdc = new MockUSDC("Mock USDC", "USDC", 6);
        vm.prank(buyer);
        escrow = new ColdChainEscrow(usdc, seller, panel, _deviceKeys(), address(0), MIN_READINGS, MAX_DURATION);
        usdc.mint(buyer, 1_000_000e6);
    }

    function _deviceKeys() internal view returns (ColdChainEscrow.DeviceKey[] memory dks) {
        dks = new ColdChainEscrow.DeviceKey[](3);
        dks[0] = ColdChainEscrow.DeviceKey(sensor1, DEV1_QX, DEV1_QY);
        dks[1] = ColdChainEscrow.DeviceKey(sensor2, DEV2_QX, DEV2_QY);
        dks[2] = ColdChainEscrow.DeviceKey(sensor3, DEV3_QX, DEV3_QY);
    }

    /// @dev Deploy with certificate wired up: escrow references cert, cert minter = escrow.
    function setUpWithCertificate() internal {
        cert = new ComplianceCertificate("https://example.com/cert/");
        vm.prank(buyer);
        escrow = new ColdChainEscrow(usdc, seller, panel, _deviceKeys(), address(cert), MIN_READINGS, MAX_DURATION);
        cert.setMinter(address(escrow));
    }

    /// @dev Approve + fund + start a trip from the buyer.
    function _startTrip(uint256 amount, uint256 duration) internal {
        vm.prank(buyer);
        usdc.approve(address(escrow), amount);
        vm.prank(buyer);
        escrow.startTrip(amount, duration);
    }

    /// @dev Exact digest the contract reconstructs:
    ///      sha256(abi.encode(sensor, tempMilliC, deviceTimestamp, readingIndex)).
    function _readingDigest(address sensor, int256 temp, uint64 deviceTs, uint256 idx)
        internal pure returns (bytes32)
    {
        return sha256(abi.encode(sensor, temp, deviceTs, idx));
    }

    /// @dev Sign a reading digest with a device key; normalizes s to the low half
    ///      (the contract enforces OZ P256's low-s rule).
    function _signReading(uint256 devPriv, bytes32 digest)
        internal pure returns (bytes32 r, bytes32 s)
    {
        (r, s) = vm.signP256(devPriv, digest);
        if (uint256(s) > P256_N / 2) {
            s = bytes32(P256_N - uint256(s));
        }
    }

    /// @dev Record one attested reading from `sensor` (deviceTs = chain time).
    function _record(address sensor, uint256 devPriv, int256 temp) internal {
        (uint256 idx, , ) = escrow.sensors(sensor); // sensor's own reading index
        uint64 ts = uint64(block.timestamp);
        (bytes32 r, bytes32 s) = _signReading(devPriv, _readingDigest(sensor, temp, ts, idx));
        vm.prank(sensor);
        escrow.recordTemperature(temp, ts, r, s);
    }

    /// @dev Each panel sensor records `n` in-band readings around 4 °C
    ///      (3n aggregate readings).
    function _recordSafeReadings(uint256 n) internal {
        for (uint256 i = 0; i < n; i++) {
            _record(sensor1, DEV1_PRIV, 4 * DEGREE);
            _record(sensor2, DEV2_PRIV, 4 * DEGREE);
            _record(sensor3, DEV3_PRIV, 4 * DEGREE);
        }
    }
}
