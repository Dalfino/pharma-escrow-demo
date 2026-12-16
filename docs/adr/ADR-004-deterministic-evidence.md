# ADR-004: Deterministic evidence derivation (no wall-clock timestamps)

Status: accepted · Date: 2026-12-15 · Origin: live Sepolia failure

## Context
The first live paid-proof purchase FAILED on-chain: the seller server had
committed the root using wall-clock reading timestamps; after a restart it
rebuilt the tree from the same trip data but with re-derived timestamps —
byte-different leaves against an immutable root. An auditor replaying the
evidence got FALSE exactly as the buyer did. The root is committed once, so
the evidence pipeline MUST be reproducible byte-for-byte.

## Decision
Trip ids and reading timestamps are **derived deterministically** from the
trip id hash. Wall-clock time is forbidden anywhere in evidence preimages.
Determinism is a protocol requirement (SPEC §4.3), regression-tested.

## Consequences
+ Evidence rebuilds are byte-identical; any auditor can re-derive leaves.
+ Restart- and migration-safe seller infrastructure.
− Reading timestamps are synthetic (monotonic indices), not wall-clock —
  acceptable: the *order and spacing* of readings is what matters, and true
  capture time still lives in the signed device payload.
