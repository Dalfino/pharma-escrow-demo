#!/usr/bin/env python3
"""Merkle evidence for cold-chain trips — the Python twin of contracts/EvidenceMerkle.sol.

Conventions (must match the contract exactly):
  leaf     = keccak256(bytes.concat(keccak256(abi.encode(sensor, celsiusMilli, takenAt, tag))))
  interior = keccak256(abi.encodePacked(min(a,b), max(a,b)))   # sorted pairs, OZ-style
"""

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from eth_abi import encode as abi_encode  # noqa: E402
from eth_utils import keccak  # noqa: E402


ZERO_TAG = "0x" + "00" * 32


def _leaf_bytes(sensor: str, celsius_milli: int, taken_at: int, tag: bytes) -> bytes:
    """Canonical leaf: keccak256(keccak256(abi.encode(...))) — double-hashed."""
    data = abi_encode(["address", "int32", "uint64", "bytes32"],
                      [sensor, celsius_milli, taken_at, tag])
    return bytes(keccak(bytes(keccak(data))))


def reading_leaf(sensor: str, celsius_milli: int, taken_at: int,
                 tag: str = ZERO_TAG) -> str:
    """Canonical leaf hash for one reading (mirrors EvidenceMerkle.readingLeaf)."""
    tb = bytes.fromhex(tag[2:] if tag.startswith("0x") else tag)
    return "0x" + _leaf_bytes(sensor, celsius_milli, taken_at, tb).hex()


def _hash_pair(a: bytes, b: bytes) -> bytes:
    lo, hi = (a, b) if a <= b else (b, a)
    return bytes(keccak(lo + hi))


def build_tree(readings: list[dict]) -> dict:
    """readings: [{sensor, celsiusMilli, takenAt, tag?}] — pads to a power of two
    with duplicates of the last reading (padding leaves are never disclosed).
    Returns {root, leaves, tree_levels, indices} where leaves are hex strings."""
    leaves = [
        _leaf_bytes(r["sensor"], int(r["celsiusMilli"]), int(r["takenAt"]),
                    bytes.fromhex((r.get("tag") or ZERO_TAG)[2:]))
        for r in readings
    ]
    size = 1
    while size < len(leaves):
        size *= 2
    padded = list(leaves) + [leaves[-1]] * (size - len(leaves))
    levels = [padded]
    while len(levels[-1]) > 1:
        cur = levels[-1]
        nxt = [_hash_pair(cur[i], cur[i + 1]) for i in range(0, len(cur), 2)]
        levels.append(nxt)
    root = levels[-1][0]

    def proof(index: int) -> list[str]:
        p, idx = [], index
        for level in levels[:-1]:
            p.append(("0x" + level[idx + 1 if idx % 2 == 0 else idx - 1].hex()))
            idx //= 2
        return p

    return {
        "root": "0x" + root.hex(),
        "leafCount": len(readings),
        "paddedSize": size,
        "leaves": ["0x" + l.hex() for l in leaves],
        "proof": proof,  # callable — kept internal-use
        "levels": len(levels) - 1,
    }


def disclosure(tree: dict, readings: list[dict], index: int) -> dict:
    """The x402-sellable artifact: one reading + its inclusion proof."""
    r = readings[index]
    tag = r.get("tag") or "0x" + "00" * 32
    return {
        "tripId": r.get("tripId"),
        "index": index,
        "sensor": r["sensor"],
        "celsiusMilli": int(r["celsiusMilli"]),
        "takenAt": int(r["takenAt"]),
        "tag": tag,
        "leaf": tree["leaves"][index],
        "proof": tree["proof"](index),
        "root": tree["root"],
        "committedTripSize": tree["leafCount"],
        "note": "verify on-chain: EvidenceMerkle.verifyReading(tripId, proof, leaf) "
                "or verifyReading(tripId, proof, sensor, celsiusMilli, takenAt, tag)",
    }
