#!/usr/bin/env python3
"""IoT temperature simulator (oracle) for the ColdChainEscrow demo.

Reads the deployment manifest at deploy/latest.json (written by scripts/deploy.js)
— no copy-pasting contract addresses. Settles in USDC (6 decimals), records
temperatures in milli-degrees Celsius (1 degC = 1000), and demonstrates the
settlement rules end to end: approve -> fund -> readings -> end trip.

Environment overrides (all optional):
  DEMO_READINGS    number of readings (default 10)
  DEMO_INTERVAL    seconds between readings (default 3)
  DEMO_BREACH      1 = inject an out-of-band reading (default, shows refund)
                   0 = all readings in band (shows release + certificate mint)
  ORACLE_PRIVATE_KEY  oracle signer key; defaults to the well-known Hardhat
                      account #2 key (LOCAL DEMO ONLY — set a real key for testnets)
"""

import json
import os
import random
import time
from pathlib import Path

from web3 import Web3

ROOT = Path(__file__).resolve().parent.parent
MANIFEST_PATH = ROOT / "deploy" / "latest.json"

DEMO_READINGS = int(os.environ.get("DEMO_READINGS", "10"))
DEMO_INTERVAL = float(os.environ.get("DEMO_INTERVAL", "3"))
DEMO_BREACH = os.environ.get("DEMO_BREACH", "1") == "1"
TRIP_AMOUNT = 1000 * 10**6  # 1,000 USDC (6 decimals)
TRIP_DURATION = 3600        # seconds
DEGREE = 1000               # 1 degC in milli-degrees

# Hardhat default account #2 — publicly known dev key, local node only.
FALLBACK_LOCAL_KEY = "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a"

if not MANIFEST_PATH.exists():
    raise SystemExit("deploy/latest.json not found — run `make demo` or scripts/deploy.js first.")
manifest = json.loads(MANIFEST_PATH.read_text())

RPC_URL = os.environ.get("RPC_URL", "http://127.0.0.1:8545")
w3 = Web3(Web3.HTTPProvider(RPC_URL))
assert w3.is_connected(), f"Cannot connect to node at {RPC_URL}"

escrow = w3.eth.contract(address=manifest["contracts"]["escrow"]["address"], abi=manifest["contracts"]["escrow"]["abi"])
token = w3.eth.contract(address=manifest["contracts"]["token"]["address"], abi=manifest["contracts"]["token"]["abi"])

oracle_key = os.environ.get("ORACLE_PRIVATE_KEY", FALLBACK_LOCAL_KEY)
oracle_account = w3.eth.account.from_key(oracle_key)

buyer = w3.eth.accounts[0]  # unlocked on the local Hardhat node
print(f"Network: {manifest['network']} (chain {manifest['chainId']})")
print(f"Escrow:  {manifest['contracts']['escrow']['address']}")
print(f"Oracle:  {oracle_account.address}")
print(f"Buyer:   {buyer}")


def send_as_oracle(build_fn):
    tx = build_fn().build_transaction({
        "from": oracle_account.address,
        "nonce": w3.eth.get_transaction_count(oracle_account.address),
        "gas": 400_000,
        "gasPrice": w3.to_wei("20", "gwei"),
    })
    signed = oracle_account.sign_transaction(tx)
    tx_hash = w3.eth.send_raw_transaction(signed.raw_transaction)
    return w3.eth.wait_for_transaction_receipt(tx_hash)


def send_as_buyer(build_fn):
    """Unlocked-account call (the Hardhat node auto-signs for its accounts)."""
    tx = build_fn().build_transaction({
        "from": buyer,
        "nonce": w3.eth.get_transaction_count(buyer),
        "gas": 200_000,
        "gasPrice": w3.to_wei("20", "gwei"),
    })
    tx_hash = w3.eth.send_transaction(tx)
    return w3.eth.wait_for_transaction_receipt(tx_hash)


# ---------- 1. buyer funds the escrow ----------
print(f"\nApproving {TRIP_AMOUNT / 1e6:.0f} USDC and starting trip (buyer)...")
send_as_buyer(lambda: token.functions.approve(escrow.address, TRIP_AMOUNT))
receipt = send_as_buyer(lambda: escrow.functions.startTrip(TRIP_AMOUNT, TRIP_DURATION))
print(f"Trip started (funded {TRIP_AMOUNT / 1e6:.0f} USDC). Tx: {receipt.transactionHash.hex()}")

# ---------- 2. sensor readings ----------
print(f"\nRecording {DEMO_READINGS} readings ({DEMO_INTERVAL}s apart)...")
for i in range(DEMO_READINGS):
    if i == 6:
        # precision demo: 8.4 degC — undetectable with whole-degree temps, breach here
        temp = 8_400 if DEMO_BREACH else 8_000
    else:
        temp = random.randint(2 * DEGREE, 8 * DEGREE)  # 2.000-8.000 degC
    receipt = send_as_oracle(lambda: escrow.functions.recordTemperature(temp))
    safe = 2 * DEGREE <= temp <= 8 * DEGREE
    print(f"  reading {i + 1:2d}: {temp / DEGREE:.3f} degC  {'OK' if safe else 'BREACH'}")
    if i < DEMO_READINGS - 1:
        time.sleep(DEMO_INTERVAL)

# ---------- 3. end trip ----------
print("\nEnding trip...")
send_as_oracle(lambda: escrow.functions.endTrip())

if escrow.functions.tempBreached().call():
    print("Result: temperature breach -> 1,000 USDC REFUNDED to buyer.")
elif escrow.functions.timedOut().call():
    print("Result: oracle timeout -> 1,000 USDC REFUNDED to buyer.")
else:
    print("Result: all readings in band -> 1,000 USDC RELEASED to seller.")
    print(f"Evidence commitment: {escrow.functions.evidenceHash().call().hex()}")
    cert = w3.eth.contract(
        address=manifest["contracts"]["certificate"]["address"],
        abi=manifest["contracts"]["certificate"]["abi"],
    )
    if cert.functions.totalMinted().call() > 0:
        print("Compliance certificate NFT minted to buyer (tokenId 0).")

print("Done.")
