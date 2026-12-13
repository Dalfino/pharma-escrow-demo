#!/usr/bin/env python3
"""IoT temperature simulator (oracle panel) for the ColdChainEscrow demo (v0.3).

Reads the deployment manifest at deploy/latest.json (written by scripts/deploy.js)
— no copy-pasting contract addresses. Settles in USDC (6 decimals), records
temperatures in milli-degrees Celsius (1 degC = 1000) from a 3-sensor panel, and
demonstrates the quorum settlement rules end to end.

The quorum demo (DEMO_BREACH = number of sensors reporting the breach):
  0  all sensors clean            -> release + compliance certificate NFT
  1  ONE sensor flags a breach    -> STILL RELEASED (tamper-resistance: a single
                                    compromised sensor cannot kill the payment)
  2  TWO sensors flag the breach  -> panel majority breach -> buyer refunded

Environment overrides (all optional):
  DEMO_READINGS    number of reading rounds (default 10)
  DEMO_INTERVAL    seconds between rounds (default 3)
  DEMO_BREACH      0 | 1 | 2   (default 1)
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
DEMO_BREACH = int(os.environ.get("DEMO_BREACH", "1"))
TRIP_AMOUNT = 1000 * 10**6  # 1,000 USDC (6 decimals)
TRIP_DURATION = 3600        # seconds
DEGREE = 1000               # 1 degC in milli-degrees

if not MANIFEST_PATH.exists():
    raise SystemExit("deploy/latest.json not found — run `make demo` or scripts/deploy.js first.")
manifest = json.loads(MANIFEST_PATH.read_text())

RPC_URL = os.environ.get("RPC_URL", "http://127.0.0.1:8545")
w3 = Web3(Web3.HTTPProvider(RPC_URL))
assert w3.is_connected(), f"Cannot connect to node at {RPC_URL}"

escrow = w3.eth.contract(address=manifest["contracts"]["escrow"]["address"], abi=manifest["contracts"]["escrow"]["abi"])
token = w3.eth.contract(address=manifest["contracts"]["token"]["address"], abi=manifest["contracts"]["token"]["abi"])

# The Hardhat node unlocks all its accounts, so the panel signs via eth_sendTransaction —
# no private keys needed anywhere in the demo (they come straight from the manifest).
sensors = manifest["accounts"]["oracles"]
buyer = w3.eth.accounts[0]  # deployer = buyer (contract constructor sender)
print(f"Network: {manifest['network']} (chain {manifest['chainId']})")
print(f"Escrow:  {manifest['contracts']['escrow']['address']}")
print(f"Panel:   {', '.join(sensors)}")
print(f"Buyer:   {buyer}")


def send(build_fn, from_addr):
    """Unlocked-account call (the Hardhat node auto-signs for its accounts)."""
    tx = build_fn().build_transaction({
        "from": from_addr,
        "nonce": w3.eth.get_transaction_count(from_addr),
        "gas": 400_000,
        "gasPrice": w3.to_wei("20", "gwei"),
    })
    return w3.eth.wait_for_transaction_receipt(w3.eth.send_transaction(tx))


# ---------- 1. buyer funds the escrow ----------
print(f"\nApproving {TRIP_AMOUNT / 1e6:.0f} USDC and starting trip (buyer)...")
send(lambda: token.functions.approve(escrow.address, TRIP_AMOUNT), buyer)
receipt = send(lambda: escrow.functions.startTrip(TRIP_AMOUNT, TRIP_DURATION), buyer)
print(f"Trip started (funded {TRIP_AMOUNT / 1e6:.0f} USDC). Tx: {receipt.transactionHash.hex()}")

# ---------- 2. sensor readings (round-robin across the panel) ----------
breaching = set(range(len(sensors))) if DEMO_BREACH >= len(sensors) else set(
    list(range(len(sensors) - DEMO_BREACH, len(sensors)))
)
print(f"\nRecording {DEMO_READINGS} rounds x {len(sensors)} sensors "
      f"({DEMO_INTERVAL}s apart; breaching sensors: {sorted(i + 1 for i in breaching) or 'none'})...")
for i in range(DEMO_READINGS):
    for si, sensor in enumerate(sensors):
        if i == 6 and si in breaching:
            # precision demo: 8.4 degC — undetectable with whole-degree temps
            temp = 8_400
        else:
            temp = random.randint(2 * DEGREE, 8 * DEGREE)
        send(lambda: escrow.functions.recordTemperature(temp), sensor)
        safe = 2 * DEGREE <= temp <= 8 * DEGREE
        print(f"  round {i + 1:2d} sensor{si + 1}: {temp / DEGREE:.3f} degC  {'OK' if safe else 'BREACH'}")
    if i < DEMO_READINGS - 1:
        time.sleep(DEMO_INTERVAL)

# ---------- 3. end trip ----------
print("\nEnding trip (sensor1 closes)...")
send(lambda: escrow.functions.endTrip(), sensors[0])

breached_sensors = escrow.functions.breachedSensors().call()
panel_count = escrow.functions.oracleCount().call()
if escrow.functions.timedOut().call():
    print("Result: oracle panel timed out -> 1,000 USDC REFUNDED to buyer.")
elif escrow.functions.majorityBreached().call():
    print(f"Result: panel majority breach ({breached_sensors}/{panel_count} sensors) "
          "-> 1,000 USDC REFUNDED to buyer.")
else:
    print(f"Result: clean panel majority ({breached_sensors}/{panel_count} breached sensors only) "
          "-> 1,000 USDC RELEASED to seller.")
    if breached_sensors > 0:
        print("       Tamper-resistance proven: the compromised minority could not kill the payment.")
    print(f"Evidence commitment: {escrow.functions.evidenceHash().call().hex()}")
    cert = w3.eth.contract(
        address=manifest["contracts"]["certificate"]["address"],
        abi=manifest["contracts"]["certificate"]["abi"],
    )
    if cert.functions.totalMinted().call() > 0:
        print("Compliance certificate NFT minted to buyer (tokenId 0).")

print("Done.")
