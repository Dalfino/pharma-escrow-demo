# Update Log — v0.2.0 upgrade session (2026-12-12)

Chronological log of every change made in the v0.2 upgrade session, with the reason
for each. The release-level summary lives in [CHANGELOG.md](CHANGELOG.md); this file
is the working record.

## Context

The ideas brief (Escrow vNext, Dec 2026) scoped v0.2 as: **E — contract hardening
(fuzzing + static analysis + evidence)** plus **G — Sepolia + USDC settlement +
compliance certificate NFT**, ship it as a tagged release with a one-command run and
CI green. A code review before starting found the original contract could release
payment with zero readings, had no timeout path, and measured temperature in whole
degrees (an 8.4 °C excursion passed as safe). Those fixes came first, before wrapping
the contract in invariants — fuzzing a broken spec would only prove a broken spec.

## Log

1. **Toolchain pinned**: Foundry (forge/cast/anvil), Slither, Node 24 deps.
   OpenZeppelin v5.7.0 (submodule + npm devDep) and forge-std v1.18.0 (submodule).
   Solc pinned to 0.8.26, EVM target Cancun (OZ v5 uses `mcopy`).

2. **`contracts/ColdChainEscrow.sol` rewritten (v0.2)**:
   - settlement rules: release requires `readingsRecorded >= minReadings` and no
     breach; breach refunds even with a short log (short breach evidence is still
     decisive);
   - permissionless `timeoutRefund()` after `deadline` (`startTrip(amount, duration)`);
   - `int256` milli-degree temperatures with `MIN/MAX_TEMP_MILLIC` = 2000/8000;
   - keccak evidence hash chain over `(prevHash, tempMilliC, timestamp)`;
   - ERC20 settlement (SafeERC20), buyer must approve first;
   - custom errors (`OnlyBuyer`, `InsufficientReadings`, `DeadlineNotReached`, …),
     zero-address checks, CEI ordering + `ReentrancyGuard` on both settlement paths;
   - optional non-blocking certificate mint on release (`try/catch` + failure event).

3. **`contracts/ComplianceCertificate.sol` added** (ERC-721): escrow-only minter
   (one-shot `setMinter` resolves the deploy circular dependency), per-token evidence
   commitment mapping, settable base URI. Certificate pins the final evidence hash.

4. **`contracts/mocks/MockUSDC.sol` added** (6-decimals ERC20, open faucet) for the
   local demo; Sepolia uses Circle's testnet USDC via `TOKEN_ADDRESS`.

5. **`test/` Foundry suite added** — 15 unit tests + 6 invariants:
   - happy-path release, breach refund, boundary temps (1999/2000/8000/8001 milli-°C),
     access control (buyer/oracle only), insufficient-readings revert, deadline
     revert + permissionless timeout, evidence-chain correctness,
     reentrancy attempt via malicious ERC20 (blocked, settlement unaffected),
     failing certificate (release still lands), certificate mint on release;
   - invariants (handler-based, multi-cycle via `rollover()`): I1 token conservation,
     I2 no release without min readings, I3 completed escrow holds zero balance,
     I4 seller paid exactly the released amounts, I5 past-deadline always refundable,
     I6 ghost/on-chain sync.
   - During development the fuzzer caught a *ghost-accounting bug* (settlement count
     not reset across `rollover()` generations) — fixed in the handler, not the
     contract. Final: 21/21 pass.

6. **Slither run + triage**: 4 missing-zero-check lows fixed with explicit checks;
   remaining project findings (timestamp semantics in `timeoutRefund`, `address(0)`
   certificate sentinel, ERC-721 event ordering, OZ `Math.mulDiv` known false
   positive) documented as accepted with justification.

7. **Evidence pipeline added** (`scripts/make_evidence.py`, `scripts/verify_evidence.py`):
   sha256-chained JSON (Provar style) covering provenance, `forge test` results, and
   the Slither scan with the accepted-findings triage. Head hash pinned in README;
   chain re-verified by CI.

8. **`scripts/deploy.js` rewritten**: deploys MockUSDC (local) or reads
   `TOKEN_ADDRESS` (Sepolia), certificate + escrow + `setMinter`, mints 10k demo USDC
   to the buyer, and writes `deploy/latest.json` (addresses + full ABIs + config).
   This manifest killed the old "copy the address into two files" quickstart step.

9. **`scripts/simulate-iot.py` rewritten**: reads the manifest, env-driven oracle key
   (no hardcoded dev key in the default path), approve → `startTrip(1000 USDC, 3600s)`
   → 10 milli-degree readings → `endTrip`; reports refund/release/evidence commitment
   and certificate mint. `DEMO_BREACH=1|0` selects the demo path; breach reading is
   now 8.4 °C to showcase milli-degree precision.

10. **`frontend/index.html` rewritten**: fetches `deploy/latest.json` (no hardcoded
    address/ABI), USDC balances (6 decimals), milli-degree chart with 2 °C/8 °C
    threshold lines, readings vs `minReadings`, certificate count, timeout-aware
    status messages, responsive layout + error banner when the node is down.

11. **One-command run** (`Makefile` + `scripts/demo.sh`): `make demo` (interactive,
    dashboard stays up) and `make verify` (headless, CI-friendly). Verified end-to-end
    in this session: breach→refund path and clean→release+certificate path, manifest
    served to the dashboard (HTTP 200 on `/deploy/latest.json`).

12. **Sepolia config** (env-driven `hardhat.config.js` + `.env.example`): Circle
    Sepolia USDC default, throwaway-key warning in docs. Prepared but NOT executed
    (no funded key in this environment) — documented honestly as untested.

13. **CI added** (`.github/workflows/ci.yml`): compile → forge test → Slither →
    evidence build + verify → artifact upload.

14. **Docs rewritten**: README around claims-with-receipts + honest weaknesses +
    roadmap; this update log; CHANGELOG.md in Keep-a-Changelog format; `.gitignore`
    extended (build artifacts, manifest, .env); stale tracked `artifacts/`/`cache/`
    removed from git.

## Deliberately deferred (kept v0.2 reviewable)

- ethers v5 → v6 + hardhat-toolbox migration (v0.3 housekeeping).
- Multi-sensor quorum, ML-DSA-signed readings, ESP32 hardware attestation (v0.3).
- ZK range proofs and agentic-payment mandates (v1.0).

---

# Update Log — v0.3.0 upgrade session (2026-12-13)

## Context

v0.3 per the roadmap: **quantum-safe quorum oracle** — multi-sensor 2-of-3 verdict,
ML-DSA (FIPS 204) signed evidence, plus the deferred ethers v6 housekeeping. Session
note: the sandbox recycled mid-project; the repo was recovered by re-cloning from
GitHub (v0.2.1 tag) — the v0.2 push discipline paid for itself immediately.

## Log

1. **Tooling checks**: OpenSSL 3.5.9 available with native ML-DSA-44 (no liboqs build
   needed); sign/verify round-trip tested before anything was built on top
   (2420-byte signature = FIPS 204 spec size).

2. **`contracts/ColdChainEscrow.sol` → quorum panel**: constructor takes an array of
   oracle EOAs (dup/zero checks, `EmptyOraclePanel` guard); per-sensor `Sensor` state
   (`readings`, `breached`, `lastTempMilliC`); `recordTemperature` flags only its own
   sensor; `majorityBreached() = breachedSensors * 2 > oracleList.length`; `endTrip`
   releases only on clean majority + `minReadings` aggregate, refunds on breached
   majority; evidence chain now includes the sensor address in every step
   (`keccak(abi.encode(prev, sensor, temp, ts))`); events carry the sensor.

3. **Foundry suite updated** (19 unit + 6 invariants): tampered-minority release,
   breached-majority refund, 1-sensor degradation, bad-panel constructor reverts,
   sensor-attributed evidence chain, plus all v0.2 rules re-verified against the
   quorum contract. The fuzzer caught a ghost-accounting bug in the handler (breach
   flag read *after* the call so first breaches were never counted) — fixed in the
   test harness, not the contract; final 25/25 per-test pass.

4. **ethers v6 migration**: `@nomiclabs/hardhat-ethers` + `ethers@5` out,
   `@nomicfoundation/hardhat-toolbox@^5` in (ethers 6.17); deploy.js moved to
   `waitForDeployment()` / `getAddress()` / `formatJson()` / `parseUnits`; frontend
   moved to `JsonRpcProvider` + BigInt event args; hardhat compile clean.

5. **ML-DSA evidence pack** (`scripts/make_pack.py`, `verify_pack.py`,
   `evidence_chain.py`): readings reconstructed from events → keccak chain → compared
   byte-for-byte with the on-chain commitment → canonical JSON → ML-DSA-44 pure-mode
   signature (openssl pkeyutl -rawin). Debugging note: `Web3.solidity_keccak` encodes
   int256 differently from Solidity `abi.encode` — replaced with a manual big-endian
   encoder verified 30/30 against the live chain. Tamper test: one forged reading in
   the pack fails signature verification. sk gitignored, pk + pack + sig committed.

6. **Demo pipeline** (`scripts/demo.sh` 6 steps, simulate-iot.py rewritten): panel
   signs via unlocked accounts from the manifest (no private keys anywhere); three
   scenarios verified live end-to-end: `DEMO_BREACH=0` release + NFT, `DEMO_BREACH=1`
   tamper-resistant release, `DEMO_BREACH=2` majority-breach refund — each producing an
   authentic ML-DSA evidence pack.

7. **Slither gate re-run** on the quorum contract: zero High/Medium in project code
   (`--filter-paths lib/ --fail-high`); both residual Lows documented as accepted
   (timestamp deadline; address(0) certificate sentinel).

8. **Docs**: README v0.3 claims-with-receipts table + honest weaknesses rewritten
   (EOA key management and off-chain PQ verification stated plainly); CHANGELOG 0.3.0
   entry; this log. Evidence file regenerated as `docs/evidence/evidence-v0.3.0.json`,
   head pinned in README.

## Deliberately deferred (v1.0)

- ESP32 + ATECC608B hardware attestation; per-sensor minimum readings.
- On-chain PQ signature verification (gas-prohibitive today; research item).
- ZK range proofs and agentic-payment mandates.

---

# Update Log — v0.4.0 upgrade session (2026-12-13)

## Context

v1.0 roadmap pulled forward: the **hardware-attestation slice** — P-256 device
signatures (the ATECC608B digest scheme) verified on-chain, plus the clean-evidence
release gate that closes v0.3's chatty-compromised-sensor hole. Session note: the
sandbox recycled AGAIN between turns and wiped the unpushed v0.3.0 commits; they were
rebuilt byte-for-byte from the working record and re-committed (dc7fb81..471c907).
Mitigation: a git bundle is now snapshotted to a recycle-safe location after every
milestone.

## Log

1. **Attestation design**: ATECC608B signs SHA-256 digests with an on-chip P-256 key.
   Contract digest: `sha256(abi.encode(sensor, tempMilliC, deviceTimestamp,
   readingIndex))` — sensor address binds the sig to the oracle EOA, the per-sensor
   0-based reading index makes signatures non-replayable, deviceTimestamp gets a
   15-minute skew tolerance (the chip has no RTC; the MCU clock is the reference).

2. **`contracts/ColdChainEscrow.sol` v0.4**: `DeviceKey` structs in the constructor
  (curve-validated via `P256.isValidPublicKey`, panel-device match, duplicate guard);
   `recordTemperature(temp, deviceTs, r, s)` verifies with OpenZeppelin `P256.verify`
   (low-s enforced). `endTrip` gate changed to `cleanReadings() >= minReadings`
   (loop over the panel, non-breached sensors only). Two compile fixes: Foundry and
   Hardhat both needed the optimizer ON (OZ P256 solidity fallback is stack-too-deep
   without it) — recorded in foundry.toml + hardhat.config.js.

3. **Tests**: `vm.signP256` cheatcode with a low-s normalizer (P256.N from the OZ
   source, not from memory). New unit tests: stolen-EOA forgery (wrong device key +
   calldata tamper), replay rejection via reading index, clock-skew revert, constructor
   device validation, chatty-compromised-sensor evidence exclusion. Handler signs
   properly in the invariant suite so fuzz failures measure settlement logic, not
   signature plumbing; I2 now recomputes clean readings from on-chain state. One
   off-by-one in my own test math (aggregate 18, not 17) caught by the run.

4. **Pipeline**: `gen_device_keys.py` (software stand-in for the chip; devices.json
   gitignored), deploy.js binds pubkeys at deploy and mirrors them into the manifest,
   simulator signs every reading ECDSA/P-256 over Prehashed-SHA256 with low-s
   normalization (`cryptography` lib — note: `Prehashed` lives in
   `hazmat.primitives.asymmetric.utils`). Gas ceiling raised to 1M/tx (solidity-fallback
   P256 verify is ~250k gas/reading without RIP-7212).

5. **Live verification** (all with device-signed readings): `DEMO_BREACH=0` → release
   + NFT (30 clean evidence readings); `DEMO_BREACH=1` → tamper-resistant release,
   compromised sensor's readings excluded from the gate; `DEMO_BREACH=2` → majority
   refund. ML-DSA-44 evidence pack signed + verified against the on-chain commitment
   in every scenario; tamper test still fails correctly.

6. **Slither gate**: zero High/Medium in project contracts (`--filter-paths lib/
   --fail-high`). New accepted findings documented: device-clock timestamp comparison,
   constructor cyclomatic complexity, `cleanReadings` cache-array-length hint.

7. **Docs**: README v0.4 claims-with-receipts (attestation rows with the exact digest
   scheme), honest weaknesses rewritten (software-held device keys stated plainly,
   RIP-7212 gas economics, deployer-controlled key registration), CHANGELOG 0.4.0,
   this log. Evidence regenerated as `docs/evidence/evidence-v0.4.0.json`, head
   pinned in README.

## Deliberately deferred (v1.0)

- Real ESP32 + ATECC608B end-to-end (chip-held keys; the demo only emulates them).
- Device-key registration ceremony / manufacturing PKI.
- On-chain PQ signature verification; ZK range proofs; agentic-payment mandates.

# Update Log — v0.5.0 upgrade session (2026-12-14)

## Context

Idea **B** from the Escrow vNext brief — "agent-ready: your escrow as the payment rail
for agent-to-agent commerce" — pulled forward from v1.0 as v0.5. The demo claim to
prove: **mandate tampering → escrow frozen; valid completion proof → release in one
block**. Session note: the sandbox recycled mid-turn and wiped the uncommitted
deploy.js wiring AND the freshly written agent scripts; the repo itself was rebuilt
from the recycle-safe git bundle (bundle-after-every-milestone paid off), and the
lost files were rewritten from the working record.

## Log

1. **Contract design (`AgentEscrow.sol`)**: one struct `Mandate` signed EIP-712 by the
   buyer's wallet — the AP2 "mandate" analog: seller, token, exact amount, expiry,
   review window, scope hash, deliverable hash, verifier, one-shot nonce. Signature
   check via OZ `SignatureChecker.isValidSignatureNowCalldata` so ERC-1271 smart
   wallets work. `modeOf(mandate)` derives Reveal/Accept/Verifier from the fields
   (deliverableHash semantics + verifier != 0) and `_requireMode` ENFORCES it on every
   settlement path — agents cannot swap proof modes. `settlementBlock` recorded on the
   Record for receipts. Verifier mandates cannot carry a review window
   (`VerifierWithReviewWindow`) — the verifier IS the reviewer.

2. **`ColdChainTripVerifier`**: the trip escrow as an `IDeliveryVerifier`. Proof =
   `abi.encode(evidenceHash)`; verifies only if the trip is Completed, not timed out,
   not majority-breached, same buyer/seller, exact commitment — and marks the
   commitment consumed (one trip, one payment). `msg.sender != agentEscrow` reverts so
   nobody can burn a commitment outside a real settlement. Read-only `preview` for
   seller agents to wait for the right moment.

3. **Agents** (`scripts/agents/`): two independent CLI programs that hold no keys —
   they sign through the node (`eth_signTypedData_v4`; web3 7.16's `sign_typed_data`
   calls `eth_signTypedData`, which Hardhat rejects, so the raw RPC method is used)
   and send through unlocked accounts. EIP-712 hashing implemented independently in
   `common.py` and CROSS-CHECKED against the contract's `mandateId`/`acceptanceDigest`
   views before signing — the first run caught my own canonical-type bug (missing
   commas between members) exactly as intended. Buyer keeps a nonce wallet file; the
   mandate file is the agent-to-agent message. Seller holds stock (AES-256-GCM
   encrypted QC report + key, dossier artifacts) and the dishonest paths
   (`self-accept`, forged `--commitment`).

4. **Choreography** (`run_agents.py`): seven scenarios, each with its promised receipt;
   a relay account tampers a mandate IN FLIGHT (before the nonce is consumed — the
   first ordering was rejected for `NonceAlreadyUsed`, which proves the ordering
   matters as much as the check); `evm_increaseTime` + `evm_mine` for windows/expiry
   (eth_call runs against the last mined block, so the mine is required); reverts are
   simulated with eth_call so the demo never sends a failing tx. Transcript JSON feeds
   the dashboard.

5. **Test hardening**: +44 AgentEscrow unit tests, +12 invariant properties (18 total)
   with handlers driving open/fund/deliver/accept/claim/expire through valid and
   invalid paths. `forge test` output parsing in `make_evidence.py` now uses forge's
   own suite summary (69 passed / 0 failed) — invariant suites print one PASS line per
   phase, so name-counting drifted run-to-run.

6. **Slither gate**: `arbitrary-send-erc20` (High) on `fund` — false positive (the
   `OnlyBuyer` guard ties `r.buyer` to `msg.sender`) — fixed properly by pulling from
   `msg.sender` (same semantics, provably local source). Remaining Medium
   (`reentrancy-no-eth` on `releaseWithVerifier`) triaged as accepted with the full
   argument in the evidence file. Gate green: zero High, `--fail-high` exit 0.

7. **Pipeline/docs**: `agents.sh` + `make agents`; demo.sh step 5/7 = agents;
   `requirements.txt` pinned (web3 7.16.0, cryptography 44.0.3); dashboard "Agentic
   mandates" section; README rewritten around the v0.5 claims table (every receipt
   name verified against the test source — eight invented names caught and replaced
   before commit); CHANGELOG 0.5.0; this log; evidence regenerated as
   `docs/evidence/evidence-v0.5.0.json` (version now defaults from package.json),
   head pinned in README.

## Deliberately deferred (v1.0)

- Real LLM agent playing the buyer's policy (the demo agents are scripted CLIs by
  design — the contract guarantees are the point, not the policy).
- Verified agent identities, AP2 cart-hash linkage to a merchant catalog, human-tap
  consent flows; on-chain rendering of the scope hash.
- Real hardware (ESP32 + ATECC608B) and ZK range proofs (unchanged from v0.4).
