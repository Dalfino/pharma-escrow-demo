// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ColdChainEscrow} from "../../contracts/ColdChainEscrow.sol";
import {MockUSDC} from "../../contracts/mocks/MockUSDC.sol";

/// @dev Actor-based handler for the invariant suite (v0.3: 3-sensor panel).
///      Every action is bounded and reverts are swallowed (the invariants assert
///      state properties afterwards, not per-call success). After a trip completes,
///      `rollover()` deploys a fresh escrow so the fuzzer exercises multiple
///      settlement cycles.
contract EscrowHandler is Test {
    MockUSDC public token;
    ColdChainEscrow public escrow;

    address public buyer;
    address public seller;
    address[3] public panel;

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
        token = new MockUSDC("Invariant USDC", "INVUSDC", 6);
        token.mint(buyer, SUPPLY);
        _deployEscrow();
    }

    function _deployEscrow() internal {
        address[] memory p = new address[](3);
        p[0] = panel[0];
        p[1] = panel[1];
        p[2] = panel[2];
        vm.prank(buyer);
        escrow = new ColdChainEscrow(token, seller, p, address(0), MIN_READINGS, MAX_DURATION);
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

    /// @notice Sensor `idx` submits a reading in -5000..15000 milli-°C.
    function record(uint256 idxSeed, uint256 tempSeed) external {
        uint256 idx = bound(idxSeed, 0, 2);
        int256 temp = int256(bound(tempSeed, 0, 20_000)) - 5_000;
        // read BEFORE the call: after it succeeds the flag is already set
        (, bool alreadyBreached,) = escrow.sensors(panel[idx]);
        vm.prank(panel[idx]);
        try escrow.recordTemperature(temp) {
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
            // e.g. insufficient readings — swallowed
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
