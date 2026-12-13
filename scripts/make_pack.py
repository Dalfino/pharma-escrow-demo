#!/usr/bin/env python3
"""Build an ML-DSA-44-signed evidence pack for a trip.

The on-chain contract stores only a keccak commitment (the `evidenceHash` chain).
This script reconstructs the full reading log from chain events, reproduces the
commitment off-chain, and signs the canonical pack with ML-DSA-44 (FIPS 204,
post-quantum) using OpenSSL 3.5+. The result is a tamper-evident, quantum-attacker-
resistant evidence pack whose commitment the compliance certificate also pins.

Outputs (evidence_pqc/):
  pack.json          the evidence pack (readings, commitment, verdict)
  pack.sig           ML-DSA-44 pure-mode signature over canonical pack bytes (base64)
  ml-dsa-44.sk.pem   signing key (LOCAL ONLY — gitignored)
  ml-dsa-44.pk.pem   public key (committed — verifiers need it)

Usage: python3 scripts/make_pack.py [--rpc http://127.0.0.1:8545]
"""

import argparse
import base64
import json
import subprocess
from pathlib import Path

from web3 import Web3

from evidence_chain import reconstruct as reconstruct_chain

ROOT = Path(__file__).resolve().parent.parent
PQC_DIR = ROOT / "evidence_pqc"
SK = PQC_DIR / "ml-dsa-44.sk.pem"
PK = PQC_DIR / "ml-dsa-44.pk.pem"
MANIFEST_PATH = ROOT / "deploy" / "latest.json"


def ensure_keypair() -> None:
    PQC_DIR.mkdir(exist_ok=True)
    if not SK.exists():
        subprocess.run(
            ["openssl", "genpkey", "-algorithm", "ML-DSA-44", "-out", str(SK)],
            check=True, capture_output=True,
        )
        print(f"generated ML-DSA-44 signing key: {SK.name}")
    if not PK.exists():
        subprocess.run(
            ["openssl", "pkey", "-in", str(SK), "-pubout", "-out", str(PK)],
            check=True, capture_output=True,
        )
        print(f"derived public key: {PK.name}")


def canonical_bytes(obj) -> bytes:
    """Canonical JSON: sorted keys, no whitespace — exactly what gets signed."""
    return json.dumps(obj, sort_keys=True, separators=(",", ":")).encode()


def sign(data: bytes) -> str:
    tmp_bin = PQC_DIR / "pack.canonical.bin"
    tmp_sig = PQC_DIR / "pack.sig.raw"
    tmp_bin.write_bytes(data)
    subprocess.run(
        ["openssl", "pkeyutl", "-sign", "-inkey", str(SK), "-rawin",
         "-in", str(tmp_bin), "-out", str(tmp_sig)],
        check=True, capture_output=True,
    )
    return base64.b64encode(tmp_sig.read_bytes()).decode()


def get_reading_logs(escrow):
    event = escrow.events.TemperatureRecorded
    try:
        return event.get_logs(from_block=0)     # web3.py v7
    except TypeError:
        return event.get_logs(fromBlock=0)      # web3.py v6


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc", default="http://127.0.0.1:8545")
    args = ap.parse_args()

    manifest = json.loads(MANIFEST_PATH.read_text())
    escrow_info = manifest["contracts"]["escrow"]
    w3 = Web3(Web3.HTTPProvider(args.rpc))
    assert w3.is_connected(), f"no node at {args.rpc}"
    escrow = w3.eth.contract(address=escrow_info["address"], abi=escrow_info["abi"])

    on_chain_commitment = escrow.functions.evidenceHash().call()
    if escrow.functions.readingsRecorded().call() == 0:
        raise SystemExit("No readings on-chain yet — run the trip simulation first.")

    # --- reconstruct the reading log + hash chain exactly as the contract did ---
    readings = []
    for ev in get_reading_logs(escrow):
        sensor = ev.args.sensor
        temp = int(ev.args.tempMilliC)
        ts = w3.eth.get_block(ev["blockNumber"]).timestamp
        readings.append({"sensor": sensor, "tempMilliC": temp, "timestamp": ts})
    chain = reconstruct_chain(readings)

    if chain != on_chain_commitment:
        raise SystemExit(
            f"COMMITMENT MISMATCH: reconstructed {chain.hex()} != "
            f"on-chain {on_chain_commitment.hex()} — pack not created."
        )

    # --- verdict ---
    state = escrow.functions.state().call()
    verdict = {0: "not-started", 1: "in-progress", 2: "completed"}[state]
    if state == 2:
        verdict = (
            "timed-out-refund" if escrow.functions.timedOut().call()
            else ("majority-breach-refund" if escrow.functions.majorityBreached().call()
                  else "released-with-certificate")
        )

    pack = {
        "schema": "escrow-evidence-pack/1",
        "network": manifest["network"],
        "chainId": manifest["chainId"],
        "escrow": escrow_info["address"],
        "escrowCommitment": on_chain_commitment.hex(),
        "verdict": verdict,
        "readings": readings,
    }

    ensure_keypair()
    sig = sign(canonical_bytes(pack))

    (PQC_DIR / "pack.json").write_text(json.dumps(pack, indent=2))
    (PQC_DIR / "pack.sig").write_text(sig)
    (PQC_DIR / "pack.canonical.bin").unlink(missing_ok=True)
    (PQC_DIR / "pack.sig.raw").unlink(missing_ok=True)

    print(f"pack written: evidence_pqc/pack.json ({len(readings)} readings, verdict: {verdict})")
    print(f"commitment verified against chain: {on_chain_commitment.hex()}")
    print(f"ML-DSA-44 signature: evidence_pqc/pack.sig")
    print(f"pack sha256: {__import__('hashlib').sha256(canonical_bytes(pack)).hexdigest()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
