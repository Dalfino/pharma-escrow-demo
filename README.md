# Pharma Cold-Chain Micro-Escrow — v0.3

A proof-of-concept for **IoT-triggered DeFi escrow**: temperature telemetry from a
panel of pharmaceutical shipment sensors controls whether a stablecoin payment is
released or refunded — now with a **2-of-3 quorum verdict** and an **ML-DSA-signed
(FIPS 204, post-quantum) evidence pack**. Built to showcase my transition from
**IoT & Data Engineering** into **Real-World Asset (RWA) Tokenization** in banking.

![Demo](demo.gif)

## What v0.3 claims (with receipts)

| Claim | Receipt |
|---|---|
| **One tampered sensor cannot kill the payment**: the verdict is a strict panel majority (2-of-3) | Unit test `test_OneTamperedSensorCannotKillPayment` + invariant `ghostSync` (verdict desync) — verified live with `DEMO_BREACH=1` |
| A **breached majority refunds** the buyer — all-or-nothing settlement | Unit test + live demo (`DEMO_BREACH=2` → refund) |
| Payment is released **only** if ≥ `minReadings` aggregate readings exist and the panel majority is clean | Invariant `noReleaseWithoutMinReadings` (fuzzed) |
| A silent oracle panel can never lock funds: **permissionless timeout refund** past the deadline | Unit test + invariant `pastDeadlineIsAlwaysRefundable` |
| Token conservation — no partial release, no leaks | Invariant `tokenConservation` (10M USDC conserved across all call sequences) |
| Reentrancy-safe settlement (CEI + `ReentrancyGuard`) | Reentrant-token unit test |
| 8.4 °C breaches are detected (milli-degree temps, not whole degrees) | Boundary unit tests at 1999/2000/8000/8001 milli-°C |
| Every reading extends an on-chain keccak **evidence hash chain** — sensor-attributed | `evidenceHash` chain reconstruction matches on-chain commitment **byte-for-byte** over 30 live readings |
| The off-chain evidence pack is **ML-DSA-44 signed (FIPS 204, post-quantum)** and tamper-evident | `make_pack.py` + `verify_pack.py`; forged single-reading pack fails verification (tamper test) |
| Clean delivery mints an **ERC-721 compliance certificate** anchored to the evidence commitment | Unit test + live demo (all three quorum scenarios) |
| Static analysis gate: **zero High/Medium findings** in project contracts | Slither `--filter-paths lib/ --fail-high`, triage in the evidence file |
| 25 tests pass on every push | CI (`forge test`: 19 unit + 6 invariants, ~8k fuzz calls/run) |
| ethers v6 toolchain (`@nomicfoundation/hardhat-toolbox`) | `package.json`, ethers 6.17 pinned via toolbox |

**Evidence file:** [docs/evidence/evidence-v0.3.0.json](docs/evidence/evidence-v0.3.0.json) —
tamper-evident hash chain over the test-suite result and the Slither scan.
Head hash (pin):

```
29d371deace8a99d3139d04eff97fb14406dc047a087a1db6282128aff030f92
```

Verify it yourself: `python3 scripts/verify_evidence.py`

**Evidence pack** (per trip): [evidence_pqc/pack.json](evidence_pqc/pack.json) — the
full 30-reading log reconstructed from chain events, its hash chain reproducing the
on-chain commitment exactly, signed with ML-DSA-44 (OpenSSL 3.5+, 2420-byte signature).
Verify: `python3 scripts/verify_pack.py` (needs the local node up) or with `--skip-rpc`.

## What it does

1. `make demo` starts a local chain, deploys **MockUSDC + ComplianceCertificate +
   ColdChainEscrow (3-sensor panel)**, and writes `deploy/latest.json` (single source
   of truth — no address copy-pasting).
2. The Python panel simulates **10 rounds × 3 sensors** in **milli-degrees Celsius**;
   `DEMO_BREACH` selects the story:
   - `DEMO_BREACH=0` — all clean → 1,000 USDC released + certificate NFT minted;
   - `DEMO_BREACH=1` (default) — sensor 3 reports **8.4 °C** → **still released**:
     one compromised sensor cannot kill the payment (tamper-resistance);
   - `DEMO_BREACH=2` — two sensors breach → panel majority verdict → buyer refunded.
3. The trip log is reconstructed off-chain, ML-DSA-44-signed as an evidence pack, and
   verified against the on-chain commitment. A dashboard at `http://localhost:8080`
   shows the live chart, per-round readings, and the quorum verdict.

## Quick start (one command)

```bash
make demo
```

Prereqs: Node 20+, Python 3.11+, OpenSSL 3.5+ (ML-DSA), [Foundry](https://getfoundry.sh)
(`foundryup`), `pip install web3` (auto-installed).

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

`ColdChainEscrow` (v0.3) holds an ERC20 amount funded by the buyer at `startTrip(amount,
duration)`. A **panel** of registered sensor EOAs posts readings in milli-degrees; each
reading flags its own sensor if out-of-band and extends a sensor-attributed keccak hash
chain. `endTrip` (any panel member) applies the **strict-majority verdict**: breached
majority → refund; clean majority + ≥`minReadings` aggregate readings → release to
seller + certificate mint (non-blocking — a broken certificate can never trap the
payment). `timeoutRefund` is permissionless past the deadline. Custom errors everywhere,
checks-effects-interactions, `ReentrancyGuard`, SafeERC20.

## Honest weaknesses (what this is NOT)

- **Sensor EOAs are still trusted identities** — the quorum protects against one
  *compromised or malfunctioning* sensor, but key management per sensor is unguarded
  until the ESP32 + ATECC608B hardware-attestation slice (v1.0).
- **ML-DSA verification is off-chain.** Verifying FIPS-204 signatures inside the EVM is
  gas-prohibitive today; the architecture is on-chain commitment + PQ-signed pack
  verified by auditors/clients. An on-chain verifier (via a dedicated precompile or
  associated-bubble library) is a v1.0 research item.
- **`minReadings` counts aggregate readings** — a single chatty sensor could satisfy it
  alone; per-sensor minimums are a known tightening.
- **Slither is not an audit.** It's a floor, not a ceiling; the invariant suite is the
  stronger half of this evidence.
- **Sepolia config is untested end-to-end** (needs a funded key; local path is fully
  verified). Treat the sepolia flow as experimental until a real deploy exists.

## Project structure

```
contracts/            ColdChainEscrow.sol (quorum) · ComplianceCertificate.sol · mocks/MockUSDC.sol
test/                 Foundry unit tests + invariant suite (handler-based, multi-cycle)
scripts/              deploy.js · simulate-iot.py · make_pack.py · verify_pack.py ·
                      evidence_chain.py · demo.sh · make_evidence.py · verify_evidence.py
frontend/             read-only dashboard (ethers v6 + Chart.js, reads deploy/latest.json)
deploy/latest.json    generated manifest: addresses, panel, ABIs (gitignored)
evidence_pqc/         ML-DSA-44 pack: pack.json + pack.sig + public key (sk gitignored)
docs/evidence/        hash-chained assurance file (tests + slither)
```

## Roadmap

- **v1.0 — hardware-attested, agent-ready:** ESP32 + ATECC608B device identity per
  sensor (hardware attestation), per-sensor minimums, on-chain PQ verifier research,
  escrow as the trust layer for agentic payments (AP2-style signed mandates), ZK range
  proofs as the stretch.
- Done: v0.2 — hardening (invariants, Slither gate, evidence file, USDC, certificate
  NFT); v0.3 — 2-of-3 quorum + ML-DSA-signed evidence packs + ethers v6.

## Author

**Dalfino (Aminurhakim)** — IoT & Data Engineer transitioning into Digital Assets / RWA
Tokenization. MIT licensed.
