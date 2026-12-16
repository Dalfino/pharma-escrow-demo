# ADR-006: Post-quantum signatures off-chain, hybrid amortization on-chain

Status: accepted · Date: 2026-12 · Measured: docs/GAS.md

## Context
Shipment evidence is a long-lived artifact: it may be re-verified years after
settlement — inside the harvest window of a cryptographically-relevant
quantum computer ("harvest now, decrypt later" applies to *evidence*, not just
secrets). But on-chain PQ verification is brutally expensive: Fireblocks'
ML-DSA-44 Solidity verifier costs ~1.23M gas per check.

## Decision
Evidence packs carry **ML-DSA-44** signatures, verified **off-chain** today.
The production pattern is hybrid amortization: PQ verification runs once per
verifier contract deployment, after which ordinary settlements (~32k) and
proofs (~3.7k) inherit the PQ-vouched verifier — ≈38 settlements or ≈332
proofs per one PQ check.

## Consequences
+ Evidence is PQ-attested today without 1.23M-gas-per-verification.
+ Concrete migration path that never puts per-transaction PQ cost on users.
− Off-chain PQ verification is currently a trust anchor (auditor runs the
  verifier); the on-chain amortization step is future work (tracked in
  PRODUCTION-CHECKLIST §5).
