![proof-of-cold banner](docs/assets/banner.png)

[![ci](https://github.com/Dalfino/proof-of-cold/actions/workflows/ci.yml/badge.svg)](https://github.com/Dalfino/proof-of-cold/actions/workflows/ci.yml)
[![nightly](https://github.com/Dalfino/proof-of-cold/actions/workflows/nightly.yml/badge.svg)](https://github.com/Dalfino/proof-of-cold/actions/workflows/nightly.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![tests](https://img.shields.io/badge/foundry-9%20suites%20%2F%2095%20tests%20%2B%20invariants-2ea44f)
![solidity](https://img.shields.io/badge/solidity-%5E0.8.26-363636)
![live](https://img.shields.io/badge/Sepolia-live%20%26%20verified-brightgreen)

# Pharma Cold-Chain Micro-Escrow — v0.8

A **reference implementation** of an **IoT-triggered escrow protocol**: temperature telemetry from a
panel of pharmaceutical shipment sensors controls whether a stablecoin payment is
released or refunded — with a **2-of-3 quorum verdict**, **P-256 device attestation**
(the ATECC608B digest scheme, verified on-chain), and an **ML-DSA-signed (FIPS 204,
post-quantum) evidence pack**. v0.5 adds the payment rail the IoT escrow was missing:
**`AgentEscrow`**, an AP2-style **signed-mandate escrow for agent-to-agent trade** — a
buyer's wallet signs an EIP-712 mandate, agents trade through it, and a device-attested
cold-chain trip can serve as the objective delivery proof. Built to showcase my
transition from **IoT & Data Engineering** into **Real-World Asset (RWA) Tokenization**
in banking.

![Demo](demo.gif)

## Project maturity

This repo is a **reference implementation on Sepolia testnet** — engineering
discipline of a production system (CI, static-analysis gate, invariant
suite, live receipts), but **not audited, not multisig-governed, and not
cleared for real funds**. The path from here to mainnet is mapped item by
item in [docs/PRODUCTION-CHECKLIST.md](docs/PRODUCTION-CHECKLIST.md).

| Document | What it is |
|---|---|
| [docs/SPEC.md](docs/SPEC.md) | Normative protocol spec: actors, mandate state machine, x402 surface, verification semantics |
| [docs/THREAT-MODEL.md](docs/THREAT-MODEL.md) | Assets, adversaries, trust assumptions, mitigations, known limitations |
| [docs/adr/](docs/adr/) | Architecture decision records (P-256 quorum, EIP-3009 rail, pay-per-proof, determinism, x402 v2, PQ roadmap) |
| [SECURITY.md](SECURITY.md) | Reporting policy and honest security posture |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Ground rules: claims carry receipts, new behavior = new test |
| [docs/GAS.md](docs/GAS.md) | Measured gas economics incl. the post-quantum amortization math |
| [CHANGELOG.md](CHANGELOG.md) | Release history, Keep-a-Changelog format |

## What v0.8 adds (all shipped, all measured)

| Feature | What it is | Receipt |
|---|---|---|
| **Pay-per-proof privacy** | `EvidenceMerkle`: a trip is committed as ONE Merkle root (nothing revealed); individual readings are disclosed later with inclusion proofs **verifiable on-chain by any contract**. `x402/seller_api.py` v2 sells them: `/.well-known/x402` discovery catalog, `/dossier` at 2.5 mUSDC, `/reading-proof/<trip>/<idx>` at 1 mUSDC, free `/verify` for auditors. The demo buys the hidden excursion reading and the chain itself confirms the paid proof TRUE and a tampered leaf FALSE | 8 forge tests (forged-temperature, tampered-proof, cross-trip isolation, re-commit reverts, 512-run fuzz) + full anvil v2 flow |
| **On-chain consumer seam** | `ExcursionInsuranceGate` pattern: an insurer contract pays only when a disclosed reading is *provably* a breach — no trust in the discloser, only in the committed root | `test_InsuranceGatePaysOnDisclosedExcursion` |
| **Triaged Slither gate** | `scripts/audit.sh`: filters upstream-audited `lib/`, enforces a documented allowlist of 4 triaged findings, fails on any NEW medium/high. CI upgraded | gate PASS: 0 untriaged findings on repo contracts |
| **Measured gas economics** | `docs/GAS.md`: verifyReading 3.7k gas, x402 settlement 32k, vs the Fireblocks ML-DSA-44 verifier at 1.23M (38 settlements / 332 proofs per one PQ check) — the P-256-liveness + ML-DSA-durable-pack split, measured not estimated | forge `--gas-report` (266 settlement calls, 1,437 proof verifies) |
| **Ecosystem position (researched)** | x402 now has a foundation + Microsoft/Cloudflare SDKs — all monetizing APIs; nobody gates x402 on attested physical evidence, and selective disclosure exists only as academic papers. That gap is this repo's niche | `docs/ECOSYSTEM.md` |

## Live deployment (v0.8.0 — real Sepolia, chain 11155111)

Deployed 2026-12-15 by a throwaway burner (`0xf5389523FEd0EE9A87634E82E3576729ea5cd0d9`),
funded with 0.05 test ETH from a no-login faucet. Total gas burned across the
whole live campaign — 6 contract deploys, account fundings, two full agent
suites (29 transactions), and the live x402 purchases on real 12-second blocks:
**< 0.001 SepETH**.

| Contract | Address |
|---|---|
| X402Token "Demo xUSDC" (EIP-3009) | [`0x231aC59b2bd3a85Af88E1F148964CBE162e8bCd0`](https://sepolia.etherscan.io/address/0x231aC59b2bd3a85Af88E1F148964CBE162e8bCd0) |
| ComplianceCertificate | [`0x7BA840ef89147b3EA200b7a79B429a7eD5Dd6478`](https://sepolia.etherscan.io/address/0x7BA840ef89147b3EA200b7a79B429a7eD5Dd6478) |
| ColdChainEscrow | [`0xaAcB8a08E9fdc41154a8FEA3cfd942e4B3d27aed`](https://sepolia.etherscan.io/address/0xaAcB8a08E9fdc41154a8FEA3cfd942e4B3d27aed) |
| AgentEscrow (mandate rail) | [`0x5d7A05F30df687B627Fe17bE7deAc8e63F721823`](https://sepolia.etherscan.io/address/0x5d7A05F30df687B627Fe17bE7deAc8e63F721823) |
| ColdChainTripVerifier | [`0xb11e9e619c2701dB6F79742235c46975c8d5d31c`](https://sepolia.etherscan.io/address/0xb11e9e619c2701dB6F79742235c46975c8d5d31c) |
| **EvidenceMerkle (pay-per-proof registry, v0.8)** | [`0x3C2296b94a1731e970D24EfE3081Ff5CD450aD34`](https://sepolia.etherscan.io/address/0x3C2296b94a1731e970D24EfE3081Ff5CD450aD34) |

**Live receipts (v0.8 suite):** 15 mandates — **5 released, 7 refunded** (both
counters read back from the chain via `eth_call`; 2 still open/funded). Six of
seven scenarios green with per-step block numbers; the `silent-buyer` receipt
flag is the known public-RPC wait-window artifact — its claim **settled** (the
counters prove it), matching the v0.6 race finding.

**Live pay-per-proof purchase (the v0.8 headline):** the buyer agent discovered
`/.well-known/x402`, paid **2.5 xUSDC** for the dossier
([tx 0x7abbd422…](https://sepolia.etherscan.io/tx/0x7abbd422adb8338763b6fbaaf2317f276c1dfd663742fdaf7f6b9328c2c307ea)),
paid **1 xUSDC** for the Merkle disclosure of reading #3 — the hidden +8.3 °C
excursion ([tx 0x26eda305…](https://sepolia.etherscan.io/tx/0x26eda3058dcb4d6d09361ac689d85a975b66a54eabf5aaf0fbc2851ee1d61eca)) —
and `EvidenceMerkle.verifyReading` returned **TRUE on-chain** for the paid
proof and **FALSE** for a tampered leaf. A replayed payment header was refused
with `AuthorizationAlreadyUsed`. Trip `0xd0d0a2e3…` is kept as honest history:
it was committed with wall-clock reading timestamps before determinism became a
protocol rule, so its root can never be re-proved — the canonical demo trip is
`0x9c7c0e8d…`.

**Verification status (honest):** sources were submitted keylessly to Sourcify
(v2 API, standard-JSON input, creation-tx linked) — but Sourcify's solc fetcher
is currently failing server-side for 0.8.26 ("Failed fetching solc for platform
bin"), and the official Sepolia Blockscout instance has verification endpoints
disabled. Both fallbacks ship in-repo (`scripts/verify_sourcify.py`,
`scripts/verify_blockscout.py` — no API key in either); verification completes
with one command whenever the service recovers. The bytecode is verifiable by
anyone from the git sources meanwhile.

## What the contracts claim (with receipts)

| Claim | Receipt |
|---|---|
| **A tampered mandate cannot open the escrow**: a compromised relay that intercepts the buyer's signed mandate, bumps the amount 250 → 2,500 USDC and tries to submit it is rejected with `InvalidMandateSignature` — the EIP-712 signature is over the exact original fields, nothing is ever locked | Live: agents scenario `reveal` (deploy/agents-transcript.json); unit tests `test_TamperedMandateCannotOpen`, `testFuzz_TamperedMandateCannotOpen`, `test_MandateSignedByImpostorCannotOpen` |
| **Delivery and payment settle in the same block** (Reveal mode): presenting the preimage of the committed hash pays the seller in that same transaction — `settlementBlock` equals the reveal tx's block | Live: `reveal` scenario (block 26 == settlementBlock 26); unit test `test_RevealReleasesToSellerInOneCall` |
| **A seller cannot accept for the buyer**: redeeming an acceptance signed by the seller's own key reverts `InvalidAcceptanceSignature`; only a signature over the acceptance digest that recovers to the mandate buyer passes | Live: `acceptance` scenario; unit test `test_ForgedOrMismatchedAcceptanceRejected` |
| **Silence is acceptance, with a hard backstop**: if the buyer's agent never responds inside the mandate's review window, the seller can `claim` (proof kind `SilentBuyer`); before the window closes the claim reverts `ReviewWindowStillOpen` | Live: `silent-buyer` scenario + a real-sepolia claim at block 12335770 (tx 0x6f9a2c3a…c0046); unit test `test_SellerClaimsAfterSilentReviewWindow` + invariant `noEarlyClaim` |
| **An artifact that fails the buyer's pre-declared policy is rejected on-chain and refunded atomically** — the buyer rejects with the reason, escrow returns the exact amount | Live: `rejection` scenario (dossier with 1 excursion → refunded); unit test `test_BuyerRejectRefunds` |
| **No valid proof in time → funds stay frozen, then the buyer gets them back**: a wrong key reverts `InvalidDeliveryProof` (nobody can withdraw), a delivery after expiry reverts `MandateExpired`, and the permissionless `expireRefund` returns the funds to the buyer | Live: `tamper-expiry` scenario; unit tests `test_WrongPreimageCannotRelease`, `test_LateDeliveryAfterExpiryReverts`, `test_ExpireRefundIsPermissionless` + invariant `pastDeadlineIsAlwaysRefundable` |
| **A forged verifier proof is refused; the device-attested trip settles the invoice** (Verifier mode): the mandate binds an `IDeliveryVerifier`; a forged commitment reverts `InvalidDeliveryProof`, while the real, released, majority-clean trip's evidence commitment pays the seller | Live: `attested-trip` scenario; unit tests `test_VerifierRejectsWrongProof`, `test_AttestedTripSettlesTheMandate`, `test_TimedOutTripIsNotADelivery`, `test_BreachedTripIsNotADelivery` |
| **One trip, one payment**: a consumed evidence commitment never verifies again — one attested shipment cannot settle a second mandate | Live: `one-trip-one-payment` scenario; unit test `test_OneTripSettlesOnlyOneMandate` + invariant `noForgedDeliveryProof` |
| **Proof modes are enforced by the contract, not by the agents**: a Reveal mandate cannot be settled with an acceptance or a verifier proof and vice versa | Unit test `test_ProofModeCannotBeSwapped` + invariant `noModeSwap` |
| **Smart-wallet (ERC-1271) buyers work**: mandates signed by an `isValidSignature` contract pass; the escrow uses `SignatureChecker`, not raw `ecrecover` | Unit tests with a mock ERC-1271 wallet (valid + invalid) |
| Mandates are **one-shot per nonce, role-gated and status-gated**: nonce replay, seller opening the buyer's mandate, funding twice, settling twice — all revert | AgentEscrow unit suite + invariants `accessControlHolds`, `escrowHoldsExactlyOpenPositions` |
| **A stolen sensor EOA cannot forge readings**: every reading must carry a valid P-256 signature from the sensor's registered device key over `sha256(abi.encode(sensor, temp, deviceTimestamp, readingIndex))` — the ATECC608B digest scheme | Unit tests `test_StolenSensorEoaCannotForgeReadings` (wrong key + calldata-tamper), `test_ReplayedSignatureRejectedByReadingIndex`, `test_DeviceTimestampSkewReverts`; verified live: 30/30 device-signed readings accepted on-chain |
| One tampered sensor cannot kill the payment: **strict panel majority (2-of-3)**; a breached majority refunds — all-or-nothing | Unit tests + live demo (`DEMO_BREACH=1` / `=2`) |
| Token conservation across all contracts — no partial release, no leaks | Invariants `tokenConservation` (ColdChain) + `tokenConservation`, `sellerPaidExactlyReleased`, `noFundsStuck`, `ghostMatchesOnChain` (AgentEscrow) |
| Every reading extends an on-chain keccak **evidence hash chain** — sensor-attributed | `evidenceHash` chain reconstruction matches the on-chain commitment **byte-for-byte** over 30 live readings |
| The off-chain evidence pack is **ML-DSA-44 signed (FIPS 204, post-quantum)** and tamper-evident | `make_pack.py` + `verify_pack.py`; forged pack fails verification |
| Static analysis gate: **zero High findings** in project contracts | Slither `--filter-paths lib/ --fail-high`, triage in the evidence file (1 accepted Medium + documented Lows) |
| 69 tests pass on every push | CI (`forge test`: 67 unit-test names + 2 invariant suites covering 18 invariant properties over ~8k fuzz calls/run) |

**Evidence file:** [docs/evidence/evidence-v0.5.0.json](docs/evidence/evidence-v0.5.0.json) —
tamper-evident hash chain over the test-suite result and the Slither scan.
Head hash (pin):

```
4f41be87077092c05cb26a0339646b53c0f006c54232f683d421c3ca47b5624c
```

Verify it yourself: `python3 scripts/verify_evidence.py`

**Agent transcript** (per demo run): `deploy/agents-transcript.json` — every scenario
step with tx hashes, blocks and revert names; rendered in the dashboard's
"Agentic mandates" section.

## The agent trade, in one flow (AP2-inspired)

1. **Intent → Mandate.** The buyer's agent builds a `Mandate` from an offer — seller,
   token, exact amount, expiry, review window, scope hash, deliverable hash, optional
   verifier — and the buyer's **wallet signs it** (EIP-712, `eth_signTypedData_v4`).
   The agent can never spend outside what the wallet signed.
2. **The signed mandate is the agent-to-agent message.** It travels as a file; the
   seller's agent submits it (`open`), the buyer's agent funds it (`fund`) — and a
   relay that tampers with it in flight is rejected by the signature check.
3. **Fulfillment picks one of three proof modes, chosen by the mandate and ENFORCED
   by the contract** (not by the agents):
   - **Reveal** — digital goods: anyone presenting the preimage of the committed hash
     pays the seller in the same block (the buyer's agent decrypts the purchased file
     with the key the receipt leaks and verifies it);
   - **Accept** — reviewed artifacts: the seller announces the artifact hash, the
     buyer's wallet signs an `Acceptance` off-chain, the seller redeems it; silence
     inside the review window lets the seller `claim`;
   - **Verifier** — physical goods: the mandate binds `ColdChainTripVerifier`, so the
     seller is paid only when the trip escrow actually RELEASED with a clean panel
     majority for the same buyer/seller and the exact evidence commitment — one trip
     settles one mandate.
4. **Timeouts are permissionless.** An expired undelivered mandate is refundable by
   anyone — funds can never be stuck by a missing agent.

Run it: `make agents` — a fresh node, the full stack, and seven scripted scenarios
(tamper, reveal, acceptance, silent buyer, rejection, frozen funds, attested trip,
replay) each ending in the receipt it promised; exit code 0 only if every scenario
passes.

## What it does

1. `make demo` starts a local chain, generates **P-256 device keys** (ATECC608B
   stand-in, `devices.json`), deploys **MockUSDC + ComplianceCertificate +
   ColdChainEscrow + AgentEscrow + ColdChainTripVerifier** (each sensor bound to its
   device public key), and writes `deploy/latest.json` (single source of truth — no
   address copy-pasting).
2. The Python panel simulates **10 rounds × 3 sensors** in **milli-degrees Celsius**,
   each reading **device-signed exactly like the secure element would** (ECDSA over
   P-256 of the SHA-256 digest, low-s). `DEMO_BREACH` selects the story:
   - `DEMO_BREACH=0` — all clean → 1,000 USDC released + certificate NFT minted;
   - `DEMO_BREACH=1` (default) — sensor 3 reports **8.4 °C** → **still released**:
     one compromised sensor cannot kill the payment, and its readings are excluded
     from the evidence gate;
   - `DEMO_BREACH=2` — two sensors breach → panel majority verdict → buyer refunded.
3. The trip log is reconstructed off-chain, ML-DSA-44-signed as an evidence pack, and
   verified against the on-chain commitment.
4. Two **scripted agents** then trade through `AgentEscrow` across seven scenarios
   (above) — the dashboard shows the trip chart plus the agentic-mandates table.

## Quick start (one command)

```bash
make demo    # full pipeline: node + deploy + trip + agents + evidence pack + dashboard
make agents  # agent-trade demo only: fresh node + deploy + seven scenarios
```

Prereqs: Node 20+, Python 3.11+ (`pip install -r requirements.txt`, auto-installed),
OpenSSL 3.5+ (ML-DSA), [Foundry](https://getfoundry.sh) (`foundryup`).

Other commands: `make test` (Foundry suite) · `make verify` (headless end-to-end run) ·
`make evidence` (regenerate + verify evidence chain) · `make clean`.

## Sepolia (extra, not the default path)

The demo is fully local and needs nothing but Foundry. On Sepolia the same stack runs
for real: **every signature is made locally** (the agents hold a generated keyset,
`deploy/testnet-keys.json`, gitignored — nothing is ever handed to the RPC to sign),
fees are EIP-1559, and the settlement token by default is a **clearly-labeled demo
MockUSDC** (`mUSDC`, publicly mintable — set `TOKEN_ADDRESS` for real USDC). Requires
a funded **throwaway** key as the deployer (it tops the agent accounts up with gas
money, `FUND_ETH` per account):

```bash
cp .env.example .env    # set SEPOLIA_RPC_URL + SEPOLIA_PRIVATE_KEY
make testnet            # deploy → keyless Sourcify verification → seven agent scenarios
```

`make testnet` runs `scripts/testnet.sh`: deploy with key-based signing (re-run reuses
the live deployment unless `REDEPLOY=1`), **Sourcify verification without any API key**
(`scripts/verify_sourcify.py`, standard-JSON + creator tx hash), then the full agent
suite against the live contracts. Two things differ from the local demo by necessity:
time travel does not exist on a real chain (`AGENTS_TESTNET=1` shrinks every scenario
window and the waits pass in real time), and the deployed `ColdChainEscrow`'s buyer is
the buyer keyset account — the buyer's wallet deploys their own escrow. Never use a
mainnet key.

## The contract, in one paragraph

`ColdChainEscrow` (v0.5) holds an ERC20 amount funded by the buyer at `startTrip(amount,
duration)`. A **panel** of registered sensor EOAs — each bound to a **P-256 device
public key** at deploy — posts device-signed readings in milli-degrees; the contract
re-derives the ATECC608B digest and verifies the ECDSA signature on-chain (low-s
enforced, 15-minute device-clock tolerance), flags out-of-band readings per sensor, and
extends a sensor-attributed keccak hash chain. `endTrip` (any panel member) applies the
**strict-majority verdict**: breached majority → refund; clean majority + ≥`minReadings`
**clean** readings → release to seller + certificate mint (non-blocking — a broken
certificate can never trap the payment). `timeoutRefund` is permissionless past the
deadline. `AgentEscrow` (v0.5) is a separate, token-agnostic escrow for agent trade:
a buyer-wallet-signed EIP-712 `Mandate` (one-shot nonce, ERC-1271-aware) opens a
position that settles through the proof mode the mandate chose — `Reveal` (preimage
pays in one block), `Accept` (announced artifact + buyer acceptance, or
silence-is-acceptance `claim`), or `Verifier` (an external `IDeliveryVerifier` decides)
— with permissionless `expireRefund` on top. `ColdChainTripVerifier` adapts the trip
escrow into that verifier interface: released, majority-clean, same parties, exact
evidence commitment, consumed commitments can never verify again. Custom errors
everywhere, checks-effects-interactions, `ReentrancyGuard`, SafeERC20.

## Honest weaknesses (what this is NOT)

- **The "agents" are scripted CLIs, not autonomous LLM agents.** The demo proves the
  CONTRACT's guarantees (signed mandates, enforced proof modes, timeout refunds) with
  deterministic Python programs; the interesting question for real agents — what a
  policy should refuse — is only sketched by the buyer's review policy.
- **Mandate identity is the wallet's key, not a verified agent identity.** AP2's full
  model (verified agent IDs, human-present + human-on-tap consent categories, cart
  hash linkage to a merchant catalog) is out of scope; a mandate here is an
  authorization over one payment, not a shopping session.
- **The scope hash is opaque on-chain.** `bytes32 scope = keccak(description)` anchors
  the off-chain description, but nothing on-chain renders what was bought — a dispute
  still needs the off-chain files.
- **Device keys are software-held in the demo.** `devices.json` emulates the
  ATECC608B; on real hardware the chip holds the key in silicon and never exports it.
  The contract only sees signatures, so swapping in real chips changes nothing
  on-chain — but the demo cannot prove a key actually lives in hardware (that is the
  v1.0 ESP32 slice).
- **Who registers device keys is still the deployer.** A production system needs a
  key-ceremony / PKI story for binding device identities at manufacturing time.
- **ML-DSA verification is off-chain.** Verifying FIPS-204 signatures inside the EVM is
  gas-prohibitive today; the architecture is on-chain commitment + PQ-signed pack
  verified by auditors/clients. An on-chain verifier is a v1.0 research item.
- **P-256 verification costs real gas** via OpenZeppelin's Solidity fallback
  (~250k gas/reading on chains without the RIP-7212 precompile; ~3k with it). Fine for
  a 30-reading trip; longer trips or L1 mainnet need the precompile or batching.
- **Slither is not an audit.** It's a floor, not a ceiling; the invariant suite is the
  stronger half of this evidence. One Medium (reentrancy-no-eth on the buyer-designated
  verifier call in `releaseWithVerifier`) is triaged as accepted in the evidence file —
  the verifier is chosen by the buyer in its own signed mandate and every
  token-moving path is nonReentrant.
- **Sepolia config is untested end-to-end** (needs a funded key; local path is fully
  verified). Treat the sepolia flow as experimental until a real deploy exists.

## Project structure

```
contracts/            ColdChainEscrow.sol (attested quorum) · AgentEscrow.sol (signed
                      mandates) · verifiers/ColdChainTripVerifier.sol ·
                      ComplianceCertificate.sol · mocks/
test/                 Foundry unit tests + invariant suites (handler-based, multi-cycle)
scripts/agents/       buyer_agent.py · seller_agent.py · common.py · run_agents.py
                      (two independent CLIs; the orchestrator records the transcript)
scripts/              deploy.js · gen_device_keys.py · simulate-iot.py · make_pack.py ·
                      verify_pack.py · evidence_chain.py · demo.sh · agents.sh ·
                      make_evidence.py · verify_evidence.py
frontend/             read-only dashboard (ethers v6 + Chart.js; trip chart + agentic
                      mandates from deploy/agents-transcript.json)
deploy/latest.json    generated manifest: addresses, panel, devices, ABIs (gitignored)
devices.json          P-256 device keypairs (PRIVATE, gitignored — ATECC608B stand-in)
evidence_pqc/         ML-DSA-44 pack: pack.json + pack.sig + public key (sk gitignored)
docs/evidence/        hash-chained assurance file (tests + slither)
requirements.txt      pinned python deps (web3, cryptography)
```

## Roadmap

- **v1.0 — real hardware:** ESP32 + ATECC608B end-to-end (the chip signs the readings
  the demo only emulates), device-key registration ceremony, ZK range proofs as the
  stretch. Agent-side stretch: let a real LLM agent play the buyer's policy against
  `AgentEscrow`.
- Done: v0.2 — hardening (invariants, Slither gate, evidence file, USDC, certificate
  NFT); v0.3 — 2-of-3 quorum + ML-DSA-signed evidence packs + ethers v6; v0.4 — P-256
  device attestation (ATECC608B digest scheme, on-chain verification) + clean-evidence
  release gate; v0.5 — AgentEscrow signed-mandate agent-to-agent trade + the trip
  escrow as an objective delivery verifier.

## Author

**Dalfino (Aminurhakim)** — IoT & Data Engineer transitioning into Digital Assets / RWA
Tokenization. MIT licensed.
