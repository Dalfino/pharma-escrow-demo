# Pharma Cold-Chain Micro-Escrow — v0.4

A proof-of-concept for **IoT-triggered DeFi escrow**: temperature telemetry from a
panel of pharmaceutical shipment sensors controls whether a stablecoin payment is
released or refunded — with a **2-of-3 quorum verdict**, **P-256 device attestation**
(the ATECC608B digest scheme, verified on-chain), and an **ML-DSA-signed (FIPS 204,
post-quantum) evidence pack**. Built to showcase my transition from **IoT & Data
Engineering** into **Real-World Asset (RWA) Tokenization** in banking.

![Demo](demo.gif)

## What v0.4 claims (with receipts)

| Claim | Receipt |
|---|---|
| **A stolen sensor EOA cannot forge readings**: every reading must carry a valid P-256 signature from the sensor's registered device key over `sha256(abi.encode(sensor, temp, deviceTimestamp, readingIndex))` — the ATECC608B digest scheme | Unit tests `test_StolenSensorEoaCannotForgeReadings` (wrong key + calldata-tamper), `test_ReplayedSignatureRejectedByReadingIndex`, `test_DeviceTimestampSkewReverts`; verified live: 30/30 device-signed readings accepted on-chain (OpenZeppelin P256, Solidity fallback — no precompile needed) |
| **A chatty compromised sensor cannot back the evidence**: release requires ≥ `minReadings` readings from NON-breached sensors (aggregate counting was v0.3's hole) | Unit test `test_ChattyCompromisedSensorCannotBackEvidence` (17 readings from a breached sensor, release still correctly reverts) + invariant `noReleaseWithoutCleanEvidence` |
| **One tampered sensor cannot kill the payment**: the verdict is a strict panel majority (2-of-3) | Unit test `test_OneTamperedSensorCannotKillPayment` + invariant `ghostSync` — verified live with `DEMO_BREACH=1` |
| A **breached majority refunds** the buyer — all-or-nothing settlement | Unit test + live demo (`DEMO_BREACH=2` → refund) |
| A silent oracle panel can never lock funds: **permissionless timeout refund** past the deadline | Unit test + invariant `pastDeadlineIsAlwaysRefundable` |
| Token conservation — no partial release, no leaks | Invariant `tokenConservation` (10M USDC conserved across all call sequences) |
| Reentrancy-safe settlement (CEI + `ReentrancyGuard`) | Reentrant-token unit test |
| 8.4 °C breaches are detected (milli-degree temps, not whole degrees) | Boundary unit tests at 1999/2000/8000/8001 milli-°C |
| Every reading extends an on-chain keccak **evidence hash chain** — sensor-attributed | `evidenceHash` chain reconstruction matches on-chain commitment **byte-for-byte** over 30 live readings |
| The off-chain evidence pack is **ML-DSA-44 signed (FIPS 204, post-quantum)** and tamper-evident | `make_pack.py` + `verify_pack.py`; forged single-reading pack fails verification (tamper test) |
| Clean delivery mints an **ERC-721 compliance certificate** anchored to the evidence commitment | Unit test + live demo (all three quorum scenarios) |
| Static analysis gate: **zero High/Medium findings** in project contracts | Slither `--filter-paths lib/ --fail-high`, triage in the evidence file |
| 29 tests pass on every push | CI (`forge test`: 23 unit + 6 invariants, ~8k fuzz calls/run) |
| ethers v6 toolchain (`@nomicfoundation/hardhat-toolbox`) | `package.json`, ethers 6.17 pinned via toolbox |

**Evidence file:** [docs/evidence/evidence-v0.4.0.json](docs/evidence/evidence-v0.4.0.json) —
tamper-evident hash chain over the test-suite result and the Slither scan.
Head hash (pin):

```
859176221f02d65b1499356d23cbc312ae039c1c7e90d1b18e88556acc57c243
```

Verify it yourself: `python3 scripts/verify_evidence.py`

**Evidence pack** (per trip): [evidence_pqc/pack.json](evidence_pqc/pack.json) — the
full 30-reading log reconstructed from chain events, its hash chain reproducing the
on-chain commitment exactly, signed with ML-DSA-44 (OpenSSL 3.5+, 2420-byte signature).
Verify: `python3 scripts/verify_pack.py` (needs the local node up) or with `--skip-rpc`.

## What it does

1. `make demo` starts a local chain, generates **P-256 device keys** (ATECC608B
   stand-in, `devices.json`), deploys **MockUSDC + ComplianceCertificate +
   ColdChainEscrow** binding each sensor to its device public key, and writes
   `deploy/latest.json` (single source of truth — no address copy-pasting).
2. The Python panel simulates **10 rounds × 3 sensors** in **milli-degrees Celsius**,
   each reading **device-signed exactly like the secure element would** (ECDSA over
   P-256 of the SHA-256 digest, low-s). `DEMO_BREACH` selects the story:
   - `DEMO_BREACH=0` — all clean → 1,000 USDC released + certificate NFT minted;
   - `DEMO_BREACH=1` (default) — sensor 3 reports **8.4 °C** → **still released**:
     one compromised sensor cannot kill the payment, and its readings are excluded
     from the evidence gate;
   - `DEMO_BREACH=2` — two sensors breach → panel majority verdict → buyer refunded.
3. The trip log is reconstructed off-chain, ML-DSA-44-signed as an evidence pack, and
   verified against the on-chain commitment. A dashboard at `http://localhost:8080`
   shows the live chart, per-round readings, and the quorum verdict.

## Quick start (one command)

```bash
make demo
```

Prereqs: Node 20+, Python 3.11+, OpenSSL 3.5+ (ML-DSA), `pip install cryptography web3`
(auto-installed), [Foundry](https://getfoundry.sh) (`foundryup`).

Other commands: `make test` (Foundry suite) · `make verify` (headless end-to-end run) ·
`make evidence` (regenerate + verify evidence chain) · `make clean`.

## Sepolia (extra, not the default path)

The demo is fully local and needs nothing but Foundry. Sepolia deployment is available
for the resume line, and requires a funded throwaway key:

```bash
cp .env.example .env    # set SEPOLIA_RPC_URL + SEPOLIA_PRIVATE_KEY
npx hardhat run scripts/deploy.js --network sepolia
```

Settles in Circle's Sepolia USDC (override with `TOKEN_ADDRESS`). Never use a mainnet key.

## The contract, in one paragraph

`ColdChainEscrow` (v0.4) holds an ERC20 amount funded by the buyer at `startTrip(amount,
duration)`. A **panel** of registered sensor EOAs — each bound to a **P-256 device
public key** at deploy — posts device-signed readings in milli-degrees; the contract
re-derives the ATECC608B digest and verifies the ECDSA signature on-chain (low-s
enforced, 15-minute device-clock tolerance), flags out-of-band readings per sensor, and
extends a sensor-attributed keccak hash chain. `endTrip` (any panel member) applies the
**strict-majority verdict**: breached majority → refund; clean majority + ≥`minReadings`
**clean** readings → release to seller + certificate mint (non-blocking — a broken
certificate can never trap the payment). `timeoutRefund` is permissionless past the
deadline. Custom errors everywhere, checks-effects-interactions, `ReentrancyGuard`,
SafeERC20.

## Honest weaknesses (what this is NOT)

- **Device keys are software-held in the demo.** `devices.json` emulates the
  ATECC608B; on real hardware the chip holds the key in silicon and never exports it.
  The contract only sees signatures, so swapping in real chips changes nothing
  on-chain — but the demo cannot prove a key actually lives in hardware (that is the
  v1.0 ESP32 slice).
- **Who registers device keys is still the deployer.** A production system needs a
  key-ceremony / PKI story for binding device identities at manufacturing time.
- **ML-DSA verification is off-chain.** Verifying FIPS-204 signatures inside the EVM is
  gas-prohibitive today; the architecture is on-chain commitment + PQ-signed pack
  verified by auditors/clients. An on-chain verifier is a v1.0 research item.
- **P-256 verification costs real gas** via OpenZeppelin's Solidity fallback
  (~250k gas/reading on chains without the RIP-7212 precompile; ~3k with it). Fine for
  a 30-reading trip; longer trips or L1 mainnet need the precompile or batching.
- **Slither is not an audit.** It's a floor, not a ceiling; the invariant suite is the
  stronger half of this evidence.
- **Sepolia config is untested end-to-end** (needs a funded key; local path is fully
  verified). Treat the sepolia flow as experimental until a real deploy exists.

## Project structure

```
contracts/            ColdChainEscrow.sol (attested quorum) · ComplianceCertificate.sol · mocks/
test/                 Foundry unit tests + invariant suite (handler-based, multi-cycle)
scripts/              deploy.js · gen_device_keys.py · simulate-iot.py · make_pack.py ·
                      verify_pack.py · evidence_chain.py · demo.sh · make_evidence.py ·
                      verify_evidence.py
frontend/             read-only dashboard (ethers v6 + Chart.js, reads deploy/latest.json)
deploy/latest.json    generated manifest: addresses, panel, devices, ABIs (gitignored)
devices.json          P-256 device keypairs (PRIVATE, gitignored — ATECC608B stand-in)
evidence_pqc/         ML-DSA-44 pack: pack.json + pack.sig + public key (sk gitignored)
docs/evidence/        hash-chained assurance file (tests + slither)
```

## Roadmap

- **v1.0 — real hardware, agent-ready:** ESP32 + ATECC608B end-to-end (the chip signs
  the readings the demo only emulates), device-key registration ceremony, escrow as
  the trust layer for agentic payments (AP2-style signed mandates), ZK range proofs as
  the stretch.
- Done: v0.2 — hardening (invariants, Slither gate, evidence file, USDC, certificate
  NFT); v0.3 — 2-of-3 quorum + ML-DSA-signed evidence packs + ethers v6; v0.4 — P-256
  device attestation (ATECC608B digest scheme, on-chain verification) + clean-evidence
  release gate.

## Author

**Dalfino (Aminurhakim)** — IoT & Data Engineer transitioning into Digital Assets / RWA
Tokenization. MIT licensed.
