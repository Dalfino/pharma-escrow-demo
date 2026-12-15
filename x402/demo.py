#!/usr/bin/env python3
"""x402 demo client — an autonomous buyer agent paying over HTTP 402.

Flow (against x402/seller_api.py, anvil or real Sepolia):

  1. GET /.well-known/x402            → free discovery catalog
  2. GET /dossier                     → 402 challenge → sign ONE EIP-3009
     TransferWithAuthorization (no allowance, no gas on the seller side)
     → 200 + dossier + on-chain settlement
  3. GET /reading-proof/<trip>/<i>    → 402 → pay 1.0 mUSDC → a Merkle
     disclosure of ONE trip reading → VERIFIED ON-CHAIN via verifyReading
  4. NEGATIVE: replay an exact header → 402 (nonce burned on-chain)

Writes deploy/x402-transcript.json.
"""

import base64
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from eth_abi import encode as abi_encode  # noqa: E402
from eth_account import Account  # noqa: E402
from eth_utils import keccak  # noqa: E402
from web3 import Web3  # noqa: E402

PORT = int(os.environ.get("X402_PORT", "4021"))
BASE = f"http://127.0.0.1:{PORT}"

TRANSFER_TYPEHASH = keccak(text=(
    "TransferWithAuthorization(address from,address to,uint256 value,"
    "uint256 validAfter,uint256 validBefore,bytes32 nonce)"))
DOMAIN_TYPEHASH = keccak(text=(
    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"))


def http_get(path: str, headers=None):
    req = urllib.request.Request(BASE + path, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=180) as r:
            return r.status, dict(r.headers), json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), json.loads(e.read())


def sign_payment(challenge: dict, buyer_key: str):
    acc = Account.from_key(buyer_key)
    a = challenge["accepts"][0]
    chain_id = int(a["network"].split(":")[1])
    name, version = a["extra"]["name"], a["extra"]["version"]
    token = Web3.to_checksum_address(a["asset"])
    auth = {
        "from": acc.address,
        "to": Web3.to_checksum_address(a["payTo"]),
        "value": int(a["maxAmountRequired"]),
        "validAfter": int(time.time()) - 60,
        "validBefore": int(time.time()) + 300,
        "nonce": "0x" + os.urandom(32).hex(),
    }
    domain_sep = keccak(abi_encode(
        ["bytes32", "bytes32", "bytes32", "uint256", "address"],
        [DOMAIN_TYPEHASH, keccak(text=name), keccak(text=version),
         chain_id, token]))
    digest = keccak(b"\x19\x01" + domain_sep + keccak(abi_encode(
        ["bytes32", "address", "address", "uint256", "uint256", "uint256", "bytes32"],
        [TRANSFER_TYPEHASH, auth["from"], auth["to"], auth["value"],
         auth["validAfter"], auth["validBefore"], bytes.fromhex(auth["nonce"][2:])])))
    signed = acc.unsafe_sign_hash(digest)
    sig = signed.r.to_bytes(32, "big") + signed.s.to_bytes(32, "big") \
        + signed.v.to_bytes(1, "big")
    payment = {
        "x402Version": 1,
        "scheme": "exact",
        "network": a["network"],
        "asset": token,
        "payload": {
            "signature": "0x" + sig.hex(),
            "authorization": {
                "from": auth["from"], "to": auth["to"],
                "value": str(auth["value"]),
                "validAfter": str(auth["validAfter"]),
                "validBefore": str(auth["validBefore"]),
                "nonce": auth["nonce"],
            },
        },
    }
    return base64.b64encode(json.dumps(payment).encode()).decode(), auth


def buy(path: str, buyer_key: str, steps: list, label: str) -> tuple:
    """One full x402 purchase: challenge → sign → pay → resource."""
    code, _, body = http_get(path)
    assert code == 402, f"[{label}] expected 402, got {code}: {json.dumps(body)[:200]}"
    price = int(body["accepts"][0]["maxAmountRequired"])
    print(f"  [{label}] 402 challenge: pay {price/1e6} mUSDC for {path.split('?')[0]}")
    steps.append({"step": f"challenge-{label}", "status": 402,
                  "error": body.get("error")})
    header, auth = sign_payment(body, buyer_key)
    code, headers, body = http_get(path, {"X-PAYMENT": header})
    assert code == 200, f"[{label}] expected 200, got {code}: {json.dumps(body)[:200]}"
    settlement = json.loads(base64.b64decode(headers["X-PAYMENT-RESPONSE"]))
    print(f"  [{label}] 200 OK — settled {int(settlement['settlementAmount'])/1e6} "
          f"mUSDC in tx {settlement['transaction'][:14]}…")
    steps.append({"step": f"settle-{label}", "status": 200,
                  "tx": settlement["transaction"],
                  "amount": settlement["settlementAmount"]})
    return settlement, body


def main() -> None:
    keys = json.loads((ROOT / "deploy" / "testnet-keys.json").read_text())
    buyer_key = keys["accounts"]["buyer"]["privateKey"]
    buyer = Web3.to_checksum_address(keys["accounts"]["buyer"]["address"])
    manifest = json.loads((ROOT / "deploy" / "latest.json").read_text())
    rpc = os.environ.get("RPC_URL", "https://ethereum-sepolia-rpc.publicnode.com")
    w3 = Web3(Web3.HTTPProvider(rpc))
    steps = []

    print("== [1/5] discovery: GET /.well-known/x402 (free)")
    code, _, cat = http_get("/.well-known/x402")
    assert code == 200 and cat.get("accepts"), f"catalog failed: {json.dumps(cat)[:200]}"
    for r in cat["accepts"]:
        print(f"  {r['path']:42} {int(r['price'])/1e6:>5} mUSDC — {r['description'][:60]}")
    steps.append({"step": "discovery", "status": 200, "resources": len(cat["accepts"])})

    print("== [2/5] purchase: /dossier (trip stays private)")
    settlement, body = buy("/dossier", buyer_key, steps, "dossier")
    dossier_tx = settlement["transaction"]

    print("== [3/5] purchase: /reading-proof — pay 1 mUSDC to disclose ONE reading")
    trip = manifest["contracts"].get("evidence", {}).get("address")
    assert cat["accepts"][1].get("committedTrips"), "no committed trip in catalog"
    trip_id = cat["accepts"][1]["committedTrips"][0]
    idx = 3  # the hidden excursion
    settlement, body = buy(f"/reading-proof/{trip_id[2:]}/{idx}", buyer_key, steps, "proof")
    d = body["disclosure"]
    print(f"  disclosed reading #{idx}: sensor {d['sensor'][:10]}… "
          f"{d['celsiusMilli']/1000:+.3f} °C at {d['takenAt']} — proof {len(d['proof'])} nodes")

    print("== [4/5] on-chain verification of the PAID proof (trustless check)")
    ev_addr = Web3.to_checksum_address(trip)
    ev_abi = [{"inputs": [{"name": "tripId", "type": "bytes32"},
                          {"name": "proof", "type": "bytes32[]"},
                          {"name": "leaf", "type": "bytes32"}],
               "name": "verifyReading",
               "outputs": [{"name": "", "type": "bool"}],
               "stateMutability": "view", "type": "function"}]
    ev = w3.eth.contract(address=ev_addr, abi=ev_abi)
    ok = ev.functions.verifyReading(
        bytes.fromhex(d["tripId"][2:]),
        [bytes.fromhex(p[2:]) for p in d["proof"]],
        bytes.fromhex(d["leaf"][2:])).call()
    assert ok, "PAID PROOF FAILED ON-CHAIN VERIFICATION — that would be fatal"
    print(f"  EvidenceMerkle.verifyReading → TRUE on-chain: the 1 mUSDC bought a "
          f"cryptographically enforceable disclosure")
    # and the negative: a tampered value does NOT verify
    fake_leaf = "0x" + keccak(b"tampered").hex()
    bad = ev.functions.verifyReading(
        bytes.fromhex(d["tripId"][2:]),
        [bytes.fromhex(p[2:]) for p in d["proof"]],
        bytes.fromhex(fake_leaf[2:])).call()
    assert not bad, "a tampered leaf must NOT verify"
    print("  tampered leaf → FALSE on-chain: forgeries are rejected by the chain itself")
    steps.append({"step": "onchain-verify", "ok": bool(ok), "forged": bool(bad),
                  "tripId": d["tripId"], "leaf": d["leaf"],
                  "celsiusMilli": d["celsiusMilli"], "index": idx})

    print("== [5/5] REPLAY the dossier payment header → must be refused")
    code, _, body = http_get("/dossier")
    header, _ = sign_payment(body, buyer_key)
    code, _, body2 = http_get("/dossier", {"X-PAYMENT": header})
    assert code == 200
    code, _, body3 = http_get("/dossier", {"X-PAYMENT": header})
    assert code == 402, f"replay must NOT succeed, got {code}"
    print(f"  402 — replay refused: {body3.get('error', '')[:90]}")
    steps.append({"step": "replay-attack", "status": code, "refused": True,
                  "error": body3.get("error")})

    out = ROOT / "deploy" / "x402-transcript.json"
    out.write_text(json.dumps({
        "what": "x402 v2: discovery + dossier + pay-per-proof reading disclosure, "
                "all settled on-chain over EIP-3009",
        "buyer": buyer, "chain": cat["network"], "token": cat["asset"],
        "dossierTx": dossier_tx,
        "proofPurchaseTx": settlement["transaction"],
        "proofOnChainVerified": bool(ok), "forgedLeafRefused": bool(bad is False),
        "replayRefused": True,
        "steps": steps,
        "at": int(time.time()),
    }, indent=2))
    print(f"\nx402 v2 TRANSCRIPT OK → {out}")


if __name__ == "__main__":
    main()
