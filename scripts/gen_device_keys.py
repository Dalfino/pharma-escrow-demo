#!/usr/bin/env python3
"""Generate P-256 device keypairs for the demo sensor panel (ATECC608B stand-in).

In production each sensor MCU holds its P-256 private key inside an ATECC608B
secure element; the chip never exports it and signs SHA-256 digests on demand.
This script emulates that: it writes devices.json with one keypair per sensor —
the public keys go to deploy.js (registered on-chain in the escrow constructor),
the private keys stay local (gitignored) and are used by simulate-iot.py to sign
readings exactly like the chip would.

Output (devices.json, gitignored):
  { "devices": [ {"index": 0, "privHex": "...", "qxHex": "...", "qyHex": "..."} ] }
"""

import json
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric import ec

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "devices.json"


def main() -> int:
    if OUT.exists():
        print(f"devices.json already exists — keeping existing keys ({OUT})")
        return 0
    devices = []
    for i in range(3):
        key = ec.generate_private_key(ec.SECP256R1())
        nums = key.public_key().public_numbers()
        priv = key.private_numbers().private_value
        devices.append({
            "index": i,
            "privHex": f"{priv:064x}",
            "qxHex": f"{nums.x:064x}",
            "qyHex": f"{nums.y:064x}",
        })
    OUT.write_text(json.dumps({"schema": "device-keys/1", "devices": devices}, indent=2))
    print(f"wrote {OUT} (3 P-256 device keypairs; PRIVATE — gitignored)")
    for d in devices:
        print(f"  device {d['index']}: qx=0x{d['qxHex'][:16]}… qy=0x{d['qyHex'][:16]}…")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
