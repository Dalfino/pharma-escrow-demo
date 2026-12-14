#!/usr/bin/env bash
# Agent-to-agent trade demo (v0.5): node -> deploy -> two scripted agents trading
# through AgentEscrow across seven scenarios.
#   scripts/agents.sh          headless: runs all scenarios, then exits (CI-friendly)
#   scripts/agents.sh --keep   keeps the dashboard server running (Ctrl+C stops)
# Env: AGENTS_TRIP_BREACH=0|1|2 selects the simulated trip verdict (default 1 =
# minority breach; the verifier-mode invoice still settles).
set -euo pipefail
cd "$(dirname "$0")/.."

KEEP=0
[ "${1:-}" = "--keep" ] && KEEP=1

echo "== [1/5] dependencies =="
[ -d node_modules ] || npm install --no-audit --no-fund
python3 -c "import web3, cryptography" 2>/dev/null || pip install -r requirements.txt

echo "== [2/5] starting local Hardhat node =="
npx hardhat node > /tmp/hh-node.log 2>&1 &
NODE_PID=$!
cleanup() { kill "$NODE_PID" 2>/dev/null || true; [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null || true; }
trap cleanup EXIT

for i in $(seq 1 30); do
  curl -s -X POST -H "Content-Type: application/json" \
    --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
    http://127.0.0.1:8545 > /dev/null 2>&1 && break
  sleep 0.5
  [ "$i" = 30 ] && { echo "Hardhat node failed to start"; tail -20 /tmp/hh-node.log; exit 1; }
done
echo "node up (pid $NODE_PID)"

echo "== [3/5] deploying contracts (device keys + manifest) =="
python3 scripts/gen_device_keys.py
npx hardhat run scripts/deploy.js --network localhost

echo "== [4/5] two scripted agents trading through AgentEscrow =="
python3 scripts/agents/run_agents.py

echo "== [5/5] dashboard =="
python3 -m http.server 8080 --bind 127.0.0.1 > /dev/null 2>&1 &
SERVER_PID=$!
sleep 1
echo ""
echo "Dashboard: http://127.0.0.1:8080/frontend/index.html"

if [ "$KEEP" = 1 ]; then
  echo "Serving dashboard — press Ctrl+C to stop."
  wait "$SERVER_PID"
else
  echo "Headless run complete."
fi
