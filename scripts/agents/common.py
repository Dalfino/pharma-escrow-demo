#!/usr/bin/env python3
"""Shared plumbing for the two scripted agents (v0.5 demo).

Both agents use only what a real wallet user has: a signing key for their own
account — an unlocked account on a dev node (eth_signTypedData_v4,
eth_sendTransaction) or a local key from deploy/testnet-keys.json on a real
network (scripts/txkit.py signs everything locally; nothing is handed to the
RPC to sign) — plus the deployment manifest and files dropped by the other
side. The EIP-712 hashing here is an independent implementation of the spec;
every digest is cross-checked against the contract's own `mandateId` /
`acceptanceDigest` views before anything is signed or submitted.

Every agent command ends by printing one machine-readable line
    RESULT {"action": ..., ...}
which run_agents.py parses into the transcript (deploy/agents-transcript.json).
"""

import json
import os
import re
import sys
import time
from pathlib import Path

from eth_utils import keccak, to_checksum_address
from web3 import Web3
from web3.exceptions import ContractLogicError

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import txkit  # noqa: E402 — local key signing for non-dev chains

try:  # web3 >= 7.x
    from web3.contract.base_contract import BaseContractFunction as _ContractMethod
except ImportError:  # pragma: no cover — older layout
    from web3.contract.contract import ContractFunction as _ContractMethod


def _resolve(fn):
    """Accept either a ContractMethod or a zero-arg thunk returning one."""
    if callable(fn) and not isinstance(fn, _ContractMethod):
        fn = fn()
    return fn

ROOT = Path(__file__).resolve().parents[2]
MANIFEST_PATH = ROOT / "deploy" / "latest.json"
AGENTS_DIR = ROOT / "deploy" / "agents"
OFFER_DIR = AGENTS_DIR / "offers"
MANDATE_DIR = AGENTS_DIR / "mandates"
RPC_URL = os.environ.get("RPC_URL", "http://127.0.0.1:8545")

ZERO_ADDRESS = "0x0000000000000000000000000000000000000000"

# Mirrors contracts/AgentEscrow.sol enums.
STATUS = {0: "Unused", 1: "Open", 2: "Funded", 3: "Delivered", 4: "Released", 5: "Refunded"}
MODE = {0: "Reveal", 1: "Accept", 2: "Verifier"}
PROOF_KIND = {0: "Reveal", 1: "Acceptance", 2: "SilentBuyer", 3: "Verifier"}

SECP256K1_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141

DOMAIN_TYPE = [
    {"name": "name", "type": "string"},
    {"name": "version", "type": "string"},
    {"name": "chainId", "type": "uint256"},
    {"name": "verifyingContract", "type": "address"},
]
MANDATE_TYPE = [
    {"name": "buyer", "type": "address"},
    {"name": "seller", "type": "address"},
    {"name": "token", "type": "address"},
    {"name": "amount", "type": "uint256"},
    {"name": "expiry", "type": "uint64"},
    {"name": "reviewWindow", "type": "uint64"},
    {"name": "scope", "type": "bytes32"},
    {"name": "deliverableHash", "type": "bytes32"},
    {"name": "verifier", "type": "address"},
    {"name": "nonce", "type": "uint256"},
]
ACCEPTANCE_TYPE = [
    {"name": "mandateId", "type": "bytes32"},
    {"name": "artifactHash", "type": "bytes32"},
]


def load_manifest() -> dict:
    if not MANIFEST_PATH.exists():
        raise SystemExit("deploy/latest.json not found — run scripts/deploy.js first (make agents does it)")
    return json.loads(MANIFEST_PATH.read_text())


def short(h: str) -> str:
    return h[:10] + "…" + h[-6:]


def tx_hex(receipt) -> str:
    """Receipt transaction hash as a 0x-hex string (str(HexBytes) is a bytes repr!)."""
    return "0x" + bytes(receipt.transactionHash).hex()


def usdc(units: int) -> str:
    return f"{units / 1e6:g} USDC"


def emit(**kwargs) -> None:
    """Machine-readable step record for the orchestrator (last line of a command)."""
    print("RESULT " + json.dumps(kwargs))


# ------------------------------------------------------------------ EIP-712
def _encode_leaf(typ: str, val) -> bytes:
    """EIP-712 encoding of a leaf value: atomics raw, dynamic types keccak(content)."""
    if typ == "bytes32":
        b = bytes.fromhex(val[2:]) if isinstance(val, str) else bytes(val)
        if len(b) != 32:
            raise ValueError(f"bytes32 needs 32 bytes, got {len(b)}")
        return b
    if typ == "address":
        return b"\x00" * 12 + bytes.fromhex(to_checksum_address(val)[2:])
    if typ.startswith("uint"):
        return int(val).to_bytes(32, "big")
    if typ in ("string", "bytes"):
        return keccak(text=val) if typ == "string" else keccak(bytes(val))
    raise ValueError(f"unsupported type {typ}")


def _struct_hash(primary: str, types: dict, data: dict) -> bytes:
    # encodeType: Primary(Type1 name1,Type2 name2,...) — members joined by commas
    canonical = primary + "(" + ",".join(f"{f['type']} {f['name']}" for f in types[primary]) + ")"
    parts = [keccak(text=canonical)]
    for f in types[primary]:
        parts.append(_encode_leaf(f["type"], data[f["name"]]))
    return keccak(b"".join(parts))


def eip712_digest(primary: str, domain: dict, message: dict) -> bytes:
    types = {"EIP712Domain": DOMAIN_TYPE, "Mandate": MANDATE_TYPE, "Acceptance": ACCEPTANCE_TYPE}
    return keccak(b"\x19\x01" + _struct_hash("EIP712Domain", types, domain)
                  + _struct_hash(primary, types, message))


def typed_message(primary: str, domain: dict, message: dict) -> dict:
    return {
        "types": {"EIP712Domain": DOMAIN_TYPE, "Mandate": MANDATE_TYPE, "Acceptance": ACCEPTANCE_TYPE},
        "primaryType": primary,
        "domain": domain,
        "message": message,
    }


def sign_typed(chain: "Chain", account: str, primary: str, domain: dict, message: dict) -> bytes:
    """Sign a typed message, normalized to low-s. Local keyset when available
    (real networks), the node's eth_signTypedData_v4 on a dev chain."""
    if txkit.key_for(account):
        return txkit.sign_typed_local(typed_message(primary, domain, message), account)
    res = chain.w3.provider.make_request(
        "eth_signTypedData_v4", [account, json.dumps(typed_message(primary, domain, message))])
    if "error" in res:
        raise SystemExit(f"node refused to sign: {res['error'].get('message')}")
    raw = bytes.fromhex(res["result"][2:])
    r, s, v = raw[:32], raw[32:64], raw[64]
    parity = (v - 27) & 1
    if int.from_bytes(s, "big") > SECP256K1_N // 2:
        s = (SECP256K1_N - int.from_bytes(s, "big")).to_bytes(32, "big")
        parity ^= 1
    return r + s + bytes([27 + parity])


# ------------------------------------------------------------------- chain
class Chain:
    def __init__(self):
        m = load_manifest()
        self.manifest = m
        self.w3 = Web3(Web3.HTTPProvider(RPC_URL))
        if not self.w3.is_connected():
            raise SystemExit(f"no node at {RPC_URL} — start one (make agents / npx hardhat node)")
        def contract(name):
            entry = m["contracts"][name]
            return self.w3.eth.contract(address=entry["address"], abi=entry["abi"])
        self.token = contract("token")
        self.agent_escrow = contract("agentEscrow")
        self.trip_escrow = contract("escrow")
        self.trip_verifier = contract("tripVerifier")
        self.buyer = to_checksum_address(m["accounts"]["buyer"])
        self.seller = to_checksum_address(m["accounts"]["seller"])
        relay = m["accounts"].get("relay")
        if not relay and self.w3.eth.accounts:  # dev chain: a spare unlocked account
            relay = self.w3.eth.accounts[3]
        if not relay:
            raise SystemExit("no relay account — manifest needs accounts.relay on a real network")
        self.relay = to_checksum_address(relay)  # stand-in MITM account
        self.chain_id = self.w3.eth.chain_id

    def now(self) -> int:
        return self.w3.eth.get_block("latest").timestamp

    def send(self, fn, sender: str):
        cf = _resolve(fn)
        if txkit.key_for(sender):  # real network: sign locally, send raw
            return txkit.send_with_key(self.w3, cf, sender)
        tx = cf.build_transaction({
            "from": sender,
            "nonce": self.w3.eth.get_transaction_count(sender),
            "gas": 1_000_000,
            "gasPrice": self.w3.to_wei(20, "gwei"),
        })
        h = self.w3.eth.send_transaction(tx)
        return self.w3.eth.wait_for_transaction_receipt(h)

    def would_revert(self, fn, sender: str) -> "str | None":
        """eth_call simulation: None if it would succeed, else a compact rejection
        description (custom-error name resolved from the contract ABI, or the
        revert message)."""
        cf = _resolve(fn)
        try:
            cf.call({"from": sender})
            return None
        except ContractLogicError as e:  # noqa: BLE001 — any RPC-level revert lands here
            data = getattr(e, "data", None) or str(e)
            m = re.search(r"0x[0-9a-fA-F]{8}", str(data))
            if m:  # custom error selector → name via the ABIs of our contracts
                name = self._error_names().get(m.group(0).lower())
                if name:
                    return name
            text = str(e)
            # matches both `custom error 'Name('` and escaped dict-repr variants
            m = re.search(r"custom error\s+\\{0,2}'{0,2}\s*([A-Za-z0-9_]+)\(", text)
            if m:
                return m.group(1)
            m = re.search(r"execution reverted:?\s*(.+)", text)
            return (m.group(1) if m else text).strip()[:180]

    def _error_names(self) -> dict:
        """selector -> error name across every contract in the manifest."""
        if not hasattr(self, "_err_names"):
            names = {}
            for c in (self.agent_escrow, self.trip_escrow, self.trip_verifier, self.token):
                for item in c.abi:
                    if item.get("type") != "error":
                        continue
                    types = ",".join(p.get("type", "") for p in item.get("inputs", []))
                    names["0x" + keccak(text=f"{item['name']}({types})").hex()[:8]] = item["name"]
            self._err_names = names
        return self._err_names

    def warp(self, seconds: int) -> None:
        """Dev chain: shift time instantly. Real network: the seconds pass in
        real time (the scenario windows are shortened via AGENTS_TESTNET=1)."""
        res = self.w3.provider.make_request("evm_increaseTime", [seconds])
        if "error" in res or "result" not in res:
            print(f"  [time   ] not a dev chain — waiting {seconds} s in real time")
            time.sleep(seconds)
            return
        # eth_call runs against the last MINED block — mine one so the shifted
        # timestamp becomes visible to simulations and view calls
        self.w3.provider.make_request("evm_mine", [])

    def mandate_domain(self) -> dict:
        return {
            "name": self.agent_escrow.functions.NAME().call(),
            "version": self.agent_escrow.functions.VERSION().call(),
            "chainId": self.chain_id,
            "verifyingContract": to_checksum_address(self.agent_escrow.address),
        }

    def record(self, mandate_id: str) -> dict:
        raw = self.agent_escrow.functions.getMandate(mandate_id).call()
        if isinstance(raw, dict):
            return dict(raw)
        fields = ["buyer", "seller", "token", "verifier", "amount", "locked",
                  "scope", "deliverableHash", "expiry", "reviewWindow",
                  "deliveredAt", "deliveredHash", "status", "settlementBlock"]
        return dict(zip(fields, raw))


# ------------------------------------------------------------- mandate files
def write_mandate(path: Path, chain: "Chain", mandate_id: str, mandate: dict,
                  signature: bytes, offer: dict) -> None:
    """The signed mandate is the agent-to-agent message: the buyer's agent drops this
    file, the seller's agent picks it up — same trust model as an AP2 signed cart."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({
        "mandateId": mandate_id,
        "chainId": chain.chain_id,
        "verifyingContract": chain.mandate_domain()["verifyingContract"],
        "mandate": mandate,
        "signature": "0x" + signature.hex(),
        "offer": offer,
    }, indent=2), encoding="utf-8")


def load_mandate(path: str) -> dict:
    return json.loads(Path(path).read_text())
