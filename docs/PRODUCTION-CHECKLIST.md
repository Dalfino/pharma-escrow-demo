# Production Checklist — from reference implementation to mainnet

What changes when real money rides on this. Each item states the current
state honestly and the production requirement. Nothing here is cosmetic.

## 1. Contract administration — **required before any real value**

| | Today (testnet) | Production |
|---|---|---|
| Owner | single EOA burner key | Safe multisig (2-of-3 minimum) |
| Upgrade path | redeploy-only (no proxy) | keep non-upgradeable OR timelocked proxy — decide and document |
| Emergency pause | none | pausability on escrow rails, gated to multisig |
| Parameter changes (min readings, temp band) | constructor-fixed | on-chain governance or redeploy, with migration docs |

Migration note: contracts are deliberately **non-upgradeable**; a parameter
change is a redeploy with a new address — acceptable while value is trivial,
a governance decision when it is not.

## 2. Settlement token — **rehearse before mainnet**

Today: `X402Token` "Demo xUSDC" implements the EIP-3009 interface real USDC
exposes. Required: a **rehearsal deployment against real USDC** on a fork or
Base Sepolia (USDC natively there), covering transferWithAuthorization
settlement, fee-on-transfer behavior (`AgentEscrow.locked` accounting already
handles fees — WeirdTokens suite), and blocklist interactions.

## 3. Device lifecycle — **required for physical truth**

| Gap | Today | Production |
|---|---|---|
| Provisioning | `scripts/device-register`, keys anchored in `ComplianceCertificate` | HSM-backed provisioning; tamper evidence |
| Revocation | none | on-chain revocation registry + quorum re-keying procedure |
| Rotation | manual | scheduled rotation with certificate chaining |
| Attestation cost | ~40k gas/signature (Solidity P-256) | RIP-7212 precompile (~3k) on Base (see ADR-001) |

## 4. Evidence availability — **required because roots are forever**

`EvidenceMerkle` commits are immutable; the *leaves* live on one HTTPS server.
Production: content-addressed evidence (IPFS/Arweave) + independent
replication, with the deterministic preimage scheme (ADR-004) making every
replica byte-identical. Add a "commit → replicate → disclose" pipeline with
replication receipts before accepting paid commitments from third-party
sellers.

## 5. Verification & assurance — **required for mainnet credibility**

- [x] Slither triaged gate in CI (waivers documented, fails on new med/high)
- [x] 9 suites / 95 tests + handler-based invariants (conservation,
      no-stuck-funds, nonce one-shot, ghost↔chain equality)
- [x] Weird-token adversarial suite (fee-on-transfer, rebasing behavior)
- [x] Measured gas economics (docs/GAS.md)
- [ ] **Independent audit** (scoped: escrow rails, verifier, EvidenceMerkle)
      with published report and finding-response log
- [ ] Extended invariant fuzzing campaigns (10M+ runs) in nightly CI
- [ ] Formal verification of the settlement state machine (SMT/Halmos) —
      invariants are fuzz-tested, not proven (THREAT-MODEL §4.6)
- [ ] Post-quantum amortized on-chain verifier (ADR-006 future work)

## 6. Operations — **required when someone else's money is stuck-able**

- Monitoring: settlement-event pipeline with alerting on anomalies
  (refund ratio, claim-before-review-window patterns, failed `verifyReading`)
- Incident runbook: pausable rails + a documented "seller key compromised"
  procedure (key rotation, mandate scope freeze, refund sweep)
- Multi-region seller server; disclosure SLA in the x402 catalog
- Legal: data-protection review for telemetry, eIDAS/ESIGN posture for PQ
  evidence, jurisdiction analysis for escrow-as-a-service

## 7. Chain and infrastructure

- Current: single-chain (Sepolia). Production target: **Base** — native USDC,
  RIP-7212 precompile, low fees for per-reading granularity.
- L2 sequencer trust: document refund paths under sequencer failure
  (forced-inclusion windows) in the seller operations manual.
