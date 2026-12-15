#!/usr/bin/env python3
"""x402 multi-resource seller API — HTTP-402 payment-gated resources, settled on-chain.

Implements the x402 "exact" scheme over the EIP-3009 token (X402Token):

  1. Client GETs a resource → 402 with a machine-readable payment challenge.
  2. Client re-GETs with X-PAYMENT: ONE buyer signature over
     TransferWithAuthorization(from, to, value, validAfter, validBefore, nonce).
  3. Server verifies (fields, window, signature recovery), pre-simulates
     (replay/expiry/already-used), then settles ON-CHAIN by submitting the
     authorization itself — the buyer never needed gas, never gave an allowance.
  4. Server serves the paid resource + X-PAYMENT-RESPONSE settlement header.

Resources:
  /.well-known/x402              free discovery catalog
  /dossier                       2.5 mUSDC — the cold-chain dossier
  /reading-proof/<trip>/<idx>    1.0 mUSDC — ONE Merkle-disclosed reading with
                                 its on-chain-verifiable inclusion proof
  /verify?trip&leaf&proof...     free — on-chain inclusion check for auditors

The reading-proof resource is the pay-per-proof privacy model: the whole trip
is committed as a single Merkle root (nothing revealed), individual readings
become purchasable disclosures verifiable by anyone — or any contract — on-chain.
"""

import base64
import json
import os
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "x402"))

from eth_abi import encode as abi_encode  # noqa: E402
from eth_account import Account  # noqa: E402
from eth_utils import keccak  # noqa: E402
from web3 import Web3  # noqa: E402

from txkit import send_with_key  # noqa: E402
from evidence import build_tree, disclosure  # noqa: E402

RPC_URL = os.environ.get("RPC_URL", "https://ethereum-sepolia-rpc.publicnode.com")
PORT = int(os.environ.get("X402_PORT", "4021"))

MANIFEST = json.loads((ROOT / "deploy" / "latest.json").read_text())
TOKEN = Web3.to_checksum_address(MANIFEST["contracts"]["token"]["address"])
EVIDENCE = (MANIFEST.get("contracts", {}).get("evidence") or {}).get("address")
EVIDENCE = Web3.to_checksum_address(EVIDENCE) if EVIDENCE else None

TRANSFER_TYPEHASH = keccak(text=(
    "TransferWithAuthorization(address from,address to,uint256 value,"
    "uint256 validAfter,uint256 validBefore,bytes32 nonce)"))
DOMAIN_TYPEHASH = keccak(text=(
    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"))

ERC20_ABI = [{"inputs": [], "name": "name", "outputs": [{"type": "string"}],
              "stateMutability": "view", "type": "function"}]
E3009_ABI = [{
    "inputs": [{"name": "from", "type": "address"}, {"name": "to", "type": "address"},
               {"name": "value", "type": "uint256"}, {"name": "validAfter", "type": "uint256"},
               {"name": "validBefore", "type": "uint256"}, {"name": "nonce", "type": "bytes32"},
               {"name": "v", "type": "uint8"}, {"name": "r", "type": "bytes32"}, {"name": "s", "type": "bytes32"}],
    "name": "transferWithAuthorization", "outputs": [],
    "stateMutability": "nonpayable", "type": "function"},
]
EVIDENCE_ABI = [
    {"inputs": [{"name": "tripId", "type": "bytes32"}, {"name": "root", "type": "bytes32"},
                {"name": "leafCount", "type": "uint256"}],
     "name": "commit", "outputs": [], "stateMutability": "nonpayable", "type": "function"},
    {"inputs": [{"name": "tripId", "type": "bytes32"}],
     "name": "roots", "outputs": [{"name": "", "type": "bytes32"}],
     "stateMutability": "view", "type": "function"},
    {"inputs": [{"name": "tripId", "type": "bytes32"}, {"name": "proof", "type": "bytes32[]"},
                {"name": "leaf", "type": "bytes32"}],
     "name": "verifyReading", "outputs": [{"name": "", "type": "bool"}],
     "stateMutability": "view", "type": "function"},
]

# EIP-3009/X402Token custom error selectors → readable x402 errorReasons
_ERROR_SELECTORS = {}
for _name in ("AuthorizationAlreadyUsed()", "AuthorizationExpired()",
              "AuthorizationNotYetValid()", "InvalidSignature()",
              "CallerMustBePayee(address)", "CallerMustBeAuthorizer(address)"):
    _ERROR_SELECTORS[keccak(text=_name)[:4].hex()] = _name.split("(")[0]


def settle_error_name(e: object) -> str:
    s = str(e)
    for sel, name in _ERROR_SELECTORS.items():
        if sel in s:
            return name
    return s[:120]


PRICE_DOSSIER = 2_500_000  # 2.5 mUSDC
PRICE_PROOF = 1_000_000    # 1.0 mUSDC

# The demo trip the seller owns: same shape as the agents' scripted trip —
# 3 sensors, one excursion. Committed as a Merkle ROOT; nothing is revealed.
# LIVE LESSON (v0.8.0): the first live commit used wall-clock reading
# timestamps, so a seller restart could rebuild a DIFFERENT tree against the
# immutable committed root. Trip ids and their readings must be DETERMINISTIC —
# takenAt is derived from the trip id itself, never from time.time().
DEMO_TRIP = "0x" + keccak(text="trip-v08.1-demo-shanghai-lyon").hex()


class Seller:
    def __init__(self):
        self.w3 = Web3(Web3.HTTPProvider(RPC_URL))
        self.chain_id = self.w3.eth.chain_id
        self.token = self.w3.eth.contract(address=TOKEN, abi=ERC20_ABI)
        self.token_name = self.token.functions.name().call()
        self.version = "2"  # EIP-3009 domain version (X402Token, mirrors USDC)
        keys = json.loads((ROOT / "deploy" / "testnet-keys.json").read_text())
        self.seller_addr = Web3.to_checksum_address(keys["accounts"]["seller"]["address"])
        self.sensors = [Web3.to_checksum_address(
            keys["accounts"][f"sensor{i}"]["address"]) for i in (1, 2, 3)]
        self.settled = []
        self.tree = None
        self.readings = None
        if EVIDENCE:
            self._prepare_trip()

    def _prepare_trip(self):
        """Build the reading set and commit the trip's Merkle root on-chain
        (idempotent: skip if this trip is already committed)."""
        base_t = int(DEMO_TRIP[2:10], 16)  # deterministic: restart-safe tree
        self.readings = [
            {"tripId": DEMO_TRIP, "sensor": self.sensors[0], "celsiusMilli": 4100,
             "takenAt": base_t + 60, "tag": None},
            {"tripId": DEMO_TRIP, "sensor": self.sensors[1], "celsiusMilli": 4300,
             "takenAt": base_t + 1800, "tag": None},
            {"tripId": DEMO_TRIP, "sensor": self.sensors[2], "celsiusMilli": 4200,
             "takenAt": base_t + 3600, "tag": None},
            {"tripId": DEMO_TRIP, "sensor": self.sensors[1], "celsiusMilli": 8300,
             "takenAt": base_t + 5400, "tag": None},  # the excursion — committed, hidden
        ]
        self.tree = build_tree(self.readings)
        ev = self.w3.eth.contract(address=EVIDENCE, abi=EVIDENCE_ABI)
        already = ev.functions.roots(bytes.fromhex(DEMO_TRIP[2:])).call()
        if int.from_bytes(bytes(already), "big") == 0:
            tx = send_with_key(self.w3, lambda: ev.functions.commit(
                bytes.fromhex(DEMO_TRIP[2:]),
                bytes.fromhex(self.tree["root"][2:]),
                self.tree["leafCount"]), self.seller_addr)
            print(f"  [evidence] trip root committed: {self.tree['root'][:14]}… "
                  f"tx {tx['transactionHash'].hex()[:14]}…")
        else:
            print(f"  [evidence] trip already committed: {self.tree['root'][:14]}…")

    # ---------------- x402 machinery ----------------
    def domain_separator(self) -> bytes:
        return keccak(abi_encode(
            ["bytes32", "bytes32", "bytes32", "uint256", "address"],
            [DOMAIN_TYPEHASH, keccak(text=self.token_name),
             keccak(text=self.version), self.chain_id, TOKEN]))

    def challenge(self, resource_url: str, price: int, description: str) -> dict:
        return {
            "x402Version": 1,
            "error": "X-PAYMENT header is required for this resource",
            "accepts": [{
                "scheme": "exact",
                "network": f"eip155:{self.chain_id}",
                "maxAmountRequired": str(price),
                "resource": resource_url,
                "description": description,
                "mimeType": "application/json",
                "payTo": self.seller_addr,
                "asset": TOKEN,
                "maxTimeoutSeconds": 60,
                "extra": {"name": self.token_name, "version": self.version},
            }],
        }

    def verify_payment(self, payment_b64: str, price: int):
        """Return (auth, v, r, s) on a valid header; raise ValueError otherwise."""
        try:
            payment = json.loads(base64.b64decode(payment_b64))
        except Exception as e:  # noqa: BLE001
            raise ValueError(f"unparseable X-PAYMENT: {e}")
        if payment.get("x402Version") != 1 or payment.get("scheme") != "exact":
            raise ValueError("unsupported x402 version/scheme")
        payload = payment.get("payload") or {}
        auth = payload.get("authorization") or {}
        for f in ("from", "to", "value", "validAfter", "validBefore", "nonce"):
            if f not in auth:
                raise ValueError(f"authorization missing field {f}")
        auth["from"] = Web3.to_checksum_address(auth["from"])
        auth["to"] = Web3.to_checksum_address(auth["to"])
        auth["value"] = int(auth["value"])
        auth["validAfter"] = int(auth["validAfter"])
        auth["validBefore"] = int(auth["validBefore"])
        if payment.get("network") != f"eip155:{self.chain_id}":
            raise ValueError("network mismatch")
        if auth["to"] != self.seller_addr:
            raise ValueError("payment does not go to payTo")
        if payment.get("asset") not in (None, TOKEN):
            raise ValueError("asset mismatch")
        if auth["value"] < price:
            raise ValueError("underpayment: value below maxAmountRequired")
        now = int(time.time())
        if now < auth["validAfter"]:
            raise ValueError("authorization not yet valid")
        if now >= auth["validBefore"]:
            raise ValueError("authorization expired")
        sig_hex = payload.get("signature")
        if not sig_hex or len(bytes.fromhex(sig_hex[2:])) != 65:
            raise ValueError("signature missing/malformed")
        sig = bytes.fromhex(sig_hex[2:])
        r, s, v = (int.from_bytes(sig[0:32], "big"),
                   int.from_bytes(sig[32:64], "big"), sig[64])
        digest = keccak(b"\x19\x01" + self.domain_separator() + keccak(abi_encode(
            ["bytes32", "address", "address", "uint256", "uint256", "uint256", "bytes32"],
            [TRANSFER_TYPEHASH, auth["from"], auth["to"], auth["value"],
             auth["validAfter"], auth["validBefore"], bytes.fromhex(auth["nonce"][2:])])))
        # raw EIP-712 digest — recover without the personal-message prefix
        signer = Account._recover_hash(digest, signature=("0x" + sig_hex[2:]))
        if signer.lower() != auth["from"].lower():
            raise ValueError(f"signature does not recover to payer ({signer})")
        return auth, v, r, s

    def settle(self, auth: dict, v: int, r: int, s: int) -> dict:
        token = self.w3.eth.contract(address=TOKEN, abi=E3009_ABI)
        r32, s32 = r.to_bytes(32, "big"), s.to_bytes(32, "big")
        call = lambda: token.functions.transferWithAuthorization(  # noqa: E731
            auth["from"], auth["to"], auth["value"],
            auth["validAfter"], auth["validBefore"],
            bytes.fromhex(auth["nonce"][2:]), v, r32, s32)
        # pre-simulation: replay / expired / already-used reverts BEFORE paying gas
        self.w3.eth.call({
            "from": self.seller_addr, "to": TOKEN,
            "data": call()._encode_transaction_data()}, "pending")
        rc = send_with_key(self.w3, call, self.seller_addr)  # returns the receipt
        txh = rc["transactionHash"]
        txh = txh.hex() if hasattr(txh, "hex") else str(txh)
        return {"tx": txh, "block": int(rc["blockNumber"]),
                "payer": auth["from"], "amount": auth["value"]}

    # ---------------- paid resources ----------------
    def dossier(self) -> dict:
        return {
            "resource": "cold-chain-dossier",
            "version": "v0.8.0",
            "paid_content": {
                "chain": self.chain_id,
                "escrow": MANIFEST["contracts"]["escrow"]["address"],
                "agent_escrow": MANIFEST["contracts"]["agentEscrow"]["address"],
                "evidence_registry": EVIDENCE,
                "committed_trip": DEMO_TRIP,
                "committed_readings": self.tree["leafCount"] if self.tree else 0,
                "verdict_basis": "2-of-3 P-256 device quorum (ATECC608B digest scheme)",
                "note": "Individual readings are NOT published — buy a "
                        "/reading-proof disclosure to verify one on-chain.",
            },
            "seller": self.seller_addr,
            "price": PRICE_DOSSIER,
            "settlements_this_session": len(self.settled),
        }

    def reading_proof(self, trip_hex: str, index: int) -> dict:
        d = disclosure(self.tree, self.readings, index)
        d["tripId"] = trip_hex
        d["onChainResource"] = EVIDENCE
        return {
            "resource": "reading-proof",
            "price": PRICE_PROOF,
            "seller": self.seller_addr,
            "disclosure": d,
        }

    def catalog(self, host: str) -> dict:
        r = {
            "x402Version": 1,
            "resource": f"http://{host}/.well-known/x402",
            "network": f"eip155:{self.chain_id}",
            "asset": TOKEN,
            "payTo": self.seller_addr,
            "accepts": [
                {"path": "/dossier", "price": str(PRICE_DOSSIER),
                 "description": "Cold-chain dossier: quorum verdict, excursion count, "
                                "device attestations (trip stays private)"},
                {"path": "/verify", "price": "0",
                 "description": "free: on-chain verifyReading for any disclosed proof"},
            ],
        }
        if EVIDENCE and self.tree:
            r["accepts"].insert(1, {
                "path": "/reading-proof/<tripId>/<index>",
                "price": str(PRICE_PROOF),
                "description": "ONE reading from the committed trip, with its Merkle "
                               "inclusion proof (verifiable on-chain by anyone)",
                "committedTrips": [DEMO_TRIP],
                "tripSize": self.tree["leafCount"]})
        return r


def make_handler(seller: Seller):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):  # noqa — quiet
            pass

        def _send(self, code: int, body: dict, headers=None):
            raw = json.dumps(body, default=str).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def _402(self, path: str, price: int, desc: str, error: str | None = None):
            ch = seller.challenge(f"http://{self.headers.get('Host')}{path}", price, desc)
            if error:
                ch["error"] = error
            return self._send(402, ch)

        def _paid_flow(self, path: str, price: int, desc: str, serve):
            payment = self.headers.get("X-PAYMENT")
            if not payment:
                return self._402(path, price, desc)
            try:
                auth, v, r, s = seller.verify_payment(payment, price)
            except ValueError as e:
                return self._402(path, price, desc, f"invalid_exact_payload: {e}")
            try:
                st = seller.settle(auth, v, r, s)
            except Exception as e:  # noqa: BLE001 — on-chain rejection (replay etc.)
                return self._402(path, price, desc,
                                 f"settlement_failed: {settle_error_name(e)}")
            seller.settled.append(st)
            resp = base64.b64encode(json.dumps({
                "success": True, "network": f"eip155:{seller.chain_id}",
                "transaction": st["tx"], "payer": st["payer"],
                "settlementAmount": str(st["amount"]),
            }).encode()).decode()
            return self._send(200, serve(), {"X-PAYMENT-RESPONSE": resp})

        def do_GET(self):  # noqa: N802
            parsed = urllib.parse.urlparse(self.path)
            path, query = parsed.path, urllib.parse.parse_qs(parsed.query)
            if path == "/health":
                return self._send(200, {"ok": True, "token": TOKEN,
                                        "seller": seller.seller_addr,
                                        "evidence": EVIDENCE,
                                        "trip": DEMO_TRIP if seller.tree else None})
            if path == "/.well-known/x402":
                return self._send(200, seller.catalog(self.headers.get("Host", "")))
            if path == "/dossier":
                return self._paid_flow("/dossier", PRICE_DOSSIER,
                                       "Cold-chain dossier: quorum verdict, excursion "
                                       "count, device attestations", seller.dossier)
            if path.startswith("/reading-proof/"):
                if not seller.tree:
                    return self._send(404, {"error": "no evidence registry configured"})
                parts = path.strip("/").split("/")
                if len(parts) != 3 or not parts[2].isdigit():
                    return self._send(404, {"error": "usage: /reading-proof/<tripId>/<index>"})
                trip_hex = "0x" + parts[1].lower().removeprefix("0x")
                index = int(parts[2])
                if trip_hex != DEMO_TRIP:
                    return self._send(404, {"error": "unknown trip"})
                if not 0 <= index < seller.tree["leafCount"]:
                    return self._send(404, {"error": f"index out of range "
                                                     f"(0..{seller.tree['leafCount'] - 1})"})
                return self._paid_flow(path, PRICE_PROOF,
                                       "One Merkle-disclosed trip reading with its "
                                       "on-chain-verifiable inclusion proof",
                                       lambda: seller.reading_proof(trip_hex, index))
            if path == "/verify":
                if not EVIDENCE:
                    return self._send(404, {"error": "no evidence registry configured"})
                try:
                    trip = bytes.fromhex((query.get("trip", [""])[0]).removeprefix("0x"))
                    leaf = bytes.fromhex((query.get("leaf", [""])[0]).removeprefix("0x"))
                    proof = [bytes.fromhex(p.removeprefix("0x"))
                             for p in query.get("proof", [])]
                    ev = seller.w3.eth.contract(address=EVIDENCE, abi=EVIDENCE_ABI)
                    ok = ev.functions.verifyReading(trip, proof, leaf).call()
                    return self._send(200, {"onChainVerified": bool(ok),
                                            "trip": "0x" + trip.hex(),
                                            "leaf": "0x" + leaf.hex()})
                except Exception as e:  # noqa: BLE001
                    return self._send(400, {"error": str(e)[:160]})
            return self._send(404, {"error": "not found — see /.well-known/x402"})

    return Handler


def serve() -> ThreadingHTTPServer:
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), make_handler(Seller()))
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


if __name__ == "__main__":
    s = Seller()
    print(f"x402 seller on :{PORT} — token {TOKEN} ({s.token_name} v{s.version}), "
          f"seller {s.seller_addr}, evidence {EVIDENCE}, trip {DEMO_TRIP[:14]}…")
    ThreadingHTTPServer(("127.0.0.1", PORT), make_handler(s)).serve_forever()
