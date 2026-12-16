# Threat Model

Honest model of what this system protects, who it assumes, and where it can
fail. Written for auditors and integrators, not for marketing.

## 1. Assets and adversaries

**Assets.** (a) Escrowed stablecoin balances in `ColdChainEscrow` /
`AgentEscrow`; (b) the integrity of trip evidence — whether "this shipment
stayed cold" can be forged, replayed, or selectively hidden; (c) the privacy
of telemetry that the shipper has *not* sold (pay-per-proof means undisclosed
readings must stay undisclosed); (d) availability — funds must never be
permanently stuck in an escrow.

**Adversaries.** A cheating seller (wants payment for a broken shipment); a
cheating buyer (wants a refund for a good shipment, or free access to
undisclosed readings); a compromised sensor (one of three devices); a
frustrated counterparty (DoS by silence); a front-running searcher (sees
mandates in the mempool).

## 2. Trust assumptions

| Assumption | Consequence if false |
|---|---|
| ≥2 of 3 registered sensors are honest (P-256-signed readings, quorum verdict) | A forged excursion or a hidden one can pass. Device keys are provisioned once via `scripts/device-register` and anchored in `ComplianceCertificate`; key rotation is manual today. |
| The seller's evidence server serves the *same* leaves it committed | Mitigated: the root is committed to `EvidenceMerkle` **once per trip, forever**; the chain verifies every disclosure against it. A cheating server is detectable, not preventable. |
| The seller does not withhold readings until after the review window | Mitigated economically: the mandate's review window and the disclosure marketplace exist precisely to surface breaches before settlement; `ExcursionInsuranceGate` shows the consumer pattern. |
| Sender of an EIP-3009 payment token has authorized it (on-chain `recoverAuthorization` check) | Replay/theft of payment headers fails with `AuthorizationAlreadyUsed`; different-chain replay fails on `invalid domain` (name/version/chainId in the domain separator). |
| Block timestamps are approximately honest | Deadline/refund windows use `block.timestamp`; the known race surface (silent-buyer timeout vs review-window reset) is documented, tested, and was observed live on Sepolia — the contract behaved correctly. |

## 3. Attack surface and mitigations

| Vector | Mitigation | Status |
|---|---|---|
| Replay a paid x402 payment header | EIP-3009 nonce, one-shot; contract reverts `AuthorizationAlreadyUsed` | Verified **live** (Sepolia receipt in README) |
| Forge a Merkle disclosure for a reading that never happened | `EvidenceMerkle.verifyReading` re-derives leaf from preimage and compares to the immutable committed root; double-hash leaves | Verified **live**: paid proof TRUE, tampered leaf FALSE |
| Root-shopping (commit a clean root, keep a dirty one in reserve) | One commit per trip id, permanent (`TripAlreadyCommitted`) | Enforced on-chain |
| Ship evidence that rebuilds differently after a server restart | Determinism rule: trip ids and reading timestamps derive from the trip id hash; wall-clock timestamps are forbidden | Found live the hard way — the paid proof failed on-chain exactly as an auditor's would; now a protocol rule (ADR-004) |
| Whole-degree truncation hides an 8.4 °C excursion | Milli-degree band in verifier | Fixed in v0.2, regression-tested |
| Settlement with zero readings | `minReadings` clean readings required before release | Fixed in v0.1 |
| Funds locked forever if counterparty disappears | Deadline + permissionless timeout refund on every rail | Tested + live-verified (v0.6 receipt) |
| Reentrancy on settlement paths | checks-effects-interactions + `ReentrancyGuard` | Tested (WeirdTokens suite) |
| Mempool front-running of a mandate | Mandate binds buyer/seller/amount/trip; execution can only settle into the escrow it names | Accepted residual: mandate *visibility* is not protected (no commit-reveal) |
| Ghost state divergence between agent bookkeeping and chain | `invariant_ghostMatchesOnChain` in the handler suite | CI-enforced |

## 4. Known limitations (accepted, on testnet)

1. **EOA-owned contracts.** All deployable authority sits with one burner key.
   Production requires a Safe multisig (+ optional timelock) —
   `docs/PRODUCTION-CHECKLIST.md` §1.
2. **Stand-in token.** "Demo xUSDC" mimics real USDC's EIP-3009 interface;
   real USDC implements the same flows, so migration is a redeploy + address
   change, but it has not been rehearsed.
3. **Centralized seller server.** Discovery, dossier, and proofs come from one
   HTTPS endpoint. The *chain* verifies disclosures, but availability and
   dossier honesty are server-side. Production: content-addressed evidence
   (IPFS) + replicator.
4. **Privacy of the dossier.** The paid dossier is delivered over TLS and not
   itself encrypted; pay-per-proof protects *undisclosed readings*, not
   TLS-level eavesdroppers.
5. **Post-quantum signatures are off-chain.** ML-DSA-44 evidence packs verify
   off-chain (on-chain PQ verification measured at ~1.23M gas,
   `docs/GAS.md`); the hybrid pattern is ADR-006.
6. **No formal verification.** Invariants are fuzz-tested, not proven.
