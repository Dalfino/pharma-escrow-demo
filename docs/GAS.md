# Gas economics (measured, v0.8.0)

Numbers below are forge `--gas-report` measurements on the actual repo contracts
(266 calls of transferWithAuthorization, 1,437 calls of verifyReading during the
test suites — not estimates).

## What the operations cost

| Operation | Avg gas | At Sepolia spot (~0.001 gwei) | At 10 gwei (L1 sanity) |
|---|---|---|---|
| `EvidenceMerkle.verifyReading` (one disclosure proof, 2–8 nodes) | **3,753** | ≈ $0.0000001 | ≈ $0.0004 |
| `EvidenceMerkle.commit` (whole trip: root + count + committer) | **113,081** | ≈ $0.000003 | ≈ $0.011 |
| `X402Token.transferWithAuthorization` (settle one x402 payment) | **32,126** | ≈ $0.0000008 | ≈ $0.003 |
| `X402Token.receiveWithAuthorization` (payee-pull variant) | **53,833** | ≈ $0.000001 | ≈ $0.005 |
| `X402Token.cancelAuthorization` (void an unused auth) | **37,903** | ≈ $0.000001 | ≈ $0.004 |
| `AgentEscrow` open + fund + settle (Stress suite, pinned ceiling) | < 1,200,000 | — | ≈ $0.12 |
| P-256 sensor verification (solidity fallback, measured v0.5) | ~900,000 | — | ≈ $0.09 |
| Deployment: EvidenceMerkle | 471,198 | — | ≈ $0.05 |
| Deployment: X402Token (full EIP-3009) | 1,126,238 | — | ≈ $0.11 |

## The benchmark that matters: post-quantum

Fireblocks published a FIPS-204 **ML-DSA-44 verifier on Ethereum at 1.23M gas**
(6.6× cheaper than prior art). Our numbers against it:

- One ML-DSA verification ≈ **1,230,000 gas ≈ 38× one x402 settlement (32k)**
  ≈ **332× one Merkle disclosure verify (3.7k)**.
- Our P-256 attestation (~900k) is *cheaper* than the ML-DSA verifier and
  available today; on RIP-7212 chains (Base et al.) the precompile collapses it
  to **~3k gas** — the same ballpark as a Merkle proof check.
- Design conclusion (already implemented): keep cheap **P-256 for liveness**
  (sensor quorum, per-reading attestations), reserve **ML-DSA for the durable
  evidence pack** (signed off-chain, hashes and roots on-chain). A trip of
  1,000 readings then costs 1 commit (113k) + N disclosures (3.7k each) —
  privacy scales linearly and cheaply instead of one 1.23M-gas PQ check per
  reading.

## What pay-per-proof costs a data market

At the x402 prices in the demo (1.0 mUSDC per disclosure):

- Seller revenue per proof: 1 mUSDC.
- Chain cost per proof: verifyReading is a VIEW (0 gas to the seller) — the
  buyer's on-chain check costs ~3.7k gas if they want the chain itself to
  arbitrate.
- Net margin per disclosure at L1 sanity prices: >99.9%.

That is the economic case for selective disclosure over "publish everything":
the trip stays private, single readings become a market, and the chain — not
the seller's word — is the arbiter of what was proven.
