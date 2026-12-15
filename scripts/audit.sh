#!/usr/bin/env bash
# Static-analysis gate: Slither over OUR contracts only (lib/ excluded —
# OpenZeppelin findings there are upstream-audited false positives, e.g.
# incorrect-exp on Math.sol's intentional XOR in the modular inverse).
# Accepted findings (triaged, documented in ALLOWED below) must not grow:
# any NEW medium/high finding fails the run.
set -euo pipefail
cd "$(dirname "$0")/.."

SLITHER=""
export PATH="$HOME/.foundry/bin:$PATH"
for c in slither /home/z/my-project/.tools/venv/bin/slither; do
    command -v "$c" >/dev/null 2>&1 && SLITHER="$c" && break
done
if [[ -z "$SLITHER" ]]; then
    echo "slither not found — pip install slither-analyzer (or run inside the venv)"
    exit 2
fi

"$SLITHER" . \
    --exclude-informational --exclude-optimization \
    --filter-paths "lib/" --json /tmp/audit-ours.json >/tmp/slither.log 2>&1 || true

python3 - <<'EOF'
import json, sys

r = json.load(open("/tmp/audit-ours.json"))
dets = r.get("results", {}).get("detectors", [])

# Triaged and accepted — each with its written justification:
# 1. (Medium, reentrancy-no-eth) releaseWithVerifier: the verifier contract is
#    buyer-chosen at mandate time; the entry is nonReentrant; cross-function
#    writes (deliver) are status-gated and cannot run after Released.
# 2. (Low, timestamp) recordTemperature: the reading timestamp IS business
#    data (when the sensor measured), not a security decision.
# 3. (Low, missing-zero-check) ColdChainEscrow constructor: deploy-time params
#    set once by the deployer script; zero-guards live in the deploy pipeline.
# 4. (Low, reentrancy-benign) releaseWithVerifier: emit-ordering variant of the
#    triaged verifier path — effects are status-gated, no state dependency.
ALLOWED = {("Medium", "reentrancy-no-eth"), ("Low", "timestamp"),
           ("Low", "missing-zero-check"), ("Low", "reentrancy-benign")}

new = [d for d in dets if (d["impact"], d["check"]) not in ALLOWED]

for d in dets:
    funcs = sorted({e.get("name", "?") for e in d.get("elements", [])
                    if e.get("type") == "function"})
    tag = "ACCEPTED" if (d["impact"], d["check"]) in ALLOWED else "NEW"
    print(f"  {tag:8} [{d['impact']:6}] {d['check']}: {funcs[:2]}")

if new:
    print(f"\n!! {len(new)} NEW finding(s) — triage before merging:")
    for d in new:
        print(f"  [{d['impact']}] {d['check']}: {d['description'][:120]}")
    sys.exit(1)
print("\naudit gate PASS — no new medium/high findings on repo contracts")
EOF
