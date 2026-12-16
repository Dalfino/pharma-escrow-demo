# ADR-001: P-256 device attestation with a 2-of-3 quorum

Status: accepted · Date: 2026-12 · Supersedes: none

## Context
Sensor readings must be attributable to physical devices, not to whatever the
seller's server asserts. Pharma cold-chain monitoring devices (ESP32-class)
ship with hardware ECDSA P-256 secure elements; the EVM's native `ecrecover`
only handles secp256k1.

## Decision
Devices sign readings with manufacturer-provisioned **P-256** keys; public
keys are anchored once in `ComplianceCertificate` at registration. Trip
verdicts require a **2-of-3 quorum** of signed per-reading verdicts, so one
compromised or failed sensor cannot settle a shipment alone. Solidity
recovery is used today; chains shipping the **RIP-7212 precompile** get the
same verification ~300× cheaper (next deployment target: Base Sepolia).

## Consequences
+ Hardware-rooted device identity, one key per physical unit.
+ Quorum tolerates a single faulty/compromised sensor.
− Pure-Solidity P-256 recovery costs ~40k gas per signature (precompiled: ~3k).
− Key rotation is manual; no on-chain revocation registry yet (see
  PRODUCTION-CHECKLIST §3).
