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
