#!/usr/bin/env python3
"""Device-key registration ceremony (v1.0 hardware slice, emulated path live).

The chain trusts a P-256 public key only because the deployment bound it to a
sensor address (ColdChainEscrow constructor). This script is the bridge between
a device and that binding — the human-readable, signature-anchored step that
makes "these readings come from THAT chip" auditable:

  1. The device announces itself: identity line from the firmware serial output
     (`{"identity":true,"serial":"ATECC-…","pubkey":"0x…qx…qy"}`) — with the
     ATECC608B the key is READ from the chip's locked slot, never exported.
  2. This script validates the public key is a real secp256r1 point, ties it to
     the sensor address, and records the binding in deploy/device-registry.json.
  3. The manufacturer root key (DEVICE_MFR_KEY, falling back to
     SEPOLIA_PRIVATE_KEY) signs the canonical registry — deploy artifacts carry
     an MFR signature, so a tampered device list is detectable off-chain.

Emulated path (no hardware): --devices devices.json (gen_device_keys.py output).
Real path: --from-chip identity.jsonl (the firmware's serial output, one JSON
line per device). deploy.js still consumes devices.json at deploy time; the
registry is the auditable record that joins the two.

Usage:
  python3 scripts/register_device.py                       # emulated, 3 devices
  python3 scripts/register_device.py --from-chip chip.jsonl
  python3 scripts/register_device.py --verify              # check a registry
"""

import argparse
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

from eth_utils import keccak  # NOT sha3_256 — keccak-256 pads differently

from cryptography.hazmat.primitives.asymmetric import ec
from eth_account import Account
from eth_utils import keccak  # NOT sha3_256 — keccak-256 pads differently

ROOT = Path(__file__).resolve().parent.parent
DEVICES_PATH = ROOT / "devices.json"
REGISTRY_PATH = ROOT / "deploy" / "device-registry.json"


def canonical(entry: dict) -> bytes:
    return json.dumps(entry, sort_keys=True, separators=(",", ":")).encode()


def mfr_account() -> "Account":
    key = os.environ.get("DEVICE_MFR_KEY") or os.environ.get("SEPOLIA_PRIVATE_KEY")
    if not key:
        raise SystemExit("no manufacturer key — set DEVICE_MFR_KEY (or SEPOLIA_PRIVATE_KEY)")
    return Account.from_key(key)


def sign_mfr(payload: bytes) -> str:
    """MFR root signature over keccak(canonical registry) — raw digest signing."""
    acct = mfr_account()
    signed = Account.unsafe_sign_hash(keccak(payload), private_key=acct.key)
    return "0x" + bytes(signed.signature).hex()


def check_point(qx_hex: str, qy_hex: str) -> None:
    qx = int(qx_hex, 16)
    qy = int(qy_hex, 16)
    try:
        ec.EllipticCurvePublicKey.from_encoded_point(
            ec.SECP256R1(), b"\x04" + qx.to_bytes(32, "big") + qy.to_bytes(32, "big"))
    except Exception as e:  # noqa: BLE001 — off-curve or malformed point
        raise SystemExit(f"invalid P-256 public key ({qx_hex[:10]}…): {e}")


def collect(args) -> "list[dict]":
    devices = []
    if args.from_chip:
        for i, line in enumerate(Path(args.from_chip).read_text().splitlines()):
            line = line.strip()
            if not line:
                continue
            j = json.loads(line)
            if "identity" not in j:
                continue  # a reading line, not the identity announcement
            check_point(j["pubkey"][2:66], j["pubkey"][66:130])
            devices.append({"sensor": args.sensor[i] if args.sensor and i < len(args.sensor) else None,
                            "qxHex": j["pubkey"][2:66], "qyHex": j["pubkey"][66:130],
                            "serial": j["serial"], "source": "chip"})
    else:
        data = json.loads((args.devices or DEVICES_PATH).read_text())
        for d in data["devices"]:
            check_point(d["qxHex"], d["qyHex"])
            devices.append({"sensor": None, "qxHex": d["qxHex"], "qyHex": d["qyHex"],
                            "serial": d.get("serial", f"EMULATED-{d['index']:04d}"),
                            "source": "emulated"})
    return devices


def main() -> None:
    ap = argparse.ArgumentParser(description="device-key registration ceremony")
    ap.add_argument("--devices", help="devices.json path (emulated path)")
    ap.add_argument("--from-chip", help="firmware serial capture (identity lines)")
    ap.add_argument("--sensor", nargs="*", help="sensor EOA addresses, panel order")
    ap.add_argument("--verify", action="store_true", help="verify an existing registry")
    args = ap.parse_args()

    if args.verify:
        reg = json.loads(REGISTRY_PATH.read_text())
        want = sign_mfr(canonical(reg["devices"]))
        got = reg["mfrSignature"]
        print(f"registry: {len(reg['devices'])} devices, signed by {reg['mfrAddress']}")
        print("MFR signature:", "VALID" if got == want else "INVALID")
        for d in reg["devices"]:
            print(f"  {d['serial']:<16} {d['source']:<8} qx={d['qxHex'][:18]}…")
        raise SystemExit(0 if got == want else 1)

    devices = collect(args)
    registry = {
        "registeredAt": datetime.now(timezone.utc).isoformat(),
        "mfrAddress": mfr_account().address,
        "devices": devices,
    }
    registry["mfrSignature"] = sign_mfr(canonical(registry["devices"]))
    REGISTRY_PATH.parent.mkdir(parents=True, exist_ok=True)
    REGISTRY_PATH.write_text(json.dumps(registry, indent=2))
    print(f"registered {len(devices)} device(s) → {REGISTRY_PATH.relative_to(ROOT)}")
    for d in devices:
        print(f"  {d['serial']:<16} {d['source']:<8} qx={d['qxHex'][:18]}… "
              f"sensor={d['sensor'] or '(bind at deploy)'}")
    print("MFR-signed. deploy.js binds these public keys in the escrow constructor.")


if __name__ == "__main__":
    main()
