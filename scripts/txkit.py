#!/usr/bin/env python3
"""Local-key signing layer for non-dev chains (Sepolia and friends).

The v0.5 demo assumed an unlocked local node: eth_sendTransaction and
eth_signTypedData_v4 were enough, no key ever left the node. A real network
hands nobody an unlocked account, so the agents carry their own keys: a
generated keyset at deploy/testnet-keys.json (gitignored, created by
scripts/deploy.js on first Sepolia run). Every helper here degrades
gracefully — with no keyset the anvil demo behaves exactly as before.

Transactions use EIP-1559 fees taken from the node (web3's build_transaction
estimates gas and fills maxFeePerGas/maxPriorityFeePerGas), signed locally and
submitted as raw transactions — nothing is ever handed to the RPC to sign.
"""

import json
import os
import sys
import time
from pathlib import Path

from eth_account import Account
from eth_utils import to_checksum_address
from web3 import Web3

ROOT = Path(__file__).resolve().parent.parent
KEYSET_PATH = Path(os.environ.get("TESTNET_KEYS", str(ROOT / "deploy" / "testnet-keys.json")))

# politeness between raw sends on shared RPC endpoints
TX_PAUSE = float(os.environ.get("TX_PAUSE", "0.25"))
# bounded receipt wait before a replace-by-fee resend (public RPCs drop txs)
TX_WAIT_TIMEOUT = int(os.environ.get("TX_WAIT_TIMEOUT", "120"))

_keyset: "dict[str, str] | None" = None


def load_keys() -> "dict[str, str] | None":
    """Lower-cased address -> private key, or None when no keyset exists."""
    global _keyset
    if _keyset is not None:
        return _keyset
    if not KEYSET_PATH.exists():
        _keyset = {}
        return _keyset
    raw = json.loads(KEYSET_PATH.read_text())
    _keyset = {v["address"].lower(): v["privateKey"] for v in raw["accounts"].values()
               if isinstance(v, dict) and v.get("privateKey")}
    return _keyset


def key_for(address: str) -> "str | None":
    keys = load_keys()
    return keys.get(address.lower())


def sign_typed_local(typed_message: dict, address: str) -> bytes:
    """EIP-712 signature from the local keyset (normalized to low-s), 65 bytes r||s||v.

    eth_account infers the primary type from the types graph, so only the struct
    being signed goes in `types` — the EIP-712 domain itself is passed separately.
    """
    key = key_for(address)
    if not key:
        raise SystemExit(f"no local key for {address} in {KEYSET_PATH.name}")
    primary = typed_message["primaryType"]
    msg = {
        "types": {primary: typed_message["types"][primary]},
        "primaryType": primary,
        "domain": typed_message["domain"],
        "message": typed_message["message"],
    }
    signed = Account.sign_typed_data(private_key=key, full_message=msg)
    raw = bytes(signed.signature)
    r, s, v = raw[:32], raw[32:64], raw[64]
    n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
    parity = (v - 27) & 1
    if int.from_bytes(s, "big") > n // 2:
        s = (n - int.from_bytes(s, "big")).to_bytes(32, "big")
        parity ^= 1
    return r + s + bytes([27 + parity])


def send_with_key(w3: Web3, build_fn, from_addr: str) -> "object":
    """Build, locally sign and send a transaction; wait for the receipt.

    `build_fn` is a zero-arg thunk returning a web3 ContractFunction. Fees are
    EIP-1559, filled by web3 from the node. Recovery paths for shared public
    RPCs: gas shortfall → resend at 2x gas; HTTP 429 → back off and resend;
    stuck/dropped tx → one replace-by-fee resend at +25% (same nonce), then
    give up loudly. A receipt wait is always bounded — never an infinite poll.
    """
    from web3.exceptions import TimeExhausted  # noqa: PLC0415 — local to the recovery path

    key = key_for(from_addr)
    if not key:
        raise SystemExit(f"no local key for {from_addr} in {KEYSET_PATH.name}")
    if not hasattr(build_fn, "build_transaction"):
        build_fn = build_fn()  # accept either a ContractFunction or a zero-arg thunk
    base = {
        "from": to_checksum_address(from_addr),
        "nonce": w3.eth.get_transaction_count(from_addr),
        "chainId": w3.eth.chain_id,
    }
    gas = None
    for attempt in range(3):
        if attempt > 0:  # refetch nonce: a load-balanced RPC can serve stale state
            base["nonce"] = w3.eth.get_transaction_count(from_addr, "pending")
        tx = build_fn.build_transaction({**base, **({"gas": gas} if gas else {})})
        signed = Account.sign_transaction(tx, private_key=key)
        try:
            h = w3.eth.send_raw_transaction(signed.raw_transaction)
        except Exception as e:  # noqa: BLE001 — RPC-level rejection
            err = str(e).lower()
            if "gas" in err and attempt < 2:
                gas = int(tx.get("gas", 0)) * 2 or 2_000_000
                continue
            if ("429" in err or "rate" in err or "too many" in err) and attempt < 2:
                time.sleep(5)
                continue
            if "underpriced" in err and attempt < 2:
                # a same-nonce tx is pending with >= our fee — replace-by-fee
                # at +30% (this is how concurrent retries of the same op recover)
                fee = int(tx.get("maxFeePerGas", w3.eth.gas_price))
                base["maxFeePerGas"] = int(fee * 1.3) + 1
                base["maxPriorityFeePerGas"] = int(
                    tx.get("maxPriorityFeePerGas", w3.to_wei(2, "gwei")) * 1.3) + 1
                continue
            if "nonce" in err and attempt < 2:
                # load-balanced RPCs disagree on the account nonce — refetch
                # pending and resend (a too-low tx never entered the mempool)
                base["nonce"] = w3.eth.get_transaction_count(from_addr, "pending")
                continue
            raise
        time.sleep(TX_PAUSE)
        try:
            return w3.eth.wait_for_transaction_receipt(h, timeout=TX_WAIT_TIMEOUT)
        except TimeExhausted:
            if attempt >= 2:
                raise SystemExit(f"tx {h.hex()} still pending after {TX_WAIT_TIMEOUT} s "
                                 "and a fee-bump retry — check the RPC and the account balance")
            print(f"  [tx     ] stuck {TX_WAIT_TIMEOUT} s — replace-by-fee at +25% (same nonce)")
            base["maxFeePerGas"] = int(tx["maxFeePerGas"] * 1.25) + 1
            base["maxPriorityFeePerGas"] = tx.get("maxPriorityFeePerGas", w3.to_wei(2, "gwei"))
    raise SystemExit("transaction did not land after retries")


def fund(w3: Web3, deployer_addr: str, deployer_key: str, to: str, amount_wei: int) -> str:
    """Deployer -> recipient ETH transfer (used by the deploy script for testnet accounts)."""
    tx = {
        "from": to_checksum_address(deployer_addr),
        "to": to_checksum_address(to),
        "value": amount_wei,
        "nonce": w3.eth.get_transaction_count(deployer_addr),
        "chainId": w3.eth.chain_id,
        "gas": 21_000,
    }
    fee = w3.eth.gas_price
    tx["maxFeePerGas"] = int(fee * 2)
    tx["maxPriorityFeePerGas"] = w3.to_wei(2, "gwei")
    signed = Account.sign_transaction(tx, private_key=deployer_key)
    w3.eth.send_raw_transaction(signed.raw_transaction)
    return "0x" + signed.hash.hex()
