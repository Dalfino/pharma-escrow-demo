#!/usr/bin/env python3
"""Self-test for the MCP server: spawn it, handshake, list tools, call them.

Proves the escrow speaks MCP without any external dependency — run in CI and
in the README quick-start.
"""

import json
import subprocess
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PY = sys.executable


class Client:
    def __init__(self):
        self.proc = subprocess.Popen(
            [PY, str(ROOT / "mcp" / "server.py")],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            text=True, bufsize=1)
        self.next_id = 0

    def rpc(self, method: str, params=None) -> dict:
        self.next_id += 1
        req = {"jsonrpc": "2.0", "id": self.next_id, "method": method}
        if params is not None:
            req["params"] = params
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        assert line.strip(), f"empty response for {method}"
        resp = json.loads(line)
        assert resp.get("id") == self.next_id, f"id mismatch on {method}"
        return resp

    def close(self):
        self.proc.terminate()


def main() -> None:
    c = Client()
    ok = []

    r = c.rpc("initialize", {"protocolVersion": "2025-03-26",
                             "capabilities": {},
                             "clientInfo": {"name": "selftest", "version": "0"}})
    assert r["result"]["serverInfo"]["name"] == "pharma-escrow-mcp"
    ok.append(("initialize", r["result"]["serverInfo"]))
    # notifications need no reply; send initialized then a live ping
    c.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method":
                                   "notifications/initialized"}) + "\n")
    c.proc.stdin.flush()
    r = c.rpc("ping")
    assert r["result"] == {}
    ok.append(("ping", True))

    r = c.rpc("tools/list")
    tools = [t["name"] for t in r["result"]["tools"]]
    assert len(tools) >= 7, f"expected >=7 tools, got {tools}"
    ok.append(("tools/list", tools))

    r = c.rpc("tools/call", {"name": "escrow_manifest"})
    manifest = json.loads(r["result"]["content"][0]["text"])
    ok.append(("escrow_manifest", manifest.get("chainId"), manifest.get("tokenKind")))

    r = c.rpc("tools/call", {"name": "escrow_accounts"})
    accounts = json.loads(r["result"]["content"][0]["text"])
    assert all(("privateKey" not in k) and ("pk" not in k) for k in [str(accounts)]), \
        "MCP must never leak private keys"
    ok.append(("escrow_accounts", f"{len(accounts)} roles, addresses only"))

    r = c.rpc("tools/call", {"name": "x402_status"})
    x = json.loads(r["result"]["content"][0]["text"])
    ok.append(("x402_status", x.get("run", x.get("error", "?"))))

    r = c.rpc("tools/call", {"name": "transcript_summary"})
    tr = json.loads(r["result"]["content"][0]["text"])
    ok.append(("transcript_summary", "ok" if "error" not in tr else tr["error"]))

    r = c.rpc("tools/call", {"name": "list_mandates"})
    lm = json.loads(r["result"]["content"][0]["text"])
    ok.append(("list_mandates", lm.get("count", lm.get("error", 0))))

    r = c.rpc("tools/call", {"name": "network_status"})
    ns = json.loads(r["result"]["content"][0]["text"])
    ok.append(("network_status", ns.get("block", ns.get("error"))))

    r = c.rpc("tools/call", {"name": "mandate_details",
                             "arguments": {"mandate_id": "0xdeadbeef"}})
    md = json.loads(r["result"]["content"][0]["text"])
    assert "error" in md, "unknown mandate must return an error, not a leak"
    ok.append(("mandate_details(unknown)", "error returned"))

    c.close()
    print("== MCP SELFTEST PASS ==")
    for row in ok:
        print("  ✓", *row)


if __name__ == "__main__":
    main()
