# Ecosystem position — papers, competitors, narrative, SWOT (v0.7.0)

Where this repo sits in the three narratives it deliberately bridges: **agentic
payments**, **RWA / pharma cold-chain**, and **post-quantum evidence**. Researched
2026-12; every external claim below traces to a source found in that sweep.

## 1. The papers and standards that shape the design

- **FIPS 204 — ML-DSA (NIST, Aug 2024).** The finalized lattice signature
  standard. ML-DSA-44/65/87 signatures are 2,420 / 3,309 / 4,627 bytes — sizes
  that define what "post-quantum on-chain" can mean. Our evidence pack ships
  ML-DSA signatures precisely because they will outlive ECDSA's quantum
  horizon; the *pack* is signed post-quantum even where the chain's
  transactions are not yet.
- **arXiv 2609.24689 (2026).** Surveys ML-DSA as "the cleanest transaction
  signature candidate among the finalized NIST lattice schemes" — independent
  support for choosing ML-DSA over SLH-DSA (larger, slower) or Falcon
  (unfinalized at signing time for many profiles).
- **Fireblocks engineering (2026).** A FIPS-204-compliant ML-DSA-44 verifier
  runs on Ethereum at **1.23M gas — 6.6× cheaper than prior art**. This is the
  benchmark our roadmap aims at: our P-256 device attestation costs ~0.9M gas
  via the solidity fallback today, and ~3k gas where RIP-7212 is live —
  meaning an ML-DSA verifier landing at 1.23M is *more* expensive than our
  P-256 path but is the price of quantum resistance, and the two compose
  (P-256 for cheap liveness, ML-DSA for the durable pack).
- **Gaynor et al., PMC11073477 (2024, cited 36×).** Blockchain-for-pharma
  survey; its conclusion — blockchain helps exactly where **multi-party trust
  and provenance** dominate — is the niche this repo operationalizes with
  device-attested telemetry rather than just "we put data on a ledger".

## 2. The agentic-payments standards war (2026)

Six protocol families now compete to be the payment layer for autonomous
agents (per the crossmint/reap/fireblocks/meshpay comparison wave):

| Protocol | Backer | Layer | Status vs. us |
|---|---|---|---|
| **x402** | Coinbase (+ many) | HTTP-402 per-request payment, EIP-3009 or Permit2 | **We are native**: `X402Token` is a full EIP-3009 rail; the dossier demo settles a real 402 purchase on-chain and refuses replayed headers |
| **AP2** | Google | Mandated, auditable agent payments (EIP-712 "cart mandates") | **Our `AgentEscrow` is the missing settlement layer**: AP2 describes mandates; we enforce them on-chain — status-gated, role-gated, one-shot nonces, expiry refunds |
| **ACP** | Stripe + OpenAI | Checkout flows between agents and merchants | Off-chain rails; our mandate escrow could settle ACP-style checkouts permissionlessly |
| **UCP** | (industry) | Universal commerce protocol | Same relationship as ACP |
| **Visa Intelligent Commerce / Mastercard Agent Pay** | card networks | Card rails for agents | Orthogonal; an on-chain escrow is what card rails cannot offer: atomic release/refund and permissionless expiry |

The open insight: everyone is designing *mandates*; almost nobody ships
*mandate settlement on a public chain*. The silent-buyer race we hit live on
Sepolia (claim vs. review-window reset) is exactly the class of bug that
off-chain protocol specs paper over.

## 3. RWA / pharma cold-chain: who else is here

- **Scale:** on-chain RWA reached **$41.6B (Stobox, Nov 2026)**; tokenized
  equities doubled to **$1.89B (insights4.vc, mid-2026)**. Institutional
  capital wants *verifiable linkage to physical reality* — which is what our
  2-of-3 device quorum + PQC evidence pack provides for one asset class
  (shipped pharma) end to end.
- **Pharma incumbents:** **MediLedger/Chronicled** owns the US DSCSA
  compliance consortium lane; **IBM Food Trust** is the enterprise lineage;
  **VeChain / OriginTrail / Ambrosus** carry public-chain toolchains. None of
  them make *payment settlement* contingent on *attested telemetry* — they
  record data, we settle money on it atomically with all-or-nothing refunds.
- **GitHub/HF ecosystem:** x402 SDKs and facilitators are multiplying;
  agent-payment datasets/models on Hugging Face are nascent. A repo that ships
  contracts + agent code + an MCP server + live transcripts is a rarity:
  most competitors are SDKs without settlement semantics, or papers without
  code.

## 4. SWOT

**Strengths**
- Live receipts, not slideware: 5 contracts on real Sepolia, a 7-mandate suite
  settled 4/3/0 with exact token conservation, an x402 purchase settled
  on-chain, and a replayed payment header refused by a burned nonce.
- 89 tests + invariants + fuzzing + weird-token resistance + stress volume;
  balance-delta accounting closes the fee-on-transfer trap; the reentrancy
  mock forced a genuine CEI-order fix in `fund()`.
- Three-protocol fluency in one repo: EIP-3009 (x402), EIP-712 mandates
  (AP2-shaped), P-256 device attestation (ATECC608B), ML-DSA packs (FIPS 204).
- Keyless verification + read-only MCP: any LLM can audit; nobody needs an API
  key to reproduce.

**Weaknesses**
- Solo-maintained, unaudited (Slither clean ≠ audited).
- Demo tokens, not real USDC; one chain (Sepolia) live; no physical ATECC608B
  hardware in the loop (firmware digest path defined, device simulated).
- Source verification pending on Sourcify's solc-fetch outage (fallback
  shipped, one-command retry).
- Documentation breadth (a real EPCIS/DSCSA mapping is not written yet).

**Opportunities**
- RIP-7212 chains (Base et al.): the P-256 precompile collapses sensor gas
  ~300× — a Base deployment is the single highest-leverage next move.
- x402 facilitator mode: the same server pattern settles *any* resource the
  seller defines; multi-resource + facilitator-as-a-service is a natural v0.8.
- MediLedger-adjacent pilots (DSCSA EPCIS mapping onto mandate scopes).
- MCP distribution: Claude/Cursor users can point at the server today.
- Hackathons and grants: EF, Optimism RPGF, and x402 ecosystem bounties all
  match this stack.

**Threats**
- Protocol wars: if x402/AP2/ACP absorb settlement, standards become the moat
  — our defense is the on-chain enforcement semantics they don't ship.
- Enterprise incumbents (consortium access, hardware partners) move slowly but
  own distribution to pharma.
- Precompile divergence across L2s breaks portability; the solidity fallback
  exists precisely for chains without RIP-7212.
- Quantum migration timelines are long; the PQC angle may stay narrative
  rather than urgent for years.

## 5. Positioning statement

> The open-source repo where an autonomous agent **pays** for a physically
> attested service with a signed, revocable, auditable mandate — settles on a
> public chain — and any LLM can verify the whole story over MCP, keylessly.

## 6. Roadmap deltas from this analysis

1. Base Sepolia deployment (RIP-7212 precompile benchmark vs. our 0.9M-gas
   fallback) — needs only a Base faucet dose.
2. x402 multi-resource facilitator (v0.8).
3. ML-DSA-44 on-chain verifier experiment targeting the 1.23M-gas benchmark.
4. AP2 conformance: map AP2 cart-mandate fields onto `AgentEscrow.Mandate`
   and publish the mapping table.
5. DSCSA/EPCIS scope mapping document for pharma buyers.
6. CI job: nightly Sourcify retry until verification closes.
