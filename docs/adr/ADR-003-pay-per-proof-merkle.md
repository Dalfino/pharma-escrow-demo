# ADR-003: Pay-per-proof Merkle disclosures instead of public telemetry

Status: accepted · Date: 2026-12 · Related: ADR-004

## Context
Publishing full telemetry on-chain makes every shipment auditable — and every
shipper's route, batch size, and excursion history public. Competing shipment
data is commercially sensitive; but "trust me, it was cold" is not verifiable.

## Decision
Commit **one Merkle root per trip** on-chain (`EvidenceMerkle`); readings stay
off-chain. Any individual reading becomes a purchasable disclosure whose
correctness the **chain itself** verifies (`verifyReading` — permissionless,
~3.7k gas). Leaves are double-hashed (`keccak256(keccak256(preimage))`) to
avoid preimage-brute-force over low-entropy encodings. The commit is
**once-per-trip, forever** — no root-shopping.

## Consequences
+ Privacy by default; selective, priced transparency for buyers/auditors/insurers.
+ Verification is trust-minimized: the contract, not the seller, vouches.
− An undisclosed reading is unverifiable *until* disclosed (mitigation: review
  window + disclosure marketplace before settlement; ExcursionInsuranceGate
  test shows the consumer pattern).
− Server availability becomes part of the disclosure path (see
  THREAT-MODEL §4.3).
