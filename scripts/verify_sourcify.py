#!/usr/bin/env python3
"""Keyless source verification of the deployed stack via Sourcify v2.

Reads deploy/latest.json (creator tx hashes included since v0.6), builds a
standard-JSON compiler input that mirrors the Hardhat settings (solc 0.8.26,
optimizer 800, evmVersion cancun) with every imported source inlined — repo
contracts plus their OpenZeppelin imports from node_modules — and posts it to
sourcify.dev/server/v2/verify/{chainId}/{address}. No API key anywhere; the
creation-transaction hash lets Sourcify match the full init code including
constructor arguments.

Usage: python3 scripts/verify_sourcify.py [--contract agentEscrow]
"""

import json
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "deploy" / "latest.json"
API = "https://sourcify.dev/server/v2"

SOLC_VERSION = "0.8.26+commit.11a0adf5"  # hardhat.config pins 0.8.26 exactly
IMPORT_RE = re.compile(r'import\s+(?:"([^"]+)"|[^"]*from\s+"([^"]+)")\s*;')

CONTRACT_IDENTIFIERS = {
    "agentEscrow": "contracts/AgentEscrow.sol:AgentEscrow",
    "tripVerifier": "contracts/verifiers/ColdChainTripVerifier.sol:ColdChainTripVerifier",
    "escrow": "contracts/ColdChainEscrow.sol:ColdChainEscrow",
    "certificate": "contracts/ComplianceCertificate.sol:ComplianceCertificate",
    "token": "contracts/mocks/MockUSDC.sol:MockUSDC",
}


def collect_sources(entry: Path) -> "dict[str, str]":
    """All .sol files reachable from `entry`, keyed by their import path."""
    out: "dict[str, str]" = {}
    stack = [entry]
    while stack:
        f = stack.pop()
        key = str(f.relative_to(ROOT)) if ROOT in f.parents else str(f)
        if key in out:
            continue
        if not f.exists():
            raise SystemExit(f"missing source file: {f}")
        text = f.read_text()
        out[key] = text
        for m in IMPORT_RE.finditer(text):
            target = m.group(1) or m.group(2)
            if target.startswith("@"):
                stack.append(ROOT / "node_modules" / target)
            elif not Path(target).is_absolute():
                stack.append((f.parent / target).resolve())
    return out


def post(url: str, body: dict) -> dict:
    req = urllib.request.Request(url, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())


def get(url: str) -> dict:
    with urllib.request.urlopen(url, timeout=60) as r:
        return json.loads(r.read())


def verify_contract(name: str, entry: dict, only: str) -> bool:
    if only and name != only:
        return True
    ident = CONTRACT_IDENTIFIERS[name]
    address, creator = entry["address"], entry.get("creatorTx")
    if not creator:
        print(f"  {name}: skipped (no creatorTx in manifest)")
        return True
    body = {
        "stdJsonInput": {
            "language": "Solidity",
            "sources": {k: {"content": v} for k, v in collect_sources(ROOT / ident.split(":")[0]).items()},
            "settings": {
                "optimizer": {"enabled": True, "runs": 800},
                "evmVersion": "cancun",
                "outputSelection": {"*": {"*": ["evm.deployedCode", "metadata"]}},
            },
        },
        "compilerVersion": SOLC_VERSION,
        "contractIdentifier": ident,
        "creationTransactionHash": creator,
    }
    try:
        res = post(f"{API}/verify/{chain}/{address}", body)
    except urllib.error.HTTPError as e:
        detail = e.read().decode()[:300]
        print(f"  {name}: HTTP {e.code} — {detail}")
        return False
    if res.get("verificationId"):
        # Sourcify's queue can take minutes per contract — poll up to ~8 min
        for i in range(160):
            job = get(f"{API}/verify/{res['verificationId']}")
            status = job.get("status")
            if status in ("exact", "partial"):
                print(f"  {name}: verified ({status}) → {address}")
                return True
            if status in ("failed", "invalid"):
                print(f"  {name}: verification failed — {json.dumps(job.get('error') or job)[:300]}")
                return False
            time.sleep(3)
            if i % 20 == 19:
                print(f"  {name}: still in the verification queue…")
        print(f"  {name}: timed out polling the verification job — rerun scripts/verify_sourcify.py later")
        return False
    # already verified / other statuses
    status = res.get("status") or res.get("error")
    print(f"  {name}: {status} → {address}")
    return status in ("exact", "partial", "already_verified")


def main() -> None:
    only = ""
    if "--contract" in sys.argv:
        only = sys.argv[sys.argv.index("--contract") + 1]
    m = json.loads(MANIFEST.read_text())
    global chain
    chain = m["chainId"]
    print(f"Sourcify verify on chain {chain} (network {m['network']}):")
    ok = all(verify_contract(n, c, only) for n, c in m["contracts"].items()
             if n in CONTRACT_IDENTIFIERS)
    if not ok:
        raise SystemExit("verification incomplete")


if __name__ == "__main__":
    main()
