#!/usr/bin/env bash
# Sepolia end-to-end: deploy the full stack with key-based signing, verify the
# sources keylessly on Sourcify, then run the two-agent trade suite against the
# live contracts (real fees, real waits — AGENTS_TESTNET=1 shrinks every window).
#
# Needs in the environment (or scripts/../.env): SEPOLIA_RPC_URL,
# SEPOLIA_PRIVATE_KEY (a THROWAWAY funded key). Everything else is derived:
# agent keyset on first run, device keys, manifest, transcript.
#
#   bash scripts/testnet.sh              # full run
#   SEPOLIA_RPC_URL=... SEPOLIA_PRIVATE_KEY=... bash scripts/testnet.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [ -f .env ]; then
  # shellcheck disable=SC1091
  set -a; . ./.env; set +a
fi
: "${SEPOLIA_RPC_URL:?set SEPOLIA_RPC_URL (e.g. https://ethereum-sepolia-rpc.publicnode.com)}"
: "${SEPOLIA_PRIVATE_KEY:?set SEPOLIA_PRIVATE_KEY — a throwaway, FUNDED Sepolia key}"

export RPC_URL="$SEPOLIA_RPC_URL"
export AGENTS_TESTNET=1

echo "== [1/4] device keys (P-256, the ATECC608B stand-ins)"
if [ ! -f devices.json ]; then
  python3 scripts/gen_device_keys.py
fi

echo "== [2/4] deploy (Hardhat, network sepolia)"
npx hardhat run scripts/deploy.js --network sepolia

echo "== [3/4] Sourcify verification (no API key; off-chain, retryable — never fatal)"
python3 scripts/verify_sourcify.py \
  || python3 scripts/verify_blockscout.py \
  || echo "!! both verifiers failed — contracts are LIVE but unverified; rerun scripts/verify_sourcify.py later (off-chain, retryable, free)"

echo "== [4/4] two-agent trade suite on the live chain"
python3 scripts/agents/run_agents.py
cp deploy/agents-transcript.json deploy/agents-transcript-testnet.json

# survive the machine: the signing keys + bound device keys are NOT in git
mkdir -p deploy/testnet-artifacts
cp -f deploy/latest.json deploy/testnet-keys.json devices.json deploy/devices.snapshot.json \
      deploy/device-registry.json deploy/agents-transcript-testnet.json deploy/testnet-artifacts/ 2>/dev/null || true

echo
echo "Done. Addresses: deploy/latest.json · transcript: deploy/agents-transcript-testnet.json · artifacts: deploy/testnet-artifacts/"
