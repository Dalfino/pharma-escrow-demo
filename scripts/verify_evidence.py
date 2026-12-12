#!/usr/bin/env python3
"""Verify the hash chain of an evidence file produced by make_evidence.py.

Usage: python3 scripts/verify_evidence.py [path/to/evidence-vX.Y.Z.json]
With no argument, verifies the newest docs/evidence/evidence-v*.json so the
command keeps working across version bumps (a hard-coded filename broke CI).
Exit 0 = chain intact; nonzero = tampered / malformed.
"""

import glob
import hashlib
import json
import sys


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def main() -> int:
    if len(sys.argv) > 1:
        path = sys.argv[1]
    else:
        candidates = sorted(glob.glob("docs/evidence/evidence-v*.json"))
        if not candidates:
            print("no evidence file found under docs/evidence/")
            return 2
        path = candidates[-1]
    print(f"verifying: {path}")
    doc = json.load(open(path))
    prev = sha(b"escrow-evidence-v1:genesis")
    for i, entry in enumerate(doc["entries"]):
        blob = json.dumps(entry, sort_keys=True, separators=(",", ":")).encode()
        prev = sha(prev.encode() + sha(blob).encode())
        if prev != doc["chain"][i + 1]:
            print(f"CHAIN BROKEN at entry {i} ({entry.get('type')})")
            return 1
    if prev != doc["head"]:
        print(f"HEAD MISMATCH: computed {prev}, file says {doc['head']}")
        return 1
    print(f"OK: evidence chain intact ({len(doc['entries'])} entries), head = {prev}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
