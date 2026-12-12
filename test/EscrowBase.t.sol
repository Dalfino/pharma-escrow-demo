// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ColdChainEscrow} from "../contracts/ColdChainEscrow.sol";
import {ComplianceCertificate} from "../contracts/ComplianceCertificate.sol";
import {MockUSDC} from "../contracts/mocks/MockUSDC.sol";

/// @dev Shared fixtures for all ColdChainEscrow tests.
abstract contract EscrowBase is Test {
    MockUSDC internal usdc;
    ComplianceCertificate internal cert;
    ColdChainEscrow internal escrow;

    address internal buyer = makeAddr("buyer");
    address internal seller = makeAddr("seller");
    address internal oracle = makeAddr("oracle");

    uint256 internal constant MIN_READINGS = 10;
    uint256 internal constant MAX_DURATION = 7 days;
    uint256 internal constant TRIP_AMOUNT = 1_000e6; // 1,000 USDC
    uint256 internal constant DURATION = 1 hours;
    int256 internal constant DEGREE = 1_000; // 1 °C in milli-degrees

    function setUp() public virtual {
        usdc = new MockUSDC("Mock USDC", "USDC", 6);
        vm.prank(buyer);
        escrow = new ColdChainEscrow(usdc, seller, oracle, address(0), MIN_READINGS, MAX_DURATION);
        usdc.mint(buyer, 1_000_000e6);
    }

    /// @dev Deploy with certificate wired up: escrow references cert, cert minter = escrow.
    function setUpWithCertificate() internal {
        cert = new ComplianceCertificate("https://example.com/cert/");
        vm.prank(buyer);
        escrow = new ColdChainEscrow(usdc, seller, oracle, address(cert), MIN_READINGS, MAX_DURATION);
        cert.setMinter(address(escrow));
    }

    /// @dev Approve + fund + start a trip from the buyer.
    function _startTrip(uint256 amount, uint256 duration) internal {
        vm.prank(buyer);
        usdc.approve(address(escrow), amount);
        vm.prank(buyer);
        escrow.startTrip(amount, duration);
    }

    /// @dev Record `n` in-band readings around 4 °C.
    function _recordSafeReadings(uint256 n) internal {
        for (uint256 i = 0; i < n; i++) {
            vm.prank(oracle);
            escrow.recordTemperature(4 * DEGREE);
        }
    }
}
