# Security Policy

## Scope

In-scope components, in trust-order:

1. **Smart contracts** (`contracts/`) — escrow rails, mandate verification,
   trip verification, evidence registry. Highest value at risk: escrowed
   stablecoin balances.
2. **Seller x402 server** (`seller/`) — payment header handling, disclosure
   boundaries (what a paid proof entitles the buyer to see).
3. **Firmware / device signing path** (`firmware/`, `scripts/verify_firmware_digest.py`) —
   the P-256 attestation digest scheme must stay byte-compatible with the
   on-chain verifier.
4. **Agent clients** (`agents/`) — mandate signing, receipt verification.

## Reporting

Open a **GitHub Security Advisory** (Security → Report a vulnerability) —
private by default, no disclosure deadline pressure. Do **not** open a public
issue for a suspected vulnerability.

We commit to: acknowledgment within 72h, a triage verdict within 7 days, and
credit for accepted reports in the CHANGELOG and release notes.

## Honest security posture (read before auditing)

This is a **reference implementation on testnet**, not an audited mainnet
system. What is true today:

- Static analysis: Slither with a triaged gate in CI (`scripts/audit.sh`) —
  upstream `lib/` filtered, every waiver documented, CI fails on new
  medium/high findings.
- Tests: 97 Foundry unit tests + a handler-based invariant suite
  (token conservation, no-stuck-funds, nonce one-shot, mandate immutability)
  running on every push.
- No independent audit has been performed. `docs/PRODUCTION-CHECKLIST.md`
  maps every gap between this repo and a mainnet deployment — multisig
  ownership, timelocks, device provisioning, audit plan.
- Contract ownership is a **single EOA burner key** — acceptable only because
  the deployment is testnet with trivial value at risk.
- The token is our own EIP-3009 stand-in ("Demo xUSDC"), *not* real USDC —
  so no real funds are custodied anywhere.

Known-and-accepted limitations are tracked in `docs/THREAT-MODEL.md`
(§ Known limitations). If you find something not listed there, that is a
finding — please report it.
