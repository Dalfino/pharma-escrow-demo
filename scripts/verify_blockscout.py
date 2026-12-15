#!/usr/bin/env python3
"""Keyless source verification via Blockscout (fallback to Sourcify).

Sourcify's solc fetcher intermittently fails for some versions ("Failed
fetching solc v0.8.26 for platform bin") — when that happens, the same
standard-JSON compiler input goes to the Sepolia Blockscout instance, which
also verifies without any API key. Constructor arguments are ABI-encoded from
deploy/latest.json + deploy/testnet-keys.json so the deployed bytecode matches
bit-for-bit.

Usage: python3 scripts/verify_blockscout.py [--contract agentEscrow]
"""

import json
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from verify_sourcify import (  # noqa: E402 — shared source collector
    CONTRACT_IDENTIFIERS, SOLC_VERSION, collect_sources)

MANIFEST = json.loads((ROOT / "deploy" / "latest.json").read_text())
KEYSET = json.loads((ROOT / "deploy" / "testnet-keys.json").read_text())
API = "https://eth-sepolia.blockscout.com/api/v2"

# manifest field → (abi types, values) per contract; everything derives from
# the recorded deployment, nothing is guessed
def ctor_args(name: str) -> str:
    c = MANIFEST["contracts"]
    a = c[name]["address"]
    if name == "agentEscrow":
        return "0x"
    if name == "certificate":
        from eth_abi import encode
        return "0x" + encode(["string"], [c["certificate"].get("baseURI",
            "https://pharma-escrow-demo.example/cert/")]).hex()
    if name == "token":
        from eth_abi import encode
        return "0x" + encode(["string", "string", "uint8"],
                             ["Demo USDC (pharma-escrow demo)", "mUSDC", 6]).hex()
    if name == "tripVerifier":
        from eth_abi import encode
        return "0x" + encode(["address", "address"],
                             [c["agentEscrow"]["address"], c["escrow"]["address"]]).hex()
    if name == "escrow":
        from eth_abi import encode
        sensors = [KEYSET["accounts"][f"sensor{i}"]["address"] for i in (1, 2, 3)]
        devices = [[(sensor, bytes.fromhex(d["qxHex"]), bytes.fromhex(d["qyHex"]))
                    for sensor, d in zip(sensors, MANIFEST["devices"])]]
        return "0x" + encode(
            ["address", "address", "address[]",
             "(address,bytes32,bytes32)[]", "address", "uint256", "uint256"],
            [c["token"]["address"], KEYSET["accounts"]["seller"]["address"],
             sensors, devices, c["certificate"]["address"],
             MANIFEST["minReadings"], MANIFEST["maxTripDuration"]]).hex()
    raise SystemExit(f"no constructor recipe for {name}")


def verify_contract(name: str, only: str) -> bool:
    if only and name != only:
        return True
    entry = MANIFEST["contracts"][name]
    ident = CONTRACT_IDENTIFIERS[name]
    address = entry["address"]
    contract_name = ident.split(":")[1]
    body = {
        "compiler_version": "v" + SOLC_VERSION,
        "evm_version": "cancun",
        "license_type": "MIT",
        "name": contract_name,
        "optimization": True,
        "optimization_runs": 800,
        "constructor_args": ctor_args(name),
        "source_files": collect_sources(Path(ROOT) / ident.split(":")[0]),
        "is_yul": False,
        "libraries": [],
    }
    # Blockscout sits behind Cloudflare: a bare python-urllib fingerprint
    # gets a 403/1010 before the request reaches the API — send a browser UA
    req = urllib.request.Request(
        f"{API}/smart-contracts/{address}/verify-via-json",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json",
                 "User-Agent": "Mozilla/5.0 (X11; Linux x86_64; rv:132.0) "
                               "Gecko/20100101 Firefox/132.0",
                 "Accept": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=180) as r:
            res = json.loads(r.read())
    except urllib.error.HTTPError as e:
        print(f"  {name}: HTTP {e.code} — {e.read().decode()[:200]}")
        return False
    print(f"  {name}: submitted → {json.dumps(res)[:160]}")
    # Blockscout verifies synchronously in most cases; poll briefly otherwise
    for _ in range(20):
        time.sleep(3)
        try:
            with urllib.request.urlopen(f"{API}/smart-contracts/{address}", timeout=60) as r:
                sc = json.loads(r.read())
        except Exception:  # noqa: BLE001 — transient instance errors
            continue
        if sc.get("is_verified") or sc.get("is_fully_verified"):
            print(f"  {name}: VERIFIED on Blockscout → {sc.get('is_fully_verified')}")
            return True
    return False


def main() -> None:
    only = ""
    if len(sys.argv) > 2 and sys.argv[1] == "--contract":
        only = sys.argv[2]
    names = ["agentEscrow", "tripVerifier", "escrow", "certificate", "token"]
    ok = [verify_contract(n, only) for n in names]
    print(f"verification {'COMPLETE' if all(ok) else 'incomplete'} "
          f"({ok.count(True)}/{len(ok)})")
    sys.exit(0 if all(ok) else 1)


if __name__ == "__main__":
    main()
