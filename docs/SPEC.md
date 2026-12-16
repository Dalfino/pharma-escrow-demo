# proof-of-cold — Protocol Specification

Version 0.8 (spec revision 1). Normative language: **MUST / MUST NOT /
SHOULD** per RFC 2119. The Solidity sources are the reference implementation;
where this spec and the code disagree, the code wins and the spec is in error
(file an issue).

## 1. Purpose

Cold-chain pharmaceutical shipments settle escrowed stablecoin payments based
on **device-attested temperature evidence**, while keeping detailed telemetry
**private by default**: only a Merkle root is committed on-chain, and
individual readings become **purchasable, chain-verifiable disclosures**.

## 2. Actors

| Actor | Role | Keys |
|---|---|---|
| Buyer agent | Signs mandates, funds escrows, purchases disclosures, verifies proofs | EOA (EIP-712 signer) |
| Seller agent | Commits trip evidence, serves the x402 marketplace, settles or refunds | EOA (server owner) |
| Sensors (×3) | Sign temperature readings with device P-256 keys | `ComplianceCertificate`-registered devices |
| Verifier contract | Converts a signed trip into an objective delivery proof for `AgentEscrow` | `IDeliveryVerifier` implementation |
| Evidence registry | Commits Merkle roots once per trip; verifies disclosures permissionlessly | `EvidenceMerkle` |
| Auditor / insurer | Anyone; verifies a paid disclosure on-chain without trust in the seller | read-only |

## 3. Mandates (AP2-style payment authorization)

The unit of agent-to-agent trade is a **Mandate** — an EIP-712 typed structure
signed by the buyer, executed by `AgentEscrow`:

```solidity
struct Mandate {
    address buyer;           // signs, funds; receives any refund
    address seller;          // paid on fulfilment
    address token;           // ERC-20 settlement token
    uint256 amount;          // exact, all-or-nothing
    uint64  expiry;          // no funding / no delivery at or after this time
    uint64  reviewWindow;   // Accept mode: buyer's response period, seconds
    bytes32 scope;           // keccak256 of the off-chain purchase description
    bytes32 deliverableHash; // Reveal: keccak(preimage) · Accept/Verifier: offer id
    address verifier;        // Verifier mode: IDeliveryVerifier, else address(0)
    uint256 nonce;           // buyer-scoped, one-shot
}
```

**Modes.** `Mode {Reveal, Accept, Verifier}`. `ProofKind {Reveal, Acceptance,
SilentBuyer, Verifier}`.

**State machine.**
`Status {Unused → Open → Funded → Delivered → Released | Refunded}`.

| Transition | Function | Guard highlights |
|---|---|---|
| → Open | `open(Mandate, signature)` | EIP-712 signature from `buyer`; `expiry` in future; nonce unused; `modeOf` consistent |
| Open → Funded | `fund(id)` | caller is buyer; before `expiry`; pulls exactly `amount` (records `locked` net of transfer fees) |
| Funded → Released | `releaseWithPreimage(id, preimage)` | Reveal: `keccak256(preimage) == deliverableHash` |
| Funded → Delivered → Released | `deliver(id, hash)` then `accept(id)` / `releaseWithAcceptance(id, sig)` | Accept: buyer accepts, or buyer's acceptance signature; seller may claim after `reviewWindow` |
| Funded → Released | `releaseWithVerifier(id, proof)` | Verifier: `IDeliveryVerifier.verify` returns true (cold-chain proof) |
| any funded → Refunded | `reject(id, reason)` (buyer, Accept) · `expireRefund(id)` (permissionless after `expiry`) · `claim(id)` (seller after `reviewWindow` in Accept) | `nonReentrant`; no path leaves funds stuck (invariant-tested) |

**Receipts.** Every settlement emits `MandateReleased` / `MandateRefunded`
with the settlement block — the on-chain receipt is the source of truth for
both agents' books (`invariant_ghostMatchesOnChain`).

## 4. Cold-chain trip evidence

1. **Trip run.** Three registered sensors sign readings
   `(deviceId, tripId, temperatureMilliC, takenAt, …)` with device P-256 keys.
   The trip verdict is the **2-of-3 quorum** over per-reading verdicts against
   the mandated milli-degree band (default 2.000–8.000 °C).
2. **Commit.** `EvidenceMerkle.commit(tripId, root, leafCount)` — **MUST** be
   called at most once per trip (reverts `TripAlreadyCommitted`; roots are
   immutable forever). Leaves are **double-hashed**:
   `leaf = keccak256(keccak256(abi.encode(reading)))`.
3. **Determinism (normative).** Trip identifiers and reading timestamps
   (**MUST NOT** use wall-clock time) are derived deterministically from the
   trip id hash, so an evidence tree rebuilt from the same trip data is
   byte-identical. Rationale: the root is committed once — a rebuild that
   diverges makes every future proof unverifiable. This rule was adopted after
   the live failure documented in the v0.8 release notes.
4. **Disclosure.** A Merkle branch plus the preimage proves one reading.
   `EvidenceMerkle.verifyReading(tripId, proof, leaf …)` re-derives the leaf
   and compares against the committed root — **permissionless, on-chain,
   trust-minimized** (gas ≈ 3.7k, `docs/GAS.md`).

## 5. x402 payment layer (seller HTTP surface)

Machine-payable HTTP, x402 v2 style. All prices in `xUSDC` (6 decimals,
EIP-3009 `transferWithAuthorization` — no allowances, no approvals).

| Resource | Method | Price | Semantics |
|---|---|---|---|
| `/.well-known/x402` | GET | free | Discovery catalog: resources, prices, settlement token, scheme |
| `/dossier/<tripId>` | GET | 2.5 xUSDC | Full evidence dossier (all readings, verdicts, device certs) |
| `/reading-proof/<tripId>/<idx>` | GET | 1.0 xUSDC | Single reading disclosure: Merkle branch + preimage, verifies on-chain |
| `/verify` | GET/POST | free | Auditor helper: verify any (proof, leaf) against the committed root |

**Flow (verified live on Sepolia, v0.8):** buyer discovers catalog → picks
resource → receives `402` + payment challenge → signs EIP-3009 authorization
→ retries with `X-PAYMENT` header → server settles on-chain
(`AuthorizationAlreadyUsed` on any replay) → serves the payload. A purchased
reading-proof then verifies **on-chain** against the committed root; a
tampered leaf returns FALSE from the contract itself.

## 6. Post-quantum posture

Evidence packs additionally carry ML-DSA-44 signatures verified **off-chain**
today (on-chain PQ verification ≈ 1.23M gas — measured, `docs/GAS.md`). The
intended production pattern (ADR-006): PQ verification runs once per verifier
contract, amortized over ordinary settlements/proofs (≈38 settlements or ≈332
proofs per one PQ check). P-256 device attestations migrate to the RIP-7212
precompile on chains that ship it (≈300× cheaper than Solidity recovery).

## 7. Versioning and compatibility

- Contracts are versioned SemVer; `AgentEscrow.VERSION` is
  machine-readable (`"0.5.0"` domain constant — do not bump casually: it is
  part of the EIP-712 domain separator).
- The x402 catalog is self-describing: clients MUST read prices and token
  from `/.well-known/x402` rather than hardcoding.
- Spec revisions: see git history of this file; substantive changes require a
  new entry in `CHANGELOG.md` and a green CI run including the invariant
  suite.
