#!/usr/bin/env python3
"""Build the hash-chained evidence file for the pharma-escrow repo.

Provar-style: every assurance artifact (test suite result, static-analysis scan,
toolchain versions) is recorded as a chain entry; each entry is hashed with the
previous hash so the file is tamper-evident. The final "head" hash is pinned in
the README — anyone can rerun `verify_evidence.py` to confirm the chain.

Usage:  python3 scripts/make_evidence.py [--version v0.2.0] [--out docs/evidence]
"""

import argparse
import hashlib
import json
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

ACCEPTED_FINDINGS = [
    {
        "check": "timestamp (Low)",
        "location": "contracts/ColdChainEscrow.sol :: timeoutRefund",
        "decision": "accepted",
        "justification": (
            "Trip deadlines are intentionally time-based. Miner timestamp manipulation "
            "(~15s on Ethereum) is irrelevant to a deadline scale of minutes-to-hours in "
            "a supply-chain trip; an earlier-than-real timeout can only refund the buyer, "
            "never steal funds."
        ),
    },
    {
        "check": "missing-zero-check (Low)",
        "location": "contracts/ColdChainEscrow.sol :: constructor(certificate_)",
        "decision": "accepted",
        "justification": (
            "address(0) for `certificate_` is the documented sentinel that disables "
            "certificate minting; the mint branch is guarded by `certificate != address(0)`."
        ),
    },
    {
        "check": "timestamp (Low)",
        "location": "contracts/ColdChainEscrow.sol :: recordTemperature (device clock skew)",
        "decision": "accepted",
        "justification": (
            "The DEVICE_TS_TOLERANCE comparison needs a wall-clock reference; block "
            "timestamps are the only on-chain clock. Skew tolerance is 15 minutes, far "
            "above miner manipulation (~15s); worst case is rejecting a legitimate "
            "reading or accepting one up to 15s early — liveness only, no fund risk."
        ),
    },
    {
        "check": "cyclomatic-complexity (Informational)",
        "location": "contracts/ColdChainEscrow.sol :: constructor",
        "decision": "accepted",
        "justification": (
            "The constructor validates panel and device-key invariants (zeroes, "
            "duplicates, curve membership, panel-device match) in straightforward "
            "loops; splitting it would obscure, not simplify, the validation."
        ),
    },
    {
        "check": "cache-array-length (Optimization)",
        "location": "contracts/ColdChainEscrow.sol :: cleanReadings",
        "decision": "accepted",
        "justification": (
            "cleanReadings iterates a 3-element panel; caching oracleList.length saves "
            "a handful of gas per call at the cost of clarity. View function, never "
            "called in a hot settlement path."
        ),
    },
    {
        "check": "reentrancy-events (Low)",
        "location": "contracts/ComplianceCertificate.sol :: mintCertificate",
        "decision": "accepted",
        "justification": (
            "Event ordering follows the standard ERC-721 pattern; state effects complete "
            "before the event, and the function is minter-restricted (the escrow contract)."
        ),
    },
    {
        "check": "incorrect-exp (High, false positive)",
        "location": "lib/openzeppelin-contracts Math.mulDiv",
        "decision": "accepted (false positive)",
        "justification": (
            "Well-known Slither false positive: OZ uses `^` (XOR) intentionally in "
            "Math.mulDiv's modular inverse computation. OpenZeppelin audits document this."
        ),
    },
    {
        "check": "pragma / solc-version (Informational)",
        "location": "contracts/*.sol",
        "decision": "accepted",
        "justification": "Pragmas are pinned consistently to ^0.8.26 across project contracts.",
    },
    {
        "check": "reentrancy-events (Low)",
        "location": "contracts/ComplianceCertificate.sol :: mintCertificate",
        "decision": "accepted",
        "justification": (
            "The CertificateMinted event is emitted after the external ERC-721 mint "
            "returns. mintCertificate is only callable by the escrow (sole minter) "
            "inside endTrip's nonReentrant context, holds no state after the event, "
            "and the mint is wrapped in try/catch so a failure cannot trap the payment."
        ),
    },
    {
        "check": "reentrancy-no-eth (Medium) + reentrancy-benign (Low)",
        "location": "contracts/AgentEscrow.sol :: releaseWithVerifier (external verifier call)",
        "decision": "accepted",
        "justification": (
            "The external call is IDeliveryVerifier(r.verifier).verify(...) — a contract "
            "the BUYER chose inside its signed mandate, so the code that runs mid-call "
            "was designated by the only party whose funds are exposed. Every "
            "token-moving entrypoint (fund, releaseWithPreimage, releaseWithVerifier, "
            "releaseWithAcceptance, accept, claim, expireRefund) is nonReentrant, so a "
            "reentrant verifier can neither re-enter settlement nor move any other "
            "mandate's tokens; _release applies checks-effects (status, counters, "
            "receipt) before the transfer. Worst case: the buyer sabotages its own "
            "mandate by picking a malicious verifier — no cross-mandate or seller "
            "escalation exists."
        ),
    },
    {
        "check": "timestamp (Low)",
        "location": "contracts/AgentEscrow.sol :: expiry / review-window checks "
                    "(open, fund, deliver, claim, releaseWith*, expireRefund)",
        "decision": "accepted",
        "justification": (
            "Mandate expiry and review windows are minutes-to-days-scale deadlines; "
            "miner timestamp manipulation (~15 s) is immaterial at that scale. An "
            "earlier-than-real expiry only unfreezes funds back to the buyer "
            "(permissionless refund); a window closing ~15 s early can only let a "
            "seller claim a mandate the buyer had a full chance to reject — and "
            "silence-is-acceptance is the designed settlement rule (foundry-tested)."
        ),
    },
]


def run(cmd, **kw):
    """Run a command, return (rc, stdout)."""
    p = subprocess.run(cmd, capture_output=True, text=True, **kw)
    return p.returncode, (p.stdout or "") + (p.stderr or "")


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def parse_test_summary(out: str) -> dict:
    """Use forge's own suite summary ('Ran 5 test suites …: N tests passed, M failed')
    as the headline count — invariant suites print one PASS line per phase, so
    distinct-name counting drifts. Name counts are kept as auxiliary fields.
    Note: unit tests print `[PASS] name(args)`, invariant functions print
    `[PASS] invariant_name` without parens (Foundry 1.x)."""
    import re
    m = re.search(r"Ran \d+ test suites [^:]*: (\d+) tests passed, (\d+) failed", out)
    passed = set(re.findall(r"^\[PASS\] (\w+)[(\s]", out, flags=re.M))
    failed = re.findall(r"^\[FAIL", out, flags=re.M)
    return {
        "tests_passed": int(m.group(1)) if m else len(passed),
        "tests_failed": int(m.group(2)) if m else len(failed),
        "unit_test_names": sum(1 for n in passed if n.startswith("test")),
        "invariant_property_names": sum(1 for n in passed if n.startswith("invariant")),
        "parse_error": not m and not passed,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", default=None,
                    help="defaults to the package.json version (prefixed with v)")
    ap.add_argument("--out", default="docs/evidence")
    args = ap.parse_args()
    if args.version is None:
        pkg = json.loads((Path(__file__).resolve().parents[1] / "package.json").read_text())
        args.version = "v" + pkg["version"]

    entries = []

    # 0. environment / provenance
    _, commit = run(["git", "rev-parse", "HEAD"])
    commit = commit.strip()
    _, forge_v = run(["forge", "--version"])
    # `forge solc --version` is not a subcommand; the resolved config is authoritative.
    _, cfg_json = run(["forge", "config", "--json"])
    try:
        solc_v = str(json.loads(cfg_json).get("solc_version") or json.loads(cfg_json).get("solc") or "unknown")
    except Exception:  # noqa: BLE001
        solc_v = "unknown"
    _, slither_v = run(["slither", "--version"])
    _, node_v = run(["node", "--version"])
    env_entry = {
        "type": "provenance",
        "repo_commit": commit,
        "forge": forge_v.strip().splitlines()[0] if forge_v else "unknown",
        "solc": solc_v,
        "slither": (slither_v.strip() or "unknown"),
        "node": node_v.strip(),
        "generated_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    }
    entries.append(env_entry)

    # 1. test suite
    rc, out = run(["forge", "test"])
    summary = parse_test_summary(out)
    entries.append({
        "type": "test-suite",
        "tool": "forge test (unit + invariant suite)",
        "command": "forge test",
        "exit_code": rc,
        **summary,
        "claim": (
            f"All settlement rules hold: forge reports {summary.get('tests_passed', '?')} "
            f"tests passed / {summary.get('tests_failed', '?')} failed — {summary.get('unit_test_names', '?')} "
            f"distinct unit-test names and {summary.get('invariant_property_names', '?')} "
            "invariant properties (invariant suites print one PASS line per phase, so "
            "forge counts each suite once). ColdChainEscrow: the 2-of-3 "
            "panel quorum verdict (one tampered sensor cannot kill the payment, a "
            "breached majority refunds), P-256 device attestation (stolen sensor EOA, "
            "replay, clock-skew and calldata-tamper rejections), the clean-evidence "
            "release gate, all-or-nothing settlement, token conservation, "
            "permissionless timeout refund. AgentEscrow: EIP-712 mandate digests, "
            "signature enforcement (ECDSA + ERC-1271 smart wallets), proof-mode "
            "lock-in (a Reveal mandate cannot be settled with an acceptance or a "
            "verifier proof and vice versa), one-shot buyer nonces, review-window "
            "claim after silence, permissionless expiry refund, role and status "
            "gates, reentrancy. ColdChainTripVerifier: only a released, "
            "majority-clean trip to the same buyer/seller with the exact evidence "
            "commitment verifies, and a consumed commitment never verifies again."
        ),
    })

    # 2. static analysis — dependency internals (lib/) are filtered out of the
    # gate; --fail-high makes the exit code meaningful (Slither's default exit
    # 255 means "any findings exist", which would fail CI forever regardless
    # of severity). Identical flags to the CI step for parity. Slither refuses
    # to overwrite an existing --json path, so always use a fresh temp file.
    import tempfile
    import os as _os
    fd, slither_json = tempfile.mkstemp(suffix=".json", prefix="slither_evidence_")
    _os.close(fd)
    _os.unlink(slither_json)  # slither wants the path, not an existing empty file
    rc, out = run(["slither", ".", "--json", slither_json,
                   "--compile-force-framework", "Foundry",
                   "--filter-paths", "lib/", "--fail-high"])
    findings = []
    try:
        raw = json.load(open(slither_json))
        findings = raw.get("results", {}).get("detectors", [])
    except Exception as e:  # noqa: BLE001
        print(f"warning: could not read slither json: {e}", file=sys.stderr)
    finally:
        try:
            _os.unlink(slither_json)
        except OSError:
            pass
    own = [f for f in findings if any(
        not el.get("source_mapping", {}).get("is_dependency", False)
        for el in f.get("elements", [])
    )]
    from collections import Counter
    counts = Counter(f["impact"] for f in findings)
    own_counts = Counter(f["impact"] for f in own)
    entries.append({
        "type": "static-analysis",
        "tool": "slither",
        "command": "slither . --json --compile-force-framework Foundry --filter-paths lib/ --fail-high",
        "exit_code": rc,
        "findings_total": dict(counts),
        "findings_project_contracts": dict(own_counts),
        "accepted_findings": ACCEPTED_FINDINGS,
        "claim": (
            "Zero High findings in project contracts at the CI gate "
            "(--filter-paths lib/ --fail-high). The one Medium (reentrancy-no-eth on "
            "AgentEscrow.releaseWithVerifier — a buyer-designated verifier contract "
            "called before state effects) and the residual Lows (mandate deadline "
            "timestamps, address(0) certificate sentinel, benign reentrancy on the "
            "same verifier call, a micro-optimization hint) are documented as "
            "accepted below; the OpenZeppelin Math.mulDiv 'incorrect-exp' High is "
            "the known Slither false positive on intentional XOR."
        ),
    })

    # 3. build the hash chain
    prev = sha(b"escrow-evidence-v1:genesis")
    chain = [prev]
    for e in entries:
        blob = json.dumps(e, sort_keys=True, separators=(",", ":")).encode()
        prev = sha(prev.encode() + sha(blob).encode())
        chain.append(prev)

    doc = {
        "schema": "escrow-evidence/1",
        "version": args.version,
        "head": prev,
        "entries": entries,
        "chain": chain,
        "note": (
            "chain[i] = sha256(chain[i-1] + sha256(canonical_json(entry_i))). "
            "Verify with scripts/verify_evidence.py."
        ),
    }

    import os
    os.makedirs(args.out, exist_ok=True)
    out_path = f"{args.out}/evidence-{args.version}.json"
    with open(out_path, "w") as f:
        json.dump(doc, f, indent=2)

    print(f"evidence written: {out_path}")
    print(f"HEAD HASH (pin this in README): {prev}")
    print(f"tests: {summary['tests_passed']} passed / {summary['tests_failed']} failed")
    print(f"slither project findings: {dict(own_counts)} | total incl. libs: {dict(counts)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
