// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {AgentEscrow} from "../contracts/AgentEscrow.sol";
import {AgentEscrowBase} from "./AgentEscrowBase.t.sol";

/// @title Stress — reliability under volume and interleaving
/// @notice Reliability is not the happy path; it is 50 mandates, two settlement
///         modes interleaved, one wallet churning the same nonce space, and
///         ten independent buyers racing — with the escrow's collateral always
///         reconciling exactly to what is still open.
contract StressTest is AgentEscrowBase {
    function test_Stress_50Mandates_InterleavedSettlement() public {
        uint256 N = 50;
        bytes32[] memory ids = new bytes32[](N);

        // phase 1: open + fund 50 reveal mandates (1,000 mUSDC each)
        for (uint256 i = 0; i < N; i++) {
            ids[i] = _openAndFund(_revealMandate(i + 1));
        }
        assertEq(usdc.balanceOf(address(escrow)), N * AMOUNT, "all collateral held");
        assertEq(escrow.held(address(usdc)), N * AMOUNT);

        // phase 2: settle the even half by reveal (preimage presented)
        for (uint256 i = 0; i < N; i += 2) {
            vm.prank(seller);
            escrow.releaseWithPreimage(ids[i], abi.encodePacked(PREIMAGE));
        }
        assertEq(escrow.held(address(usdc)), (N / 2) * AMOUNT);
        assertEq(escrow.releasedCount(), N / 2);

        // phase 3: expire-refund the odd half, permissionlessly, by a stranger
        vm.warp(block.timestamp + EXPIRY + 1);
        for (uint256 i = 1; i < N; i += 2) {
            vm.prank(makeAddr("refunder"));
            escrow.expireRefund(ids[i]);
        }
        assertEq(escrow.held(address(usdc)), 0, "escrow reconciles to zero");
        assertEq(escrow.refundedCount(), N / 2);
        assertEq(usdc.balanceOf(seller), (N / 2) * AMOUNT, "seller paid exactly");
        assertEq(usdc.balanceOf(buyer), BUYER_SUPPLY - (N / 2) * AMOUNT,
            "buyer refunded exactly");
    }

    function test_Stress_ChurnSameBuyerOpenFundSettleLoop() public {
        // tight open→fund→settle cycles on one nonce space: nothing may leak,
        // nothing may stick
        for (uint256 i = 0; i < 30; i++) {
            bytes32 id = _openAndFund(_revealMandate(i + 100));
            assertEq(escrow.held(address(usdc)), AMOUNT, "exactly one mandate's escrow");
            vm.prank(seller);
            escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE));
            assertEq(escrow.held(address(usdc)), 0, "escrow empty after each settle");
        }
        assertEq(escrow.releasedCount(), 30);
        assertEq(usdc.balanceOf(buyer), BUYER_SUPPLY - 30 * AMOUNT);
    }

    function test_Stress_TenBuyersRaceFiveMandatesEach() public {
        uint256 BUYERS = 10;
        uint256 PER = 5;
        bytes32[] memory ids = new bytes32[](BUYERS * PER); // captured at funding time:
        // the id hashes expiry, so re-deriving mandates after a warp would drift

        for (uint256 b = 0; b < BUYERS; b++) {
            uint256 pk = 0xB0 + b;
            address b_ = vm.addr(pk);
            usdc.mint(b_, BUYER_SUPPLY);
            for (uint256 j = 0; j < PER; j++) {
                AgentEscrow.Mandate memory m = _revealMandate(b * 1000 + j + 7);
                m.buyer = b_;
                bytes32 id = escrow.mandateId(m);
                ids[b * PER + j] = id;
                (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, id);
                escrow.open(m, abi.encodePacked(r, s, v));
                vm.startPrank(b_);
                usdc.approve(address(escrow), m.amount);
                escrow.fund(id);
                vm.stopPrank();
            }
        }
        assertEq(escrow.held(address(usdc)), BUYERS * PER * AMOUNT,
            "ten independent buyers' collateral all held");

        // every buyer's first mandate settles by reveal, every other one expires
        for (uint256 b = 0; b < BUYERS; b++) {
            vm.prank(seller);
            escrow.releaseWithPreimage(ids[b * PER], abi.encodePacked(PREIMAGE));
        }
        assertEq(escrow.releasedCount(), BUYERS, "release loop localized");
        vm.warp(block.timestamp + EXPIRY + 1);
        for (uint256 idx = 0; idx < BUYERS * PER; idx++) {
            if (idx % PER == 0) continue; // already released
            vm.prank(makeAddr("refunder"));
            escrow.expireRefund(ids[idx]);
        }
        assertEq(escrow.held(address(usdc)), 0, "full reconciliation after the race");
        assertEq(escrow.releasedCount(), BUYERS);
        assertEq(escrow.refundedCount(), BUYERS * (PER - 1));
    }

    function test_Stress_GasPerMandateStaysBounded() public {
        // open+fund+settle a mandate and pin the gas: a volume leak (growing
        // storage scans, unbounded loops) would blow past this bound
        vm.prank(seller);
        uint256 g0 = gasleft();
        bytes32 id = _openAndFund(_revealMandate(5001));
        vm.prank(seller);
        escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE));
        uint256 used = g0 - gasleft();
        assertLt(used, 1_200_000, "open+fund+settle must stay under 1.2M gas");
    }
}
