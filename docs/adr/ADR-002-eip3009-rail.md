# ADR-002: EIP-3009 transferWithAuthorization over approve/transferFrom

Status: accepted · Date: 2026-12

## Context
Agent payments need one-shot, gasless-from-the-buyer's-standpoint
authorization with replay protection. The classic `approve` + `transferFrom`
dance grants open-ended allowances — a standing phishing surface and a bad
default for autonomous agents that sign many small payments.

## Decision
Settlement uses **EIP-3009** (`transferWithAuthorization`): the buyer signs an
EIP-712 authorization bound to chainId + token domain, the seller meta-settles
it, and the nonce is one-shot (`AuthorizationAlreadyUsed` on replay — verified
live). Our `X402Token` implements the same interface real USDC exposes, so
migration is a redeploy + address swap, not a redesign.

## Consequences
+ No allowances to revoke or exploit; every payment is an isolated signature.
+ Domain separator (name/version/chainId) blocks cross-chain replay.
− Requires the settlement token to support EIP-3009 (real USDC does; most
  ERC-20s do not).
− Meta-settlement means the seller pays settlement gas (~32k, docs/GAS.md).
