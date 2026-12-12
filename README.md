# Pharma Cold-Chain Micro-Escrow — v0.2

A proof-of-concept for **IoT-triggered DeFi escrow**: temperature telemetry from a
pharmaceutical shipment controls whether a stablecoin payment is released or refunded.
Built to showcase my transition from **IoT & Data Engineering** into **Real-World Asset
(RWA) Tokenization** in banking.

![Demo](demo.gif)

## What v0.2 claims (with receipts)

| Claim | Receipt |
|---|---|
| Payment is released **only** if ≥ `minReadings` in-band readings exist | Invariant `noReleaseWithoutMinReadings` (fuzzed) + unit test |
| Any out-of-band reading refunds the buyer — all-or-nothing settlement | Unit tests + invariant `completedHoldsZeroBalance` |
| A silent oracle can never lock funds: **permissionless timeout refund** past the deadline | Unit test + invariant `pastDeadlineIsAlwaysRefundable` |
| Token conservation — no partial release, no leaks | Invariant `tokenConservation` (10M USDC conserved across all call sequences) |
| Reentrancy-safe settlement (CEI + `ReentrancyGuard`) | Reentrant-token unit test |
| 8.4 °C breaches are detected (milli-degree temps, not whole degrees) | Boundary unit tests at 1999/2000/8000/8001 milli-°C |
| Every reading extends an on-chain keccak **evidence hash chain** | `evidenceHash` verified in unit test; certificate NFT pins the commitment |
| Clean delivery mints an **ERC-721 compliance certificate** anchored to the evidence commitment | Unit test + live demo (`DEMO_BREACH=0`) |
| Static analysis: **zero unmitigated High/Medium findings** in project contracts | Slither, findings triaged in the evidence file (below) |
| 16 tests pass on every push | CI (`forge test`: 14 unit + 6 invariants, ~8k fuzz calls/run) |

**Evidence file:** [docs/evidence/evidence-v0.2.0.json](docs/evidence/evidence-v0.2.0.json) —
tamper-evident hash chain over the test-suite result and the Slither scan.
Head hash (pin):

```
784f598286abcea94b0574cff183dfd650b69873af90379357cd973a4ba248e1
```

Verify it yourself: `python3 scripts/verify_evidence.py`

## What it does

1. `make demo` starts a local chain, deploys **MockUSDC + ComplianceCertificate +
   ColdChainEscrow**, and writes `deploy/latest.json` (single source of truth — no
   address copy-pasting).
2. The Python oracle simulates 10 temperature readings in **milli-degrees Celsius**;
   reading #7 deliberately hits **8.4 °C** (invisible to whole-degree sensors — that's
   the point).
3. The escrow refunds the buyer (breach) or releases 1,000 USDC to the seller + mints a
   compliance-certificate NFT (clean trip). A dashboard at `http://localhost:8080`
   shows the live chart and settlement state.

## Quick start (one command)

```bash
make demo
```

Prereqs: Node 20+, Python 3.11+, [Foundry](https://getfoundry.sh) (`foundryup`), `pip install web3` (auto-installed).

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

`ColdChainEscrow` holds an ERC20 amount funded by the buyer at `startTrip(amount,
duration)`. The oracle posts readings in milli-degrees; each reading extends a keccak
hash chain (the future evidence pack, v0.3's PQC signatures will slot in here). `endTrip`
is oracle-only: breach → refund, clean + ≥`minReadings` → release to seller + certificate
mint (non-blocking — a broken certificate can never trap the payment). `timeoutRefund` is
permissionless and callable by anyone past the deadline. Custom errors everywhere,
checks-effects-interactions, `ReentrancyGuard`, SafeERC20.

## Honest weaknesses (what this is NOT)

- **The oracle is still a single trusted EOA.** Multi-sensor quorum (2-of-3) and
  ML-DSA-signed readings are v0.3.
- **`minReadings` is the only liveness evidence gate** — nothing yet proves the readings
  came from a real device (no hardware attestation until the ESP32 + ATECC608B slice).
- **Slither is not an audit.** It's a floor, not a ceiling; the invariant suite is the
  stronger half of this evidence.
- **Sepolia config is untested end-to-end** (needs a funded key; local path is fully
  verified). Treat the sepolia flow as experimental until a real deploy exists.
- ethers v5 is pinned and works; the ethers v6 + hardhat-toolbox migration was
  deliberately deferred to keep v0.2 reviewable.

## Project structure

```
contracts/            ColdChainEscrow.sol · ComplianceCertificate.sol · mocks/MockUSDC.sol
test/                 Foundry unit tests + invariant suite (handler-based)
scripts/              deploy.js · simulate-iot.py · demo.sh · make_evidence.py · verify_evidence.py
frontend/             read-only dashboard (ethers v5 + Chart.js, reads deploy/latest.json)
deploy/latest.json    generated manifest: addresses + ABIs (gitignored)
docs/evidence/        hash-chained assurance file (tests + slither)
```

## Roadmap

- **v0.3 — quantum-safe oracle:** ML-DSA (FIPS 204) signatures on readings via liboqs,
  hash-chained evidence packs on-chain, multi-sensor 2-of-3 quorum, ESP32 + ATECC608B
  hardware attestation. Target claim: "the first PQ-attested, hardware-signed,
  fuzz-proven IoT escrow oracle."
- **v1.0 — agent-ready:** escrow as the trust layer for agentic payments (AP2-style
  signed mandates), ZK range proofs as the stretch.

## Author

**Dalfino (Aminurhakim)** — IoT & Data Engineer transitioning into Digital Assets / RWA
Tokenization. MIT licensed.
