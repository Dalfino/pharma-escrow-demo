# Changelog

All notable changes to this project are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/); versioning is SemVer.

## [0.8.0] — 2026-12-15 — "pay-per-proof privacy" (live on Sepolia)

(0.6.0–0.7.0 were internal iterations between the two Sepolia campaigns;
their substance is folded into this entry — the second deployment superseded
the first's contracts.)

### Added
- `EvidenceMerkle.sol` — pay-per-proof evidence registry: one Merkle root per
  trip, committed **once, forever** (root-shopping impossible); double-hash
  leaves; `verifyReading` gives **permissionless on-chain disclosure
  verification** (~3.7k gas).
- `X402Token` — EIP-3009 settlement token ("Demo xUSDC"), replacing
  MockUSDC; payment via `transferWithAuthorization` (no allowances).
- x402 v2 seller surface: `/.well-known/x402` discovery catalog,
  multi-resource pricing (dossier 2.5 xUSDC, single reading-proof 1 xUSDC,
  `/verify` free for auditors).
- Deterministic trip evidence (ADR-004): trip ids + reading timestamps derive
  from the trip id hash — wall-clock time forbidden in preimages.
- `ExcursionInsuranceGate` test: consumer seam — an insurer contract pays
  only on a *provably disclosed* breach.
- Triaged Slither gate in CI (`scripts/audit.sh`): upstream `lib/` filtered,
  documented allowlist, fails on any new medium/high.
- Measured gas economics (`docs/GAS.md`); governance layer: SPEC,
  THREAT-MODEL, ADRs, PRODUCTION-CHECKLIST, SECURITY, CONTRIBUTING, nightly
  Sourcify-retry workflow, banner/logo.

### Live receipts (Sepolia, chain 11155111)
- 6 contracts deployed 2026-12-15 (addresses in README); total gas burn for
  deploys + fundings + 29 agent transactions + purchases: **< 0.001 SepETH**.
- Agent suite: **15 mandates — 5 released / 7 refunded**, counters read back
  via `eth_call`; 2 left open/funded.
- First paid-proof purchase: buyer discovered `/.well-known/x402`, paid
  2.5 xUSDC for the dossier
  ([tx](https://sepolia.etherscan.io/tx/0x7abbd422adb8338763b6fbaaf2317f276c1dfd663742fdaf7f6b9328c2c307ea)),
  1 xUSDC for reading #3's disclosure — the hidden +8.3 °C excursion
  ([tx](https://sepolia.etherscan.io/tx/0x26eda3058dcb4d6d09361ac689d85a975b66a54eabf5aaf0fbc2851ee1d61eca));
  `verifyReading` TRUE for the paid proof, FALSE for a tampered leaf;
  header replay refused `AuthorizationAlreadyUsed`.

### Changed
- Trip evidence is now deterministic by protocol rule, after the first live
  paid proof FAILED on-chain (server restart rebuilt byte-different leaves
  against the immutable root — the auditor experience, experienced firsthand).
- README: maturity section + badges; deployment table carries the live v0.8
  addresses.

### Honest notes
- Trip `0xd0d0a2e3…` committed pre-determinism rule is permanently
  unprovable; kept as history. Canonical demo trip: `0x9c7c0e8d…`.
- Sourcify/Blockscout verification still pending (upstream outage); keyless
  fallbacks in-repo + nightly retry workflow.

## [0.5.0] — 2026-12-14

The "agent trade" release: **`AgentEscrow`**, an AP2-style signed-mandate escrow for
agent-to-agent payments, plus `ColdChainTripVerifier` — the adapter that turns a
device-attested cold-chain trip into an objective delivery proof. Two scripted agents
now trade through seven live scenarios (`make agents`), each ending in the on-chain
receipt it promised. Change-by-change log: [UPDATE_LOG.md](UPDATE_LOG.md).

### Added
- **`contracts/AgentEscrow.sol`** — token-agnostic escrow where a **buyer-wallet-signed
  EIP-712 `Mandate`** (buyer, seller, token, exact amount, expiry, review window,
  scope hash, deliverable hash, verifier, one-shot nonce) opens the position. The
  contract — not the agents — **enforces the proof mode** chosen by the mandate:
  - **Reveal** (digital goods): presenting the preimage of the committed hash pays the
    seller in the same block; the receipt event leaks the key so the buyer can decrypt;
  - **Accept** (reviewed artifacts): the seller announces the artifact hash, the buyer
    wallet-signs an `Acceptance` off-chain that anyone can redeem, or `claim`s after
    the review window (silence is acceptance, `SilentBuyer` proof kind);
  - **Verifier** (physical goods): an external `IDeliveryVerifier` decides.
  Permissionless `expireRefund` returns funds when a mandate expires undelivered.
  Signatures via `SignatureChecker` → **ERC-1271 smart wallets work as buyers**.
  On-chain receipt: `settlementBlock` + `MandateReleased`/`MandateRefunded` events.
- **`contracts/verifiers/ColdChainTripVerifier.sol`** — adapts the trip escrow into
  `IDeliveryVerifier`: pays only when the linked trip is RELEASED, majority-clean,
  non-timed-out, for the same buyer/seller and the exact evidence commitment;
  **one trip, one payment** (consumed commitments can never verify again) and
  **only the bound AgentEscrow can consume a proof** (prevents third parties from
  burning commitments); read-only `preview` for seller agents.
- **Two scripted agents** (`scripts/agents/`): `buyer_agent.py` (policy + wallet,
  `eth_signTypedData_v4`, EIP-712 hashing implemented independently and cross-checked
  against the contract's `mandateId`/`acceptanceDigest` views) and `seller_agent.py`
  (stock, delivery, claims, proofs, and the dishonest paths — self-acceptance, forged
  commitment — shown to be refused). `run_agents.py` choreographs **seven scenarios**:
  tamper-in-flight, reveal, acceptance, silent buyer, policy rejection, frozen funds →
  refund, attested trip, replay — recorded to `deploy/agents-transcript.json`,
  exit code 0 only if every scenario gets its receipt.
- **`make agents` / `scripts/agents.sh`**: one-command agent demo (fresh node + deploy
  + scenarios). `make demo` now runs the agent trade as step 5/7. Dashboard gains an
  "Agentic mandates" section (transcript table + escrow totals).
- **`requirements.txt`** — pinned python deps (web3 7.16.0, cryptography 44.0.3);
  demo/agents scripts install from it instead of unpinned `pip install`.
- Foundry suite grown to 69 tests: +44 AgentEscrow unit tests (signature enforcement,
  one-shot nonces, mode lock-in, review-window claim, expiry refunds, reentrancy,
  ERC-1271 buyer, trip-verifier bridge) and 12 new invariant properties (18 total,
  ~8k fuzz calls/run): `noModeSwap`, `noTamperedMandate`, `nonceIsOneShot`,
  `noEarlyClaim`, `noForgedDeliveryProof`, `noFundsStuck`, `accessControlHolds`,
  `escrowHoldsExactlyOpenPositions`, `ghostMatchesOnChain`, …

### Changed
- `deploy.js` deploys the full v0.5 stack and mirrors `agentEscrow` + `tripVerifier`
  (with ABIs) into `deploy/latest.json`.
- `make_evidence.py`: version defaults from `package.json` (no more stale `--version`);
  Slither JSON written to a fresh temp file (Slither refuses to overwrite, which once
  ingested stale findings); test summary now uses forge's own suite tally with
  distinct-name aux counts (per-phase invariant lines used to skew the numbers);
  static-analysis claim updated for the triaged Medium.

### Security
- **Slither gate green (zero High)**: the flagged `arbitrary-send-erc20` High on
  `fund` was a false positive (the `OnlyBuyer` guard makes `r.buyer == msg.sender`);
  fixed properly by pulling from `msg.sender` — provably the buyer. The one Medium
  (`reentrancy-no-eth` on `releaseWithVerifier`'s buyer-designated verifier call) is
  triaged as accepted in the evidence file with the full argument (all token-moving
  paths nonReentrant, worst case is the buyer sabotaging its own mandate).
- Evidence file: `docs/evidence/evidence-v0.5.0.json` (head pinned in README).

## [0.4.0] — 2026-12-13

The "hardware attestation" release: every reading is now device-signed with P-256
(the ATECC608B digest scheme, verified on-chain), and the release gate counts only
readings from sensors that never breached. Change-by-change log: [UPDATE_LOG.md](UPDATE_LOG.md).

### Added
- **P-256 device attestation** (`contracts/ColdChainEscrow.sol`): the escrow binds
  each panel sensor to a secp256r1 device public key at deploy (validated with
  `P256.isValidPublicKey`, panel-device match enforced). `recordTemperature` now takes
  `(temp, deviceTimestamp, r, s)`, re-derives the digest
  `sha256(abi.encode(sensor, temp, deviceTimestamp, readingIndex))` — exactly what an
  ATECC608B secure element signs — and verifies it on-chain (OpenZeppelin `P256`,
  low-s enforced, 15-min device-clock skew tolerance, per-sensor reading index as
  replay protection). Verified live: 30/30 device-signed readings accepted on plain
  Hardhat (no RIP-7212 precompile — the Solidity fallback did the work).
- **Clean-evidence release gate**: `endTrip` releases only if ≥ `minReadings` readings
  come from NON-breached sensors (`cleanReadings()`); the v0.3 hole where a chatty
  compromised sensor could back the evidence with readings it later disowned is
  closed (`test_ChattyCompromisedSensorCannotBackEvidence`, invariant
  `noReleaseWithoutCleanEvidence`).
- **Device-key pipeline**: `scripts/gen_device_keys.py` (ATECC608B stand-in, writes
  gitignored `devices.json`), `deploy.js` binds pubkeys on-chain and publishes them
  in the manifest, `simulate-iot.py` signs every reading with
  `cryptography` (ECDSA/P-256 over Prehashed-SHA256, low-s normalized).
- Foundry suite grown to 23 unit + 6 invariants: stolen-EOA forgery, calldata-tamper,
  signature replay, clock-skew, bad device pubkeys (curve/panel/duplicate), plus all
  v0.3 rules re-proven against the attested contract.

### Changed
- `recordTemperature` signature changed (breaking): `(int256, uint64, bytes32, bytes32)`.
- Foundry + Hardhat now compile with the optimizer enabled (OZ P256's Solidity
  fallback stack-too-deep without it).
- Evidence-file claims and accepted-findings triage updated (device-clock timestamp
  Low, constructor complexity Informational, micro-optimization hint — all accepted
  with justifications).
- Dashboard "Readings" card now shows clean evidence readings vs the gate.

### Security
- Attack cost to forge a payment-relevant trip: attacker now needs (a) a strict
  majority of sensor EOAs AND (b) their device keys, and even then cannot spend the
  breached sensors' readings as release evidence.
- Slither gate on v0.4: zero High/Medium in project contracts; new residual Lows
  documented as accepted in the evidence file.

## [0.3.0] — 2026-12-13

The "quantum-safe quorum" release: a 3-sensor panel with a strict-majority verdict,
ML-DSA-signed (FIPS 204) evidence packs, and the deferred ethers v6 migration.
Change-by-change log: [UPDATE_LOG.md](UPDATE_LOG.md).

### Added
- **2-of-3 sensor quorum** (`contracts/ColdChainEscrow.sol`): the escrow now takes a
  panel of oracle EOAs at deploy; readings flag their own sensor, and `endTrip` applies
  a strict-majority verdict — `breachedSensors * 2 > oracleCount()` → refund, otherwise
  release. A single compromised or malfunctioning sensor can no longer kill the payment
  (unit-tested and verified live with `DEMO_BREACH=1`); a breached majority refunds
  (`DEMO_BREACH=2`). Constructor rejects empty panels, duplicate sensors and zero
  addresses. A 1-sensor panel degrades cleanly to v0.2 semantics (unit-tested).
- **ML-DSA-44-signed evidence packs** (`scripts/make_pack.py`, `verify_pack.py`,
  shared `scripts/evidence_chain.py`): the full reading log is reconstructed from
  chain events, its keccak hash chain is reproduced **byte-for-byte** against the
  on-chain commitment (30/30 live readings exact), and the canonical pack is signed
  with ML-DSA-44 (FIPS 204) via OpenSSL 3.5+ pure mode. `verify_pack.py` checks
  signature + internal chain + live on-chain match; a forged single-reading pack fails
  (tamper-tested). Signing key is gitignored; the public key and the pack are committed.
- **Quorum demo scenarios**: `DEMO_BREACH=0|1|2` selects clean release, tamper-resistance
  release, or majority-breach refund; the 3-sensor panel signs via unlocked accounts
  straight from the manifest (no private keys anywhere in the demo path).
- Dashboard shows per-round readings, readings vs `minReadings`, breached-sensor ratio,
  and quorum-aware verdict strings.

### Changed
- **ethers v5 → v6.17** via `@nomicfoundation/hardhat-toolbox` v5 (deploy.js:
  `waitForDeployment()`/`getAddress()`/`formatJson()`; frontend: `JsonRpcProvider`,
  BigInt-native event args).
- Evidence-file claim strings updated for quorum + gate semantics
  (`scripts/make_evidence.py`).
- README rewritten for v0.3 claims (quorum, PQ pack, ethers v6) with receipts; the
  oracle-trust weakness is narrowed honestly (EOA key management, off-chain PQ
  verification).

### Security
- Quorum verdict is computed from per-sensor breach flags (one reading cannot flip the
  verdict; an attacker must corrupt a strict majority of the panel).
- Slither gate re-run on v0.3: zero High/Medium in project contracts; the two residual
  Lows (timestamp deadline, `address(0)` certificate sentinel) remain documented as
  accepted in the evidence file.
- Foundry suite extended to 19 unit + 6 invariants; the fuzzer caught a ghost-accounting
  bug in the handler during development (ghost breach flag read post-call), fixed in the
  test harness — no contract defect involved.

## [0.2.1] — 2026-12-12

Receipts-correction patch: every number in the repo now matches a locally
re-verified run (forge 1.6.0 nightly, solc 0.8.26, slither gate green).

### Fixed
- **Test counts corrected everywhere** (README, CHANGELOG, UPDATE_LOG, evidence
  file): the suite is **15 unit tests + 6 invariants = 21 total**, previously
  reported as "14 + 6" / "16 tests" / "16/16" — `make_evidence.py` was parsing
  the first per-suite summary line instead of the run total.
- **Evidence provenance fixed**: `forge solc --version` is not a subcommand, so
  the error string was being recorded as the solc version. Now read from the
  resolved `forge config --json`, and the pinned commit reflects the actual HEAD.
- **Slither gate made real**: Slither exits 255 whenever *any* finding exists,
  so the CI step failed regardless of severity. CI and the evidence pipeline now
  run `--filter-paths "lib/" --fail-high` (nonzero exit only for High findings in
  project code), and the `reentrancy-events` (Low) finding in
  `ComplianceCertificate.mintCertificate` is documented as accepted with
  justification (6 accepted findings total, in-file).
- `verify_evidence.py` now verifies the newest `docs/evidence/evidence-v*.json`
  when called without arguments — the hard-coded v0.2.0 filename would have
  broken CI after this bump.
- Evidence file regenerated and re-verified:
  `docs/evidence/evidence-v0.2.1.json` (head pinned in README).

## [0.2.0] — 2026-12-12

The "trusted demo" release: the escrow becomes a hardened, evidence-backed contract,
settlement switches from ETH to USDC, and the whole stack collapses into a one-command
run. Full change-by-change log: [UPDATE_LOG.md](UPDATE_LOG.md).

### Added
- **Settlement rules enforced on-chain** (`contracts/ColdChainEscrow.sol`):
  - Seller is paid only when ≥ `minReadings` readings were recorded and none breached
    the 2–8 °C band; otherwise the buyer is refunded.
  - Permissionless `timeoutRefund()`: past the trip deadline, anyone can refund the
    buyer — the oracle can no longer lock funds by going silent.
  - Trip deadline (`startTrip(amount, durationSeconds)`) capped by `maxTripDuration`.
- **Milli-degree temperatures**: readings are `int256` milli-°C (1 °C = 1000), so
  breaches like 8.4 °C are detectable (whole-degree temps missed them).
- **Evidence hash chain**: every reading extends a keccak chain; the final
  `evidenceHash` commitment is emitted at settlement.
- **`ComplianceCertificate` (ERC-721)**: minted to the buyer on clean delivery,
  metadata anchored to the evidence commitment. Mint is non-blocking — a broken
  certificate contract can never trap a released payment.
- **USDC (ERC20) settlement** via SafeERC20 + approve/transferFrom; local demo uses
  `MockUSDC` (6 decimals, open faucet).
- **Foundry test suite** (`test/`): 15 unit tests + 6 handler-based invariants
  (~8,000 fuzz calls/run): token conservation, no-release-without-min-readings,
  all-or-nothing settlement, seller-paid accuracy, past-deadline refundability,
  ghost/on-chain state sync. Also: reentrancy attempt (malicious token) and
  failing-certificate resilience tests.
- **Hash-chained evidence file** (`scripts/make_evidence.py` →
  `docs/evidence/evidence-v0.2.0.json`): test results + Slither scan chained with
  sha256; verified by `scripts/verify_evidence.py`. All residual Slither findings are
  triaged in-file with justification (zero unmitigated High/Medium in project contracts).
- **One-command run** (`make demo` / `scripts/demo.sh`): node → deploy → simulate →
  dashboard, fully headless-verifiable via `make verify`.
- **Deployment manifest** (`deploy/latest.json`): addresses + ABIs written by the
  deploy script, read by the simulator and the dashboard — manual address copy-paste
  is gone.
- **Sepolia network config** (env-driven, `.env.example`) with Circle Sepolia USDC as
  the default settlement token. Prepared but unverified end-to-end (needs a funded key).
- **CI** (`.github/workflows/ci.yml`): Hardhat compile → `forge test` → Slither →
  evidence build + verify → artifact upload.
- Responsive dashboard (USDC balances, milli-degree chart, certificate count, error
  states).

### Changed
- `recordTemperature(int256 tempMilliC)` replaces `recordTemperature(uint256 temp)`.
- `startTrip` is now non-payable ERC20 flow (`amount` + `durationSeconds` params).
- Temperature events carry the running evidence hash; refund events carry a reason.
- Slither-pragmas aligned to solc 0.8.26 (EVM target: Cancun) across the project.
- OpenZeppelin (v5.7.0) and forge-std (v1.18.0) pinned as git submodules + npm devDep.
- README rewritten around measurable claims with receipts + an honest-weaknesses section.

### Removed
- ETH-based escrow balance/settlement (superseded by USDC flow).
- Hardcoded contract address and oracle key in the simulator (reads manifest + env).
- Tracked build artifacts (`artifacts/`, `cache/`) from git (now gitignored).

### Security
- Fixed: payment could be released with zero recorded readings (oracle called
  `endTrip` immediately) — now requires `minReadings` clean readings.
- Fixed: funds could be locked forever if the oracle disappeared — deadline +
  permissionless timeout refund.
- Fixed: 8.4 °C excursions passed as safe (whole-degree truncation) — milli-degree band.
- Hardened: checks-effects-interactions + `ReentrancyGuard` on all settlement paths;
  zero-address checks on constructor params; custom errors replace require strings.

## [0.1.0] — initial public demo
- Python sensor simulator → web3.py → local Hardhat chain → Solidity escrow holding
  1 ETH; releases on in-range temperature (2–8 °C whole-degree), refunds otherwise.
- Plain HTML/Chart.js dashboard; demo GIF; MIT license.
