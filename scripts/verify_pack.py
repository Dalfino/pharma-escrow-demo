#!/usr/bin/env python3
"""Verify an ML-DSA-44-signed evidence pack against the on-chain commitment.

Checks, in order:
  1. ML-DSA-44 (FIPS 204) signature over the canonical pack bytes (OpenSSL 3.5+).
  2. Reconstructed keccak hash chain over the pack's readings equals the pack's
     stated `escrowCommitment`.
  3. That commitment equals the CURRENT on-chain `evidenceHash` (live RPC).

Usage: python3 scripts/verify_pack.py [--rpc http://127.0.0.1:8545] [--pack evidence_pqc/pack.json]
Exit 0 = pack authentic; nonzero = tampered / stale / broken.
"""

import argparse
import base64
import hashlib
import json
import subprocess
import tempfile
from pathlib import Path

from evidence_chain import reconstruct as reconstruct_chain

ROOT = Path(__file__).resolve().parent.parent
PQC_DIR = ROOT / "evidence_pqc"
PK = PQC_DIR / "ml-dsa-44.pk.pem"
MANIFEST_PATH = ROOT / "deploy" / "latest.json"


def canonical_bytes(obj) -> bytes:
    return json.dumps(obj, sort_keys=True, separators=(",", ":")).encode()


def verify_signature(data: bytes, sig_b64: str) -> bool:
    with tempfile.TemporaryDirectory() as td:
        bin_path = Path(td) / "pack.bin"
        sig_path = Path(td) / "pack.sig"
        bin_path.write_bytes(data)
        sig_path.write_bytes(base64.b64decode(sig_b64))
        p = subprocess.run(
            ["openssl", "pkeyutl", "-verify", "-pubin", "-inkey", str(PK),
             "-rawin", "-in", str(bin_path), "-sigfile", str(sig_path)],
            capture_output=True, text=True,
        )
        return p.returncode == 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc", default="http://127.0.0.1:8545")
    ap.add_argument("--pack", default=str(PQC_DIR / "pack.json"))
    ap.add_argument("--skip-rpc", action="store_true",
                    help="verify signature + internal chain only (no node needed)")
    args = ap.parse_args()

    pack = json.loads(Path(args.pack).read_text())
    data = canonical_bytes(pack)

    # 1. post-quantum signature
    if not verify_signature(data, pack.get("sig", Path(PQC_DIR / "pack.sig").read_text())):
        print("FAIL: ML-DSA-44 signature invalid — pack was tampered with or key mismatch")
        return 1
    print(f"OK  ML-DSA-44 signature valid (pack sha256: {hashlib.sha256(data).hexdigest()})")

    # 2. internal chain reconstruction
    rebuilt = reconstruct_chain(pack["readings"]).hex()
    if rebuilt != pack["escrowCommitment"].removeprefix("0x"):
        print(f"FAIL: chain mismatch — rebuilt {rebuilt} != pack {pack['escrowCommitment']}")
        return 1
    print(f"OK  hash chain over {len(pack['readings'])} readings reproduces commitment "
          f"{pack['escrowCommitment']}")

    # 3. live on-chain comparison
    if not args.skip_rpc:
        from web3 import Web3
        manifest = json.loads(MANIFEST_PATH.read_text())
        escrow_info = manifest["contracts"]["escrow"]
        w3 = Web3(Web3.HTTPProvider(args.rpc))
        assert w3.is_connected(), f"no node at {args.rpc}"
        escrow = w3.eth.contract(address=escrow_info["address"], abi=escrow_info["abi"])
        on_chain = escrow.functions.evidenceHash().call().hex()
        if on_chain != pack["escrowCommitment"].removeprefix("0x"):
            print(f"FAIL: pack is stale — on-chain commitment is now {on_chain}")
            return 1
        print("OK  commitment matches current on-chain `evidenceHash`")

    print(f"VERDICT: {pack['verdict']} — evidence pack authentic (ML-DSA-44, FIPS 204)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
