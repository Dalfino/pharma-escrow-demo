#!/usr/bin/env python3
"""Firmware cross-check: the ESP32 digest path must equal the contract's.

Compiles firmware/host_tests/digest_selftest.c (plain C, OpenSSL) and compares
every vector against the same computation done with eth_abi + hashlib — the
exact reference the contract itself uses (ColdChainEscrow.recordTemperature):

    sha256(abi.encode(sensor, tempMilliC, deviceTimestamp, readingIndex))

Also verifies the firmware's low-s normalization against Python's own
(s > N/2 => N - s) on a forced-high-s and a passthrough vector.

Exit 0 iff every digest and every signature byte matches.
"""

import hashlib
import subprocess
import sys
import tempfile
from pathlib import Path

from eth_abi import encode as abi_encode

ROOT = Path(__file__).resolve().parent.parent
SELFTEST = ROOT / "firmware" / "host_tests" / "digest_selftest.c"
P256_N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551


def py_digest(sensor: str, temp_milli_c: int, ts: int, index: int) -> str:
    digest = hashlib.sha256(
        abi_encode(["address", "int256", "uint64", "uint256"],
                   [bytes.fromhex(sensor[2:]), temp_milli_c, ts, index])
    ).digest()
    return digest.hex()


def py_low_s(sig64: bytes) -> bytes:
    s = int.from_bytes(sig64[32:64], "big")
    if s > P256_N // 2:
        s = P256_N - s
    return sig64[:32] + s.to_bytes(32, "big")


def main() -> int:
    binary = Path(tempfile.gettempdir()) / "digest_selftest"
    subprocess.run(["gcc", str(SELFTEST), "-O2", "-Wall", "-lcrypto",
                    "-o", str(binary)], check=True)
    out = subprocess.run([str(binary)], check=True, capture_output=True,
                         text=True).stdout.strip().splitlines()

    sensors = {
        "v0": "0x534b09144891E31E2F5dC0993430bE9930B99Db7",
        "v1": "0x81dfbBaa63C26E486d0DE58fC055A6785e096A74",
        "v2": "0xD695854a6fb5Ed5629b437CA3956e8fE52B6Bf6e",
    }
    vectors = {
        "v0": (4300, 1_765_700_000, 12),
        "v1": (-1500, 0, 0),  # negative temp: int256 two's complement path
        "v2": (0, 2**64 - 1, 2**64 - 1),  # extreme timestamp + index
    }
    fail = 0
    for line in out:
        name, rest = line.split(" ", 1)
        fields = dict(f.split("=", 1) for f in rest.split(" "))
        if name in vectors:
            temp, ts, index = vectors[name]
            want = py_digest(sensors[name], temp, ts, index)
            ok = fields["digest"] == want
            fail += not ok
            print(f"  {name}: digest {'MATCH' if ok else 'MISMATCH'} "
                  f"(temp={temp}, ts={ts}, index={index})")
        elif name in ("low_s", "passthrough"):
            if name == "low_s":
                sig_in = bytes(32) + bytes.fromhex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc63254c")  # s = N - 5 (> N/2)
            else:
                sig_in = bytes(32) + bytes.fromhex("01".rjust(64, "0"))  # s = 1
            want = py_low_s(sig_in).hex()
            ok = fields.get("sig") == want
            fail += not ok
            print(f"  {name}: low-s normalization {'MATCH' if ok else 'MISMATCH'}")
    if fail:
        raise SystemExit(f"firmware cross-check FAILED ({fail} mismatch)")
    print("firmware digest path == contract digest path (all vectors match)")


if __name__ == "__main__":
    main()
