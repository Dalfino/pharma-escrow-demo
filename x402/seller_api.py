#!/usr/bin/env python3
"""x402 seller API — an HTTP resource that charges per request, settled on-chain.

Implements the x402 "exact" scheme over our EIP-3009 token (X402Token):

  1. Client GETs /dossier → server answers 402 with a machine-readable payment
     challenge (scheme, network, asset, payTo, maxAmountRequired, EIP-712 extra).
  2. Client re-GETs with X-PAYMENT: one buyer signature over
     TransferWithAuthorization(from, to, value, validAfter, validBefore, nonce).
  3. Server verifies the header against the challenge (fields, window,
     signature recovery), pre-simulates the settlement (nonce replay / already
     used / expired), then settles ON-CHAIN by submitting the authorization
     itself — the buyer never needed gas and never gave an allowance.
  4. Server serves the paid resource + an X-PAYMENT-RESPONSE settlement header.

No API key, no facilitator service: the seller IS the facilitator, the
signature IS the allowance. Run with RPC_URL pointing at anvil for offline
demos or at a Sepolia RPC for the real thing.
"""

import base64
import json
import threading
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from eth_abi import encode as abi_encode  # noqa: E402
from eth_account import Account  # noqa: E402
from eth_utils import keccak  # noqa: E402
from web3 import Web3  # noqa: E402

from txkit import send_with_key  # noqa: E402 — keyset-backed sender with retries

RPC_URL = os.environ.get("RPC_URL", "https://ethereum-sepolia-rpc.publicnode.com")
PRICE_WEI = int(os.environ.get("X402_PRICE", "2_500_000"))  # 2.5 mUSDC
PORT = int(os.environ.get("X402_PORT", "4021"))

MANIFEST = json.loads((ROOT / "deploy" / "latest.json").read_text())
TOKEN = Web3.to_checksum_address(MANIFEST["contracts"]["token"]["address"])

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

Account.enable_unaudited_hdwallet_features()


class Seller:
    def __init__(self):
        self.w3 = Web3(Web3.HTTPProvider(RPC_URL))
        self.chain_id = self.w3.eth.chain_id
        self.token = self.w3.eth.contract(address=TOKEN, abi=ERC20_ABI)
        self.token_name = self.token.functions.name().call()
        self.version = "2"  # EIP3009 domain version (X402Token convention, mirrors USDC)
        self.seller_addr = Web3.to_checksum_address(
            json.loads((ROOT / "deploy" / "testnet-keys.json").read_text())
            ["accounts"]["seller"]["address"])
        self.settled = []  # (payer, amount, txhash, block)

    def domain_separator(self) -> bytes:
        return keccak(abi_encode(
            ["bytes32", "bytes32", "bytes32", "uint256", "address"],
            [DOMAIN_TYPEHASH, keccak(text=self.token_name),
             keccak(text=self.version), self.chain_id, TOKEN]))

    def challenge(self, resource_url: str) -> dict:
        return {
            "x402Version": 1,
            "error": "X-PAYMENT header is required for this resource",
            "accepts": [{
                "scheme": "exact",
                "network": f"eip155:{self.chain_id}",
                "maxAmountRequired": str(PRICE_WEI),
                "resource": resource_url,
                "description": "Cold-chain dossier: live quorum verdict, excursion count, device attestations",
                "mimeType": "application/json",
                "payTo": self.seller_addr,
                "asset": TOKEN,
                "maxTimeoutSeconds": 60,
                "extra": {"name": self.token_name, "version": self.version},
            }],
        }

    def verify_payment(self, payment_b64: str):
        """Return (auth, v, r, s) on a valid header; raise ValueError otherwise."""
        try:
            payment = json.loads(base64.b64decode(payment_b64))
        except Exception as e:  # noqa: BLE001
            raise ValueError(f"unparseable X-PAYMENT: {e}")
        if payment.get("x402Version") != 1 or payment.get("scheme") != "exact":
            raise ValueError("unsupported x402 version/scheme")
        accepts = self.challenge("")["accepts"][0]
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
        if payment.get("network") != accepts["network"]:
            raise ValueError("network mismatch")
        if auth["to"] != Web3.to_checksum_address(accepts["payTo"]):
            raise ValueError("payment does not go to payTo")
        if payment.get("asset") not in (None, accepts["asset"], TOKEN):
            raise ValueError("asset mismatch")
        if auth["value"] < PRICE_WEI:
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
        # EIP-712 recovery, done locally with eth_account
        digest = keccak(b"\x19\x01" + self.domain_separator() + keccak(abi_encode(
            ["bytes32", "address", "address", "uint256", "uint256", "uint256", "bytes32"],
            [TRANSFER_TYPEHASH, auth["from"], auth["to"], auth["value"],
             auth["validAfter"], auth["validBefore"], bytes.fromhex(auth["nonce"][2:])])))
                # raw EIP-712 digest — recover_hash without the personal-message prefix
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

    def dossier(self) -> dict:
        return {
            "resource": "cold-chain-dossier",
            "version": "v0.7.0",
            "paid_content": {
                "shipment": MANIFEST.get("tokenKind", "mock") + "-rail",
                "chain": self.chain_id,
                "escrow": MANIFEST["contracts"]["escrow"]["address"],
                "agent_escrow": MANIFEST["contracts"]["agentEscrow"]["address"],
                "verdict_basis": "2-of-3 P-256 device quorum (ATECC608B digest scheme)",
                "excursions_recorded": "see deploy/agents-transcript-testnet.json",
                "note": "This dossier is the demo's paid x402 resource; on a real lane "
                        "it would carry the ML-DSA-signed evidence pack.",
            },
            "seller": self.seller_addr,
            "price": PRICE_WEI,
            "settlements_this_session": len(self.settled),
        }



# EIP-3009/X402Token custom error selectors → human-readable x402 errorReasons
# (keccak256("Name()")[:4]); web3 returns opaque tuples when the ABI lacks them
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


def make_handler(seller: Seller):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):  # noqa — quiet
            pass

        def _send(self, code: int, body: dict, headers=None):
            raw = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):  # noqa: N802
            if self.path == "/health":
                return self._send(200, {"ok": True, "token": TOKEN,
                                        "seller": seller.seller_addr})
            if self.path != "/dossier":
                return self._send(404, {"error": "not found"})
            payment = self.headers.get("X-PAYMENT")
            if not payment:
                ch = seller.challenge(f"http://{self.headers.get('Host')}/dossier")
                return self._send(402, ch)
            try:
                auth, v, r, s = seller.verify_payment(payment)
            except ValueError as e:
                ch = seller.challenge(f"http://{self.headers.get('Host')}/dossier")
                ch["error"] = f"invalid_exact_payload: {e}"
                return self._send(402, ch)
            try:
                st = seller.settle(auth, v, r, s)
            except Exception as e:  # noqa: BLE001 — on-chain rejection (replay etc.)
                ch = seller.challenge(f"http://{self.headers.get('Host')}/dossier")
                ch["error"] = f"settlement_failed: {settle_error_name(e)}"
                return self._send(402, ch)
            seller.settled.append(st)
            resp = base64.b64encode(json.dumps({
                "success": True, "network": f"eip155:{seller.chain_id}", "transaction": st["tx"],
                "payer": st["payer"], "settlementAmount": str(st["amount"]),
            }).encode()).decode()
            return self._send(200, seller.dossier(), {"X-PAYMENT-RESPONSE": resp})

    return Handler


def serve() -> ThreadingHTTPServer:
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), make_handler(Seller()))
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


if __name__ == "__main__":
    s = Seller()
    print(f"x402 seller on :{PORT} — token {TOKEN} ({s.token_name} v{s.version}), "
          f"seller {s.seller_addr}, price {PRICE_WEI} ({PRICE_WEI/1e6} mUSDC)")
    ThreadingHTTPServer(("127.0.0.1", PORT), make_handler(s)).serve_forever()
