"""Shared hash-chain logic for the ML-DSA evidence pack (make_pack.py / verify_pack.py).

Reproduces the on-chain commitment byte-for-byte:
    evidenceHash = keccak256(abi.encode(prev, sensor, tempMilliC, block.timestamp))

Note: Web3.solidity_keccak encodes int256 differently from Solidity's abi.encode
for negative values in this web3 version, so we encode manually — verified against
the live chain (all readings, final commitment exact match).
"""

from eth_utils import keccak


def chain_step(prev: bytes, sensor: str, temp_milli_c: int, timestamp: int) -> bytes:
    """One hash-chain step, identical to the contract's keccak256(abi.encode(...))."""
    addr32 = bytes(12) + bytes.fromhex(sensor[2:].lower())
    return keccak(
        prev
        + addr32
        + temp_milli_c.to_bytes(32, "big", signed=True)
        + timestamp.to_bytes(32, "big")
    )


def reconstruct(readings) -> bytes:
    """Full chain over the pack's readings; genesis = bytes32(0)."""
    chain = b"\x00" * 32
    for r in readings:
        chain = chain_step(chain, r["sensor"], int(r["tempMilliC"]), int(r["timestamp"]))
    return chain
