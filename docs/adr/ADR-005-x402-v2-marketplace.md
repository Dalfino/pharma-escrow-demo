# ADR-005: x402 v2 discovery + multi-resource pricing

Status: accepted · Date: 2026-12

## Context
A single hardcoded price/endpoint couples the buyer to the seller's private
interface and makes agent integration brittle. x402's value is that payment
is *discoverable* — an agent should land on a bare URL and know how to pay.

## Decision
Serve `/.well-known/x402` as a self-describing catalog (resources, prices,
settlement token, scheme). Multiple resources per trip at distinct prices:
dossier 2.5 xUSDC, single reading-proof 1.0 xUSDC, catalog and /verify free.
Clients MUST read prices from the catalog, never hardcode them (SPEC §7).

## Consequences
+ Zero-prior-knowledge integration: discover → 402 → sign → retry.
+ Price discrimination by granularity (buy one suspicious reading, not all).
− Catalog is seller-controlled (integrity of descriptions, not of proofs —
  proofs verify on-chain regardless).
