# Device-key registration ceremony (v1.0 hardware slice)

How a shipment sensor's P-256 key goes from a secure element to a binding the
on-chain escrow will trust — and what the demo emulates today versus what real
hardware changes.

## The trust question

`ColdChainEscrow.recordTemperature` accepts a reading only if it verifies a
P-256 signature against the public key bound to `msg.sender`'s sensor address
at construction time (`deviceQx[sensor] / deviceQy[sensor]`). So the payment
hinges on one question: **why should the chain believe this public key belongs
to that physical box?** The ceremony below is the answer.

## What the hardware guarantees (and what it does not)

With an ATECC608B on the sensor board:

- The private key is generated **inside** the chip (GenKey into a locked slot);
  it is never exportable, so firmware compromise cannot leak it, and cloning a
  board means cloning the chip — the counterfeiter can read the *public* key
  but cannot produce signatures with it.
- The chip signs SHA-256 digests on demand (`Sign` in non-replay mode): exactly
  the digest scheme the contract re-derives
  (`sha256(abi.encode(sensor, tempMilliC, deviceTimestamp, readingIndex))`).
- What the chip does NOT guarantee: which *board* it is soldered into, or that
  the firmware reading the NTC is honest. The binding ceremony is what links
  chip ↔ sensor address ↔ shipment; firmware honesty is a separate (documented)
  assumption — see README "Honest weaknesses".

## The ceremony, step by step

1. **Device announces itself.** On boot the firmware prints one identity line
   over serial: `{"identity":true,"serial":"ATECC-…","pubkey":"0x<qx><qy>"}`.
   With the ATECC608B the key is *read from the chip's locked slot* — for the
   software fallback it is derived from the NVS key (`uECC_compute_public_key`).
2. **Validation.** `scripts/register_device.py` checks the point is a real
   secp256r1 curve point (`EllipticCurvePublicKey.from_encoded_point`), ties it
   to the sensor EOA address, and records serial + source (`chip`/`emulated`).
3. **Manufacturer root signature.** The MFR key (`DEVICE_MFR_KEY`, falling back
   to `SEPOLIA_PRIVATE_KEY`) signs `keccak(canonical registry)`; the signature
   is stored **in** the registry, so the audit trail is self-contained:
   `deploy/device-registry.json` → `--verify` re-checks it any time.
4. **On-chain binding.** `scripts/deploy.js` passes each sensor's `qx/qy` into
   the `ColdChainEscrow` constructor — the binding becomes immutable chain
   state. (Emulated path: `gen_device_keys.py` produces `devices.json`.)

```bash
# emulated (no hardware):
python3 scripts/gen_device_keys.py
python3 scripts/register_device.py && python3 scripts/register_device.py --verify

# real chip: capture the firmware's serial output, then:
python3 scripts/register_device.py --from-chip identity.jsonl \
    --sensor 0x534b… 0x81df… 0xD695…
```

## Why the digest is CI-verified

The firmware's 128-byte pre-hash buffer and the contract's `abi.encode` must
agree **byte-for-byte**, or every reading reverts `BadDeviceSignature`. Rather
than trusting two implementations to stay in sync,
`firmware/esp32-atecc608/src/digest.h` is the single source of truth for both:
the ESP32 sketch includes it, and `firmware/host_tests/digest_selftest.c`
compiles it natively and compares against `eth_abi` + `hashlib`
(`scripts/verify_firmware_digest.py`, a CI step). Vectors cover a positive
temp, a negative temp (int256 two's complement), extreme timestamp/index, and
both low-s paths (fold + passthrough).

## Known gaps (honest)

- **Deploy-time binding only.** The constructor takes the panel as fixed
  arguments; there is no on-chain rotation or revocation yet. A compromised
  device key means redeploying the escrow. v1.0 plan: an on-chain registry
  (`registerDevice(sensor, qx, qy, mfrSig)` gated by the MFR root) so bindings
  and rotations are themselves transactions with events.
- **The demo's "MFR key" is the deployer key.** Real deployment: an offline
  manufacturer root, the device registry signed there, public key of the root
  baked into the contract.
- **Serial numbers are asserted, not attested.** ATECC608B has a real
  serial (`Read` of config bytes); the ceremony should read it from the chip
  and include it in the signed registry — the firmware prints
  `DEVICE_SERIAL` as a stand-in.
- **Firmware honesty.** Signed readings prove *which device* claims a
  temperature, not that the NTC was wired to the cargo. Tamper-evident packing
  and a trusted sensor layout remain physical-world problems.
