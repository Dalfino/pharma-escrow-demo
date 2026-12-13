// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ColdChainEscrow} from "../../contracts/ColdChainEscrow.sol";
import {MockUSDC} from "../../contracts/mocks/MockUSDC.sol";

/// @dev Actor-based handler for the invariant suite (3-sensor panel, device-attested).
///      Every action is bounded and reverts are swallowed (the invariants assert
///      state properties afterwards, not per-call success). After a trip completes,
///      `rollover()` deploys a fresh escrow so the fuzzer exercises multiple
///      settlement cycles. Readings are properly device-signed: attestation must
///      never be the reason a call reverts, so the invariants measure settlement
///      logic, not signature plumbing.
contract EscrowHandler is Test {
    MockUSDC public token;
    ColdChainEscrow public escrow;

    address public buyer;
    address public seller;
    address[3] public panel;

    // device keys (same triples as the unit fixtures)
    uint256 internal constant DEV1_PRIV = 0x00000000000000000000000000000000000000000000000000000000000a11ce;
    bytes32 internal constant DEV1_QX = 0x7268876e19db7d7a651d55d5f3cd08b0f14f0f2d99ac383d56e705cc58b2de09;
    bytes32 internal constant DEV1_QY = 0x272f3460d10844d9d8a77c0f6f5754c8e1c7fa3a58c6671f9199d8710af43878;
    uint256 internal constant DEV2_PRIV = 0x0000000000000000000000000000000000000000000000000000000000000b0b;
    bytes32 internal constant DEV2_QX = 0xdacc2598696d8feff1693a003a3324db9a6005da6a93d9bd7b780ca0583f4cbb;
    bytes32 internal constant DEV2_QY = 0x3af2478a720a762a6fe47f3243ed3a621e794aee55323aa2a7a96048a06bbd3c;
    uint256 internal constant DEV3_PRIV = 0x0000000000000000000000000000000000000000000000000000000000c0ffee;
    bytes32 internal constant DEV3_QX = 0xd360332fad9bc83afaff4a740de8a516bf1b8fb3fde360ff1d03979c1f943ee2;
    bytes32 internal constant DEV3_QY = 0xe8a66007fd276b0271265c6db092c4a0c5eb8c45fdc436502c8a095f5d5745f2;
    uint256 internal constant P256_N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551;
    uint256[3] internal devPrivs;

    uint256 public constant SUPPLY = 10_000_000e6; // 10M USDC minted once, never burned
    uint256 public constant MAX_DURATION = 7 days;
    uint256 public constant MIN_READINGS = 5;
    uint256 public constant MAX_AMOUNT = 100_000e6;

    // Ghost variables tracking expected state (reset per escrow generation)
    uint256 public ghostReadings;
    bool public ghostBreached;        // majority breached
    uint256 public ghostBreachedSensors;
    uint256 public ghostSellerPaid;
    uint256 public ghostSettlementCount;

    constructor() {
        buyer = makeAddr("inv-buyer");
        seller = makeAddr("inv-seller");
        panel[0] = makeAddr("inv-sensor1");
        panel[1] = makeAddr("inv-sensor2");
        panel[2] = makeAddr("inv-sensor3");
        devPrivs[0] = DEV1_PRIV;
        devPrivs[1] = DEV2_PRIV;
        devPrivs[2] = DEV3_PRIV;
        token = new MockUSDC("Invariant USDC", "INVUSDC", 6);
        token.mint(buyer, SUPPLY);
        _deployEscrow();
    }

    function _deployEscrow() internal {
        address[] memory p = new address[](3);
        p[0] = panel[0];
        p[1] = panel[1];
        p[2] = panel[2];
        ColdChainEscrow.DeviceKey[] memory dk = new ColdChainEscrow.DeviceKey[](3);
        dk[0] = ColdChainEscrow.DeviceKey(panel[0], DEV1_QX, DEV1_QY);
        dk[1] = ColdChainEscrow.DeviceKey(panel[1], DEV2_QX, DEV2_QY);
        dk[2] = ColdChainEscrow.DeviceKey(panel[2], DEV3_QX, DEV3_QY);
        vm.prank(buyer);
        escrow = new ColdChainEscrow(token, seller, p, dk, address(0), MIN_READINGS, MAX_DURATION);
        ghostReadings = 0;
        ghostBreached = false;
        ghostBreachedSensors = 0;
        ghostSettlementCount = 0; // per-generation: I6 checks the current escrow only
    }

    /// @notice After a Completed trip, redeploy a fresh escrow (escrow is single-use).
    function rollover() external {
        if (uint8(escrow.state()) != uint8(ColdChainEscrow.TripState.Completed)) return;
        _deployEscrow();
    }

    function startTrip(uint256 amountSeed, uint256 durationSeed) external {
        uint256 amount = bound(amountSeed, 1, MAX_AMOUNT);
        uint256 duration = bound(durationSeed, 1, MAX_DURATION);
        vm.prank(buyer);
        token.approve(address(escrow), amount);
        vm.prank(buyer);
        try escrow.startTrip(amount, duration) {
            // funded
        } catch {
            // e.g. double start — swallowed
        }
    }

    /// @notice Sensor `idx` submits a device-signed reading in -5000..15000 milli-°C.
    function record(uint256 idxSeed, uint256 tempSeed) external {
        uint256 idx = bound(idxSeed, 0, 2);
        int256 temp = int256(bound(tempSeed, 0, 20_000)) - 5_000;
        address sensor = panel[idx];
        // read BEFORE the call: after it succeeds the flag is already set
        (uint256 readingIdx, bool alreadyBreached, ) = escrow.sensors(sensor);
        uint64 devTs = uint64(block.timestamp);
        bytes32 digest = sha256(abi.encode(sensor, temp, devTs, readingIdx));
        (bytes32 r, bytes32 s) = vm.signP256(devPrivs[idx], digest);
        if (uint256(s) > P256_N / 2) s = bytes32(P256_N - uint256(s));
        vm.prank(sensor);
        try escrow.recordTemperature(temp, devTs, r, s) {
            ghostReadings += 1;
            bool safe = temp >= escrow.MIN_TEMP_MILLIC() && temp <= escrow.MAX_TEMP_MILLIC();
            if (!safe && !alreadyBreached) {
                ghostBreachedSensors += 1;
            }
            ghostBreached = ghostBreachedSensors * 2 > 3;
        } catch {
            // not in progress — swallowed
        }
    }

    function endTrip() external {
        vm.prank(panel[0]);
        try escrow.endTrip() {
            if (!ghostBreached) {
                ghostSellerPaid += escrow.escrowAmount();
            }
            ghostSettlementCount += 1;
        } catch {
            // e.g. insufficient clean readings — swallowed
        }
    }

    /// @notice Permissionless timeout — anyone may call it past the deadline.
    function timeout() external {
        try escrow.timeoutRefund() {
            ghostSettlementCount += 1;
        } catch {
            // deadline not reached — swallowed
        }
    }

    /// @notice Advance time so deadline/timeout paths get exercised.
    function warpForward(uint256 secondsSeed) external {
        vm.warp(block.timestamp + bound(secondsSeed, 1, 2 days));
    }
}
