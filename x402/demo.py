#!/usr/bin/env python3
"""x402 demo client — an autonomous buyer agent paying over HTTP 402.

Flow (against scripts/x402/seller_api.py, anvil or real Sepolia):

  1. GET /dossier                     → 402 + payment challenge
  2. sign ONE EIP-3009 TransferWithAuthorization with the buyer's key
     (no allowance, no gas budget needed on the seller side)
  3. GET /dossier + X-PAYMENT header  → 200 + dossier + settlement header
  4. NEGATIVE: replay the exact same header → 402 (nonce burned on-chain)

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
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, dict(r.headers), json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), json.loads(e.read())


def sign_payment(challenge: dict, buyer_key: str) -> str:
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


def main() -> None:
    keys = json.loads((ROOT / "deploy" / "testnet-keys.json").read_text())
    buyer_key = keys["accounts"]["buyer"]["privateKey"]
    buyer = Web3.to_checksum_address(keys["accounts"]["buyer"]["address"])
    steps = []

    print("== [1/4] unpaid request → expect 402 challenge")
    code, _, body = http_get("/dossier")
    assert code == 402, f"expected 402, got {code}: {body}"
    a = body["accepts"][0]
    print(f"  402 challenge: pay {int(a['maxAmountRequired'])/1e6} mUSDC to "
          f"{a['payTo'][:10]}… asset {a['asset'][:10]}… network {a['network']}")
    steps.append({"step": "challenge", "status": code, "error": body.get("error")})

    print("== [2/4] buyer signs ONE EIP-3009 authorization (no allowance)")
    header, auth = sign_payment(body, buyer_key)
    print(f"  signature over TransferWithAuthorization: from {auth['from'][:10]}… "
          f"to {auth['to'][:10]}… value {auth['value']/1e6} mUSDC nonce {auth['nonce'][:12]}…")
    steps.append({"step": "sign", "value": str(auth["value"]), "nonce": auth["nonce"]})

    print("== [3/4] paid request → server verifies, settles on-chain, serves dossier")
    code, headers, body = http_get("/dossier", {"X-PAYMENT": header})
    assert code == 200, f"expected 200, got {code}: {json.dumps(body)[:300]}"
    settlement = json.loads(base64.b64decode(headers["X-PAYMENT-RESPONSE"]))
    print(f"  200 OK — settled {int(settlement['settlementAmount'])/1e6} mUSDC in tx "
          f"{settlement['transaction']}")
    dossier = body["paid_content"]
    print(f"  dossier: chain {dossier['chain']}, escrow {dossier['escrow'][:10]}…, "
          f"quorum {dossier['verdict_basis']}")
    steps.append({"step": "settle", "status": 200, "tx": settlement["transaction"],
                  "block": settlement.get("network")})

    print("== [4/4] REPLAY the same X-PAYMENT header → must be refused")
    code, _, body = http_get("/dossier", {"X-PAYMENT": header})
    assert code == 402, f"replay must NOT succeed, got {code}"
    print(f"  402 — replay refused: {body.get('error')[:90]}")
    steps.append({"step": "replay-attack", "status": code,
                  "refused": True, "error": body.get("error")})

    out = ROOT / "deploy" / "x402-transcript.json"
    out.write_text(json.dumps({
        "what": "x402 exact-scheme purchase of the cold-chain dossier over HTTP 402",
        "buyer": buyer, "chain": a["network"], "token": a["asset"],
        "settlementTx": settlement["transaction"],
        "replayRefused": True,
        "steps": steps,
        "at": int(time.time()),
    }, indent=2))
    print(f"\nx402 TRANSCRIPT OK → {out}")


if __name__ == "__main__":
    main()
