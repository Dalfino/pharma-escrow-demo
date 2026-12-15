#!/usr/bin/env python3
"""MCP (Model Context Protocol) server for the pharma-escrow stack.

Exposes the deployed escrow to ANY MCP client (Claude, Cursor, any LLM agent)
over stdio JSON-RPC. READ-ONLY BY DESIGN: every tool either reads repo state
(manifest, transcripts, mandate files) or performs eth_call view queries —
the server never holds a signing key and cannot move money. Write paths live
in scripts/agents/*, which require explicit keyset access.

Run:  python3 mcp/server.py           (stdio; connect from any MCP client)
Test: python3 mcp/selftest.py
"""

import json
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SERVER_VERSION = "0.7.0"
PROTOCOL_VERSION = "2025-03-26"

MANIFEST = ROOT / "deploy" / "latest.json"
KEYSET = ROOT / "deploy" / "testnet-keys.json"
TRANSCRIPT = ROOT / "deploy" / "agents-transcript-testnet.json"
X402 = ROOT / "deploy" / "x402-transcript.json"
MANDATES = ROOT / "deploy" / "agents" / "mandates"


def tool(name, desc, props=None, required=None):
    return {"name": name, "description": desc,
            "inputSchema": {"type": "object",
                            "properties": props or {},
                            "required": required or []}}


TOOLS = [
    tool("escrow_manifest",
         "Deployment manifest of the pharma-escrow stack: contract addresses, "
         "chain id, token rail (mock/x402), deployment time."),
    tool("escrow_accounts",
         "The agent account addresses (buyer, seller, sensors, deployer) from "
         "the deployment keyset. Addresses only — never private keys."),
    tool("transcript_summary",
         "The two-agent trade-suite transcript: scenario verdicts, settlement "
         "blocks, release/refund totals."),
    tool("x402_status",
         "The x402 purchase transcript: challenge, settlement tx, replay-attack "
         "refusal. Empty if the x402 demo has not run on this deployment."),
    tool("mandate_details",
         "Full EIP-712 mandate file (id, mode, amount, deadline, sensor panel, "
         "offer) for one mandate id (hex, 0x-prefixed).",
         {"mandate_id": {"type": "string", "description": "mandate id, 0x-hex"}},
         ["mandate_id"]),
    tool("network_status",
         "Live network facts for the configured RPC: latest block, base fee, "
         "burner balance. Read-only eth_getBlock/eth_getBalance."),
    tool("list_mandates",
         "All mandate files currently on disk for this deployment (ids, sizes)."),
]

RPC_URL = os.environ.get("RPC_URL", "https://ethereum-sepolia-rpc.publicnode.com")


def load_json(p: Path, default=None):
    try:
        return json.loads(p.read_text())
    except Exception:  # noqa: BLE001
        return default


def call_tool(name: str, args: dict) -> str:
    if name == "escrow_manifest":
        m = load_json(MANIFEST)
        if not m:
            return json.dumps({"deployed": False,
                               "hint": "no deploy/latest.json — run make testnet or "
                                       "SEPOLIA_RPC_URL=… SEPOLIA_PRIVATE_KEY=… bash scripts/testnet.sh"})
        c = m.get("contracts", {})
        return json.dumps({
            "deployed": m.get("deployedAt") != "smoke",
            "deployedAt": m.get("deployedAt"),
            "chainId": m.get("chainId"), "network": m.get("network"),
            "tokenKind": m.get("tokenKind"),
            "addresses": {k: v.get("address") for k, v in c.items()},
            "minReadings": m.get("minReadings"),
            "maxTripDuration": m.get("maxTripDuration"),
        })
    if name == "escrow_accounts":
        ks = load_json(KEYSET)
        if not ks:
            return json.dumps({"error": "no keyset on disk"})
        return json.dumps({role: a.get("address")
                           for role, a in ks.get("accounts", {}).items()})
    if name == "transcript_summary":
        tr = load_json(TRANSCRIPT)
        if not tr:
            return json.dumps({"error": "no transcript — run the suite first"})
        scen = [{"id": s.get("id"), "verdict": s.get("verdict"),
                 "claim": s.get("claim"), "note": s.get("note")}
                for s in tr.get("scenarios", [])]
        return json.dumps({"what": tr.get("what"), "scenarios": scen,
                           "totals": tr.get("totals")}, default=str)
    if name == "x402_status":
        x = load_json(X402)
        if not x:
            return json.dumps({"run": False,
                               "hint": "no x402 transcript — run python3 x402/demo.py"})
        return json.dumps(x)
    if name == "mandate_details":
        mid = (args.get("mandate_id") or "").lower()
        if not mid.startswith("0x"):
            return json.dumps({"error": "mandate_id must be 0x-hex"})
        for f in MANDATES.glob("*.json"):
            d = load_json(f)
            if d and d.get("mandateId", "").lower() == mid:
                return json.dumps(d, default=str)
        return json.dumps({"error": f"mandate {mid[:14]}… not found on disk"})
    if name == "list_mandates":
        files = sorted(p.name for p in MANDATES.glob("*.json")) if MANDATES.exists() else []
        return json.dumps({"count": len(files), "files": files})
    if name == "network_status":
        try:
            sys.path.insert(0, str(ROOT / "scripts"))
            from web3 import Web3
            w3 = Web3(Web3.HTTPProvider(RPC_URL, request_kwargs={"timeout": 15}))
            blk = w3.eth.get_block("latest")
            out = {"chainId": w3.eth.chain_id, "block": blk["number"],
                   "baseFeeGwei": (blk["baseFeePerGas"] / 1e9)
                   if "baseFeePerGas" in blk else None, "rpc": RPC_URL}
            burner = None
            m = load_json(MANIFEST) or {}
            if m.get("deployer"):
                burner = m["deployer"]
            if burner:
                out["deployerBalance"] = w3.from_wei(
                    w3.eth.get_balance(burner), "ether")
            return json.dumps(out, default=str)
        except Exception as e:  # noqa: BLE001
            return json.dumps({"error": f"RPC unreachable: {str(e)[:120]}",
                               "rpc": RPC_URL})
    return json.dumps({"error": f"unknown tool {name}"})


def handle(req: dict) -> "dict | None":
    method = req.get("method", "")
    rid = req.get("id")
    if method == "initialize":
        return {"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "pharma-escrow-mcp", "version": SERVER_VERSION}}}
    if method.startswith("notifications/"):
        return None
    if method == "ping":
        return {"jsonrpc": "2.0", "id": rid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}}
    if method == "tools/call":
        p = req.get("params") or {}
        text = call_tool(p.get("name", ""), p.get("arguments") or {})
        return {"jsonrpc": "2.0", "id": rid, "result": {
            "content": [{"type": "text", "text": text}]}}
    if rid is not None:
        return {"jsonrpc": "2.0", "id": rid, "error": {
            "code": -32601, "message": f"method not found: {method}"}}
    return None


def main() -> None:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            continue
        resp = handle(req)
        if resp is not None:
            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
