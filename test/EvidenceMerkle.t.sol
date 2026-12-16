// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {EvidenceMerkle} from "../contracts/EvidenceMerkle.sol";

/// @title EvidenceMerkle — selective disclosure over committed trip evidence
/// @notice The seller commits one root per trip; individual readings are
///         disclosed later with inclusion proofs. Pinned here: canonical leaf
///         form, double-hash leaves, one-commit-per-trip, tamper/forgery
///         rejection, cross-trip isolation, and on-chain composability (a
///         payout contract gating money on a disclosed reading).
contract EvidenceMerkleTest is Test {
    EvidenceMerkle internal ev;

    address internal sensor1 = makeAddr("sensor-1");
    address internal sensor2 = makeAddr("sensor-2");
    bytes32 internal tripA = keccak256("trip-A-shanghai-lyon");
    bytes32 internal tripB = keccak256("trip-B-rotterdam-warsaw");

    function setUp() public {
        vm.warp(1_000_000);
        ev = new EvidenceMerkle();
    }

    // ---- minimal sorted-pair tree builder (matches OZ MerkleProof) ----
    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b))
                     : keccak256(abi.encodePacked(b, a));
    }

    function _leaf(address sensor, int32 milli, uint64 at) internal view returns (bytes32) {
        return ev.readingLeaf(sensor, milli, at, bytes32(0));
    }

    /// @dev 4-leaf tree, returns (root, dynamic proofs per index).
    function _tree(bytes32[4] memory leaves)
        internal pure returns (bytes32 root, bytes32[][] memory proofs)
    {
        proofs = new bytes32[][](4);
        bytes32 l01 = _hashPair(leaves[0], leaves[1]);
        bytes32 l23 = _hashPair(leaves[2], leaves[3]);
        root = _hashPair(l01, l23);
        proofs[0] = new bytes32[](2); proofs[0][0] = leaves[1]; proofs[0][1] = l23;
        proofs[1] = new bytes32[](2); proofs[1][0] = leaves[0]; proofs[1][1] = l23;
        proofs[2] = new bytes32[](2); proofs[2][0] = leaves[3]; proofs[2][1] = l01;
        proofs[3] = new bytes32[](2); proofs[3][0] = leaves[2]; proofs[3][1] = l01;
    }

    function test_CommitAndDiscloseOneReading() public {
        bytes32[4] memory leaves;
        leaves[0] = _leaf(sensor1, 4100, 1_000_100); // 4.1 °C
        leaves[1] = _leaf(sensor1, 4300, 1_000_200);
        leaves[2] = _leaf(sensor2, 4200, 1_000_300);
        leaves[3] = _leaf(sensor2, 8300, 1_000_400); // the excursion, hidden
        (bytes32 root, bytes32[][] memory proofs) = _tree(leaves);

        vm.prank(makeAddr("seller-agent"));
        ev.commit(tripA, root, 4);
        assertEq(ev.roots(tripA), root);
        assertEq(ev.leafCounts(tripA), 4);
        assertEq(ev.tripsCommitted(), 1);

        // later: disclose ONLY reading #0 — 4.1 °C at 1,000,100
        assertTrue(ev.verifyReading(tripA, proofs[0], leaves[0]),
            "disclosed reading verifies against the committed root");
        assertTrue(ev.verifyReading(tripA, proofs[0], sensor1, 4100, 1_000_100, bytes32(0)),
            "raw-reading convenience form matches the canonical leaf");
    }

    function test_ForgedTemperatureFails() public {
        bytes32[4] memory leaves;
        leaves[0] = _leaf(sensor1, 4100, 1_000_100);
        leaves[1] = _leaf(sensor1, 4300, 1_000_200);
        leaves[2] = _leaf(sensor2, 4200, 1_000_300);
        leaves[3] = _leaf(sensor2, 4400, 1_000_400);
        (bytes32 root, bytes32[][] memory proofs) = _tree(leaves);
        ev.commit(tripA, root, 4);

        // forger claims the excursion reading existed: same sensor/time, 8.3 °C
        bytes32 fake = ev.readingLeaf(sensor1, 8300, 1_000_100, bytes32(0));
        assertFalse(ev.verifyReading(tripA, proofs[0], fake),
            "a reading that was never recorded cannot be proven");
    }

    function test_TamperedProofPathFails() public {
        bytes32[4] memory leaves;
        leaves[0] = _leaf(sensor1, 4100, 1_000_100);
        leaves[1] = _leaf(sensor1, 4300, 1_000_200);
        leaves[2] = _leaf(sensor2, 4200, 1_000_300);
        leaves[3] = _leaf(sensor2, 4400, 1_000_400);
        (bytes32 root, bytes32[][] memory proofs) = _tree(leaves);
        ev.commit(tripA, root, 4);

        bytes32[] memory bad = new bytes32[](2); bad[0] = proofs[0][0]; bad[1] = proofs[0][1];
        bad[1] = keccak256("junk"); // corrupted sibling
        assertFalse(ev.verifyReading(tripA, bad, leaves[0]));
    }

    function test_CrossTripIsolation() public {
        bytes32[4] memory la;
        la[0] = _leaf(sensor1, 4100, 1_000_100);
        la[1] = _leaf(sensor1, 4300, 1_000_200);
        la[2] = _leaf(sensor2, 4200, 1_000_300);
        la[3] = _leaf(sensor2, 4400, 1_000_400);
        (bytes32 rootA, bytes32[][] memory pa) = _tree(la);
        ev.commit(tripA, rootA, 4);

        bytes32[4] memory lb;
        lb[0] = _leaf(sensor1, 2000, 1_100_000);
        lb[1] = _leaf(sensor1, 2100, 1_100_100);
        lb[2] = _leaf(sensor2, 2200, 1_100_200);
        lb[3] = _leaf(sensor2, 2300, 1_100_300);
        (bytes32 rootB,) = _tree(lb);
        ev.commit(tripB, rootB, 4);

        // trip A's proof does not validate against trip B's root, and vice versa
        assertFalse(ev.verifyReading(tripB, pa[0], la[0]),
            "proofs must be trip-scoped");
        assertTrue(ev.verifyReading(tripA, pa[0], la[0]));
    }

    function test_ReCommitReverts() public {
        bytes32 root = keccak256("root");
        vm.prank(makeAddr("seller-a"));
        ev.commit(tripA, root, 2);
        vm.expectRevert(abi.encodeWithSelector(EvidenceMerkle.RootAlreadyCommitted.selector, tripA));
        ev.commit(tripA, keccak256("second-guess-root"), 2); // root shopping blocked
    }

    function test_UncommittedTripAndEmptyRoot() public {
        bytes32[] memory noProof = new bytes32[](0);
        assertFalse(ev.verifyReading(tripA, noProof, keccak256("x")),
            "uncommitted trips verify nothing");
        vm.expectRevert(EvidenceMerkle.EmptyRoot.selector);
        ev.commit(tripA, bytes32(0), 0);
    }

    /// @notice THE composability payoff: another contract gates a payout on a
    ///         disclosed reading — no trust in the discloser, only in the root.
    function test_InsuranceGatePaysOnDisclosedExcursion() public {
        bytes32[4] memory leaves;
        leaves[0] = _leaf(sensor1, 4100, 1_000_100);
        leaves[1] = _leaf(sensor1, 4300, 1_000_200);
        leaves[2] = _leaf(sensor2, 4200, 1_000_300);
        leaves[3] = _leaf(sensor2, 8300, 1_000_400); // excursion, committed but hidden
        (bytes32 root, bytes32[][] memory proofs) = _tree(leaves);
        ev.commit(tripA, root, 4);

        ExcursionInsuranceGate gate = new ExcursionInsuranceGate(ev, tripA);
        // in-range reading with a valid proof: never unlocks the gate
        assertFalse(gate.claimable(sensor2, 4200, 1_000_300, bytes32(0), proofs[2]),
            "an in-range disclosed reading does not pay");
        // the REAL excursion, disclosed with its proof: gate pays on-chain
        assertTrue(gate.claimable(sensor2, 8300, 1_000_400, bytes32(0), proofs[3]),
            "a valid disclosed excursion unlocks the payout on-chain");
        // a FORGED excursion (same sensor/time, hotter value): re-derived leaf
        // differs, inclusion fails — the gate pays nothing
        assertFalse(gate.claimable(sensor2, 9000, 1_000_400, bytes32(0), proofs[3]),
            "forged field-sets fail on-chain inclusion");
        // the forged claim fails even with an uncommitted trip id
        // a gate pointed at an UNCOMMITTED trip: no root exists, nothing pays
        ExcursionInsuranceGate gate2 = new ExcursionInsuranceGate(ev, tripB);
        assertFalse(gate2.claimable(sensor2, 8300, 1_000_400, bytes32(0), proofs[3]),
            "no committed root for this trip, so no payout path exists");
    }


    function testFuzz_AnyReadingFromRandomSetProves(uint8 n) public {
        n = uint8(bound(n, 4, 8));
        bytes32[] memory leaves = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 raw = bound(i * 7717 + 11, 0, 11_999);
            int32 milli = int32(int256(raw)) - 3000; // −3.0 °C … +8.999 °C
            leaves[i] = _leaf(i % 2 == 0 ? sensor1 : sensor2, milli,
                uint64(1_000_000 + i));
        }
        // build a balanced sorted-pair tree over n leaves (pad to power of two
        // with duplicates of the last leaf — padding leaves are never proven)
        uint256 size = 1;
        while (size < n) size *= 2;
        bytes32[] memory padded = new bytes32[](size);
        for (uint256 i = 0; i < size; i++) {
            padded[i] = leaves[i < n ? i : n - 1];
        }
        // level-up
        bytes32[] memory level = padded;
        bytes32[][] memory layers = new bytes32[][](8); // ≤8 levels for ≤256 leaves
        uint256 levels = 0;
        while (level.length > 1) {
            layers[levels++] = level;
            bytes32[] memory next = new bytes32[](level.length / 2);
            for (uint256 i = 0; i < next.length; i++) {
                next[i] = _hashPair(level[2 * i], level[2 * i + 1]);
            }
            level = next;
        }
        vm.prank(makeAddr("seller"));
        ev.commit(tripA, level[0], n);

        for (uint256 i = 0; i < n; i++) {
            // reconstruct the proof for leaf i by walking the layers
            bytes32[] memory proof = new bytes32[](levels);
            uint256 idx = i;
            for (uint256 l = 0; l < levels; l++) {
                bytes32[] memory cur = layers[l];
                proof[l] = cur[idx % 2 == 0 ? idx + 1 : idx - 1];
                idx /= 2;
            }
            assertTrue(ev.verifyReading(tripA, proof, leaves[i]),
                "every genuine reading must be provable, any trip size");
        }
    }
}

/// @dev A consumer that pays ONLY if a disclosed reading proves an excursion —
///      the pattern insurers/rebuyers would run against committed trips. It
///      re-derives the canonical leaf from the CLAIMED fields and asks the
///      registry for on-chain inclusion: the discloser supplies fields and
///      proof, the chain supplies the truth.
contract ExcursionInsuranceGate {
    EvidenceMerkle public immutable evidence;
    bytes32 public immutable tripId;
    int32 public constant BREACH_MILLI = 8000; // >= 8.0 °C is a breach

    constructor(EvidenceMerkle e, bytes32 trip) {
        evidence = e;
        tripId = trip;
    }

    /// @return true iff the claimed reading is (a) a breach by value and
    ///         (b) provably part of the committed trip evidence.
    function claimable(
        address sensor, int32 milli, uint64 takenAt, bytes32 tag,
        bytes32[] calldata proof
    ) external view returns (bool) {
        if (milli < BREACH_MILLI) return false; // not a breach even if proven
        bytes32 leaf = evidence.readingLeaf(sensor, milli, takenAt, tag);
        return evidence.verifyReading(tripId, proof, leaf);
    }
}
