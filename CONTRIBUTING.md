# Contributing

## Setup

```bash
npm ci                  # Hardhat + JS tooling
make test               # Foundry suite (9 suites / 95 tests incl. invariants)
scripts/audit.sh        # Slither triaged gate — must stay green
make agents             # scripted two-agent trade across all mandate modes
```

Foundry: `curl -L https://foundry.paradigm.xyz | foundryup` (or pin the
version CI uses). Node 20.

## Ground rules

1. **Claims carry receipts.** If a commit message or README line says
   "verified live", it links a real transaction (explorer URL). No receipt,
   no claim. This repo's credibility *is* the receipts.
2. **New behavior = new test.** Every bug fix ships with the regression test
   that would have caught it. Protocol changes update `docs/SPEC.md` and add
   an ADR (`docs/adr/`, use the existing template: Context / Decision /
   Consequences, one decision per ADR).
3. **The invariant suite is sacred.** If your change breaks an invariant
   (token conservation, no-stuck-funds, nonce one-shot, ghost↔chain
   equality), the change is wrong — not the invariant. Amending an invariant
   requires an ADR.
4. **Honesty over polish.** Known limitations go in `docs/THREAT-MODEL.md` §4,
   not in a README caveat buried three scrolls deep. If a live run fails,
   the failure is a receipt too (see ADR-004 — our best design rule came
   from a live failure).
5. **Security-sensitive changes**: read `SECURITY.md` first; changes to
   settlement paths, signature verification, or disclosure boundaries need a
   Slither-clean run and an explicit note in the PR description on which
   THREAT-MODEL rows are affected.

## PR flow

Feature branch → CI green (compile, tests, invariants, Slither, firmware
digest cross-check) → rebase → squash-merge. Conventional-commit style
(`fix(evidence): …`), with the reasoning in the body — the CHANGELOG is
assembled from these.

## Commit message convention

```
<type>(<scope>): <summary in imperative mood>

<body: why, receipts (tx links for live claims), breaking notes>
```
