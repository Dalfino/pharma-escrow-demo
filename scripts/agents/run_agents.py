#!/usr/bin/env python3
"""Two scripted agents trading through AgentEscrow (v0.5 demo choreography).

Runs the buyer's agent (scripts/agents/buyer_agent.py) and the seller's agent
(scripts/agents/seller_agent.py) as separate processes over seven scenarios that
demonstrate, with real transactions and real reverts on a local chain:

  1. reveal          tampered mandate rejected at submission; valid one pays in
                     the same block the good is delivered
  2. acceptance      reviewed artifact + buyer's wallet-signed acceptance,
                     redeemed by the seller (self-signed forgery refused)
  3. silent-buyer    buyer goes offline inside the review window → seller claims
  4. rejection       artifact fails the buyer's pre-declared policy → refund
  5. tamper-expiry   no valid proof in time → funds frozen → permissionless refund
  6. attested-trip   Verifier mode: forged evidence refused, real device-attested
                     trip settles the invoice
  7. one-trip-one-payment   the same trip evidence cannot settle a second mandate

The agents exchange only files (signed mandates, acceptances, artifacts) and chain
state; a relay account plays the man-in-the-middle. Every step is recorded to
deploy/agents-transcript.json for the dashboard. Exit code 0 iff every scenario
produced the receipt it promised.

Standalone run:  make agents   (node + deploy + this script)
"""

import base64
import hashlib
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from eth_utils import keccak

from common import AGENTS_DIR, MANDATE_DIR, OFFER_DIR, Chain, short, usdc

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent

QC_REPORT = """# QC stability report Q-7731

Product: Recombivax-HS · Lot LOT-2026-0731
Chamber: 2-8 °C, 30 readings over 90 s, all in range.
Conclusion: release candidate. Signed by the QA retention sample desk.
"""

DOSSIER_GOOD = {
    "lot": "LOT-2026-0731", "product": "Recombivax-HS",
    "readings": 30, "excursions": 0, "minTempC": 3.9, "maxTempC": 5.2,
    "issued": "2026-12-14", "note": "no excursion outside 2-8 °C",
}
DOSSIER_BAD = {
    "lot": "LOT-2026-0731", "product": "Recombivax-HS",
    "readings": 30, "excursions": 1, "minTempC": 3.9, "maxTempC": 9.4,
    "issued": "2026-12-14", "note": "ONE excursion to 9.4 °C for 40 s",
}


def sha256_hex(data: bytes) -> str:
    return "0x" + hashlib.sha256(data).hexdigest()


# AGENTS_TESTNET=1: on a real network there is no evm_increaseTime — the warp
# fallback waits in real time, so every scenario window shrinks to seconds.
TESTNET = os.environ.get("AGENTS_TESTNET") == "1"
W = {
    "review": 90 if TESTNET else 600,
    "short": 90 if TESTNET else 300,
    "expiry": 90 if TESTNET else 120,
    "trip": 300 if TESTNET else 600,
    "mid": 120 if TESTNET else 600,
}


class Runner:
    def __init__(self, chain: Chain):
        self.chain = chain
        self.scenarios = []

    # -- process-per-step: buyer and seller are separate programs that share only
    #    files under deploy/agents/ and the chain
    def agent(self, tag: str, script: str, *args: str) -> dict:
        proc = subprocess.run([sys.executable, str(HERE / script), *args],
                              capture_output=True, text=True)
        result = None
        for line in proc.stdout.splitlines():
            if line.startswith("RESULT "):
                result = json.loads(line[7:])
            else:
                print(f"  [{tag:<6}] {line}")
        if proc.returncode != 0:
            tail = (proc.stderr or "").strip().splitlines()[-3:]
            raise SystemExit(f"{script} failed ({' | '.join(tail)})")
        return result or {}

    def step(self, actor: str, **kw) -> dict:
        print(f"  [{actor:<6}] {kw.get('text', '')}")
        return kw

    def scenario(self, sid: str, title: str, claim: str, steps: list, verdict: str, note: str):
        self.scenarios.append({"id": sid, "title": title, "claim": claim,
                               "steps": steps, "verdict": verdict, "note": note})
        mark = "PASS" if verdict == "PASS" else "FAIL"
        print(f"  -> {mark}: {note}\n")


def prepare_offers(run: Runner) -> None:
    """The world the agents trade in: the seller's stock and the offers on the shelf."""
    if AGENTS_DIR.exists():
        shutil.rmtree(AGENTS_DIR)
    for d in (OFFER_DIR, MANDATE_DIR, AGENTS_DIR / "buyer" / "inbox",
              AGENTS_DIR / "buyer" / "acceptances", AGENTS_DIR / "seller"):
        d.mkdir(parents=True, exist_ok=True)

    # digital good: AES-256-GCM-encrypted report; only the seller keeps the key
    key = AESGCM.generate_key(bit_length=256)
    nonce = os.urandom(12)
    plaintext = QC_REPORT.encode()
    ciphertext = AESGCM(key).encrypt(nonce, plaintext, b"qckey-2026-12-14")
    key_offer = {
        "offerId": "qckey-2026-12-14",
        "description": "Decryption key for QC stability report Q-7731 (digital good)",
        "amountUnits": 250_000_000,
        "deliverableHash": "0x" + keccak(key).hex(),  # Reveal-mode commitment
        "ciphertextBase64": base64.b64encode(ciphertext).decode(),
        "nonceBase64": base64.b64encode(nonce).decode(),
        "plaintextSha256": sha256_hex(plaintext),
    }
    (OFFER_DIR / "qc-report-key.offer.json").write_text(json.dumps(key_offer, indent=2))
    (AGENTS_DIR / "seller" / "qc-report.key").write_text(key.hex())

    good = json.dumps(DOSSIER_GOOD, indent=2).encode()
    bad = json.dumps(DOSSIER_BAD, indent=2).encode()
    (OFFER_DIR / "dossier-good.json").write_bytes(good)
    (OFFER_DIR / "dossier-bad.json").write_bytes(bad)
    dossier_offer = {
        "offerId": "dossier-LOT-2026-0731",
        "description": "Cold-chain QC dossier for lot LOT-2026-0731 (0 excursions, 2-8 °C)",
        "amountUnits": 400_000_000,
        "promisedSha256": sha256_hex(good),  # the buyer's policy anchors to THIS file
        "deliverableHash": "0x" + keccak(text="dossier-LOT-2026-0731").hex(),
    }
    (OFFER_DIR / "dossier.offer.json").write_text(json.dumps(dossier_offer, indent=2))

    trip_offer = {
        "offerId": "trip-invoice-LOT-2026-0731",
        "description": ("Payment for the device-attested cold-chain trip of "
                        "LOT-2026-0731 (Verifier mode: pays only on released, "
                        "majority-clean trip evidence)"),
        "amountUnits": 400_000_000,
        "deliverableHash": "0x" + keccak(text="trip-invoice-LOT-2026-0731").hex(),
    }
    (OFFER_DIR / "trip-invoice.offer.json").write_text(json.dumps(trip_offer, indent=2))
    run.step("world", text="stocked the shelf: 1 encrypted report + key, 1 dossier offer "
                           "(good/bad artifacts), 1 trip invoice")


def ensure_trip(run: Runner) -> str:
    chain = run.chain
    state = chain.trip_escrow.functions.state().call()
    if state == 2:
        run.step("world", text="attested trip already completed — reusing its evidence commitment")
        return "completed"
    if state == 1:
        raise SystemExit("trip still in progress — start a fresh node (make agents)")
    env = {**os.environ, "DEMO_READINGS": "4", "DEMO_INTERVAL": "0",
           "DEMO_BREACH": os.environ.get("AGENTS_TRIP_BREACH", "1")}
    out = subprocess.run([sys.executable, str(ROOT / "scripts" / "simulate-iot.py")],
                         env=env, capture_output=True, text=True)
    if out.returncode != 0:
        raise SystemExit("simulate-iot failed: " + (out.stderr or "")[-400:])
    for line in [l for l in out.stdout.splitlines() if l.strip()][-2:]:
        run.step("chain", text=line)
    breach = env["DEMO_BREACH"]
    run.step("world", text=f"simulated a 4-reading cold-chain trip "
                           f"({breach} of 3 sensors reported the breach)")
    return "released" if chain.trip_escrow.functions.state().call() == 2 else "failed"


# ------------------------------------------------------------------ scenarios
def scenario_reveal(run: Runner) -> None:
    chain, steps = run.chain, []
    b = run.agent("buyer", "buyer_agent.py", "mandate",
                  "--offer", str(OFFER_DIR / "qc-report-key.offer.json"), "--hold")
    steps.append({"actor": "buyer", **b})
    mandate_path = b["path"]

    # a compromised relay intercepts the signed mandate in flight, bumps the amount
    # and tries to open it himself — the wallet's signature is over the original
    file = json.loads(Path(mandate_path).read_text())
    tampered = dict(file["mandate"])
    tampered["amount"] = tampered["amount"] * 10
    err = chain.would_revert(chain.agent_escrow.functions.open(tampered, file["signature"]),
                             chain.relay)
    caught = err is not None and "InvalidMandateSignature" in err
    steps.append(run.step("relay", text=f"intercepted the signed mandate, bumped the amount "
                                        f"{usdc(file['mandate']['amount'])} → "
                                        f"{usdc(tampered['amount'])} and tried to open it: "
                                        f"{'REJECTED (' + err + ') — escrow untouched' if caught else 'ACCEPTED?!'}",
                          action="tamper", error=err, caught=caught))
    if not caught:
        run.scenario("reveal", "", "", steps, "FAIL", "relay tampering was not rejected")
        return

    f = run.agent("buyer", "buyer_agent.py", "fund", "--mandate", mandate_path)
    steps.append({"actor": "buyer", **f})
    s = run.agent("seller", "seller_agent.py", "reveal", "--mandate", mandate_path,
                  "--key", str(AGENTS_DIR / "seller" / "qc-report.key"))
    steps.append({"actor": "seller", **s})
    u = run.agent("buyer", "buyer_agent.py", "unlock", "--mandate", mandate_path,
                  "--tx", s["tx"])
    steps.append({"actor": "buyer", **u})
    ok = s.get("status") == "Released" and u.get("ok")
    run.scenario(
        "reveal", "Digital good against a key commitment (Reveal mode)",
        "A tampered mandate cannot open the escrow; the signed one delivers the good "
        "and pays the seller in the SAME transaction.",
        steps, "PASS" if ok else "FAIL",
        f"tamper rejected ({err}); key revealed + paid in block {s.get('block')}; "
        f"buyer decrypted and verified sha256")


def scenario_acceptance(run: Runner) -> None:
    chain, steps = run.chain, []
    offer_path = OFFER_DIR / "dossier.offer.json"
    b = run.agent("buyer", "buyer_agent.py", "mandate", "--offer", str(offer_path),
                  "--review-window", str(W["review"]))
    steps.append({"actor": "buyer", **b})
    s = run.agent("seller", "seller_agent.py", "deliver", "--mandate", b["path"],
                  "--artifact", str(OFFER_DIR / "dossier-good.json"))
    steps.append({"actor": "seller", **s})
    # the delivery channel hands the artifact to the buyer's inbox
    inbox = AGENTS_DIR / "buyer" / "inbox" / "dossier-good.json"
    shutil.copy(OFFER_DIR / "dossier-good.json", inbox)
    steps.append(run.step("world", text="delivery channel dropped the artifact into the "
                                        "buyer's inbox", action="ship"))
    sa = run.agent("seller", "seller_agent.py", "self-accept", "--mandate", b["path"])
    steps.append({"actor": "seller", **sa})
    r = run.agent("buyer", "buyer_agent.py", "review", "--mandate", b["path"],
                  "--artifact", str(inbox))
    steps.append({"actor": "buyer", **r})
    s2 = run.agent("seller", "seller_agent.py", "redeem-acceptance", "--mandate", b["path"],
                   "--acceptance", r["acceptancePath"])
    steps.append({"actor": "seller", **s2})
    ok = sa.get("verdict") == "rejected" and s2.get("status") == "Released"
    run.scenario(
        "acceptance", "Reviewed artifact, wallet-signed acceptance (Accept mode)",
        "The buyer's wallet signs an acceptance of the reviewed artifact; only that "
        "signature can release the money — a seller-signed forgery is refused.",
        steps, "PASS" if ok else "FAIL",
        f"self-acceptance rejected ({sa.get('error', '').split('(')[0]}); buyer signed the "
        f"acceptance; seller redeemed it in block {s2.get('block')}")


def scenario_silent_buyer(run: Runner) -> None:
    chain, steps = run.chain, []
    b = run.agent("buyer", "buyer_agent.py", "mandate", "--offer",
                  str(OFFER_DIR / "dossier.offer.json"), "--review-window", str(W["short"]))
    steps.append({"actor": "buyer", **b})
    s = run.agent("seller", "seller_agent.py", "deliver", "--mandate", b["path"],
                  "--artifact", str(OFFER_DIR / "dossier-good.json"))
    steps.append({"actor": "seller", **s})
    steps.append(run.step("world", text=f"the buyer's agent goes offline (simulated outage) — "
                                        f"nobody watches the {W['short']} s window", action="outage"))
    chain.warp(W["short"] + 2)
    c = run.agent("seller", "seller_agent.py", "claim", "--mandate", b["path"])
    steps.append({"actor": "seller", **c})
    w = run.agent("buyer", "buyer_agent.py", "review", "--mandate", b["path"])
    steps.append({"actor": "buyer", **w})
    ok = c.get("proofKind") == "SilentBuyer" and w.get("status") == "Released"
    run.scenario(
        "silent-buyer", "Buyer goes silent inside the review window",
        "Silence counts as acceptance: if the buyer's agent never responds inside the "
        "mandated window, the seller can claim — no deadlock, funds never stuck.",
        steps, "PASS" if ok else "FAIL",
        f"seller claimed as SilentBuyer in block {c.get('block')}; buyer woke up to "
        f"\"{w.get('status')}\"")


def scenario_rejection(run: Runner) -> None:
    chain, steps = run.chain, []
    b = run.agent("buyer", "buyer_agent.py", "mandate", "--offer",
                  str(OFFER_DIR / "dossier.offer.json"), "--review-window", str(W["review"]))
    steps.append({"actor": "buyer", **b})
    # the seller ships the WRONG dossier (one excursion — fails the buyer's policy)
    s = run.agent("seller", "seller_agent.py", "deliver", "--mandate", b["path"],
                  "--artifact", str(OFFER_DIR / "dossier-bad.json"))
    steps.append({"actor": "seller", **s})
    inbox = AGENTS_DIR / "buyer" / "inbox" / "dossier-bad.json"
    shutil.copy(OFFER_DIR / "dossier-bad.json", inbox)
    r = run.agent("buyer", "buyer_agent.py", "review", "--mandate", b["path"],
                  "--artifact", str(inbox))
    steps.append({"actor": "buyer", **r})
    ok = r.get("verdict") == "reject" and r.get("status") == "Refunded"
    run.scenario(
        "rejection", "Artifact fails the buyer's pre-declared policy",
        "The buyer rejects on-chain with the reason; the escrow refunds atomically — "
        "the seller never gets paid for non-compliant goods.",
        steps, "PASS" if ok else "FAIL",
        f"policy said: \"{r.get('reason')}\" → refunded in block {r.get('block')}")


def scenario_tamper_expiry(run: Runner) -> None:
    chain, steps = run.chain, []
    b = run.agent("buyer", "buyer_agent.py", "mandate", "--offer",
                  str(OFFER_DIR / "qc-report-key.offer.json"), "--expiry", str(W["expiry"]))
    steps.append({"actor": "buyer", **b})
    mandate_path = b["path"]
    bogus = _bogus_key(run)
    w = run.agent("seller", "seller_agent.py", "reveal", "--mandate", mandate_path,
                  "--key", bogus, "--force")
    steps.append({"actor": "seller", **w})
    steps.append(run.step("world", text="funds are FROZEN in the escrow — no proof, no "
                                        "withdrawal by anyone", action="frozen"))
    chain.warp(W["expiry"] + 1)
    mandate_id = json.loads(Path(mandate_path).read_text())["mandateId"]
    real_key = bytes.fromhex((AGENTS_DIR / "seller" / "qc-report.key").read_text().strip())
    late = chain.would_revert(
        lambda: chain.agent_escrow.functions.releaseWithPreimage(mandate_id, real_key),
        chain.seller)
    steps.append(run.step("seller", text=f"the real key arrives too late: "
                                         f"{'refused — ' + late if late else 'ACCEPTED?!'}",
                          action="late-reveal", error=late))
    r = run.agent("buyer", "buyer_agent.py", "refund", "--mandate", mandate_path)
    steps.append({"actor": "buyer", **r})
    ok = w.get("verdict") == "rejected" and late and "MandateExpired" in late \
        and r.get("status") == "Refunded"
    run.scenario(
        "tamper-expiry", "No valid proof before expiry → frozen, then refunded",
        "Invalid proofs freeze the funds (nobody can take them); once the mandate "
        "expires the permissionless refund returns them to the buyer, and a late "
        "delivery is refused.",
        steps, "PASS" if ok else "FAIL",
        f"wrong key rejected ({(w.get('error') or '').split('(')[0]}); late delivery refused "
        f"({(late or '').split('(')[0]}); refund in block {r.get('block')}")


def _bogus_key(run: Runner) -> str:
    path = AGENTS_DIR / "seller" / "bogus.key"
    path.write_text(os.urandom(32).hex())
    return str(path)


def scenario_attested_trip(run: Runner, trip_state: str) -> None:
    chain, steps = run.chain, []
    verifier = chain.trip_verifier.address
    b = run.agent("buyer", "buyer_agent.py", "mandate", "--offer",
                  str(OFFER_DIR / "trip-invoice.offer.json"), "--verifier", verifier,
                  "--expiry", str(W["trip"]))
    steps.append({"actor": "buyer", **b})
    f = run.agent("seller", "seller_agent.py", "prove", "--mandate", b["path"],
                  "--commitment", "0x" + "00" * 31 + "01")
    steps.append({"actor": "seller", **f})
    s = run.agent("seller", "seller_agent.py", "prove", "--mandate", b["path"], "--trip")
    steps.append({"actor": "seller", **s})
    paid = s.get("verdict") == "paid"
    if not paid:  # e.g. AGENTS_TRIP_BREACH=2: the trip itself failed the verdict
        chain.warp(W["trip"] + 1)
        r = run.agent("buyer", "buyer_agent.py", "refund", "--mandate", b["path"])
        steps.append({"actor": "buyer", **r})
    ok = f.get("verdict") == "rejected" and (paid or r.get("status") == "Refunded")
    note = (f"forged commitment rejected ({(f.get('error') or '').split('(')[0]}); "
            + (f"attested trip evidence settled the invoice in block {s.get('block')}"
               if paid else
               f"trip evidence rejected ({(s.get('error') or '').split('(')[0]}) — invoice "
               f"refunded in block {r.get('block')} (trip failed the verdict)"))
    run.scenario(
        "attested-trip", "Verifier mode: invoice paid only on device-attested trip evidence",
        "The mandate binds a delivery verifier: a forged commitment is refused on-chain, "
        "and the real, released, majority-clean trip settles the seller's invoice.",
        steps, "PASS" if ok else "FAIL", note)


def scenario_replay(run: Runner) -> None:
    chain, steps = run.chain, []
    verifier = chain.trip_verifier.address
    b = run.agent("buyer", "buyer_agent.py", "mandate", "--offer",
                  str(OFFER_DIR / "trip-invoice.offer.json"), "--verifier", verifier,
                  "--expiry", str(W["mid"]))
    steps.append({"actor": "buyer", **b})
    s = run.agent("seller", "seller_agent.py", "prove", "--mandate", b["path"], "--trip")
    steps.append({"actor": "seller", **s})
    chain.warp(W["mid"] + 1)  # nobody can deliver: fast-forward past the mandate expiry
    r = run.agent("buyer", "buyer_agent.py", "refund", "--mandate", b["path"])
    steps.append({"actor": "buyer", **r})
    ok = s.get("verdict") == "rejected" and r.get("status") == "Refunded"
    run.scenario(
        "one-trip-one-payment", "Replay: the same trip evidence settles only one mandate",
        "A consumed evidence commitment never verifies again — one attested shipment "
        "cannot double-bill two mandates.",
        steps, "PASS" if ok else "FAIL",
        f"replay rejected ({s.get('error')}); second invoice "
        f"refunded in block {r.get('block')}")


# --------------------------------------------------------------------- main
def main() -> None:
    chain = Chain()
    run = Runner(chain)
    print("== two scripted agents trading through AgentEscrow "
          f"({chain.agent_escrow.functions.VERSION().call()}) ==")
    print(f"   escrow {chain.agent_escrow.address} · verifier {chain.trip_verifier.address}\n")

    prepare_offers(run)
    trip_state = ensure_trip(run)

    scenario_reveal(run)
    scenario_acceptance(run)
    scenario_silent_buyer(run)
    scenario_rejection(run)
    scenario_tamper_expiry(run)
    scenario_attested_trip(run, trip_state)
    scenario_replay(run)

    # -- summary + machine-readable transcript for the dashboard
    print("== summary ==")
    for s in run.scenarios:
        print(f"   {'✓' if s['verdict'] == 'PASS' else '✗'} {s['id']:<20} {s['note']}")
    counts = {
        "mandates": chain.agent_escrow.functions.mandateCount().call(),
        "released": chain.agent_escrow.functions.releasedCount().call(),
        "refunded": chain.agent_escrow.functions.refundedCount().call(),
        "held": chain.agent_escrow.functions.held(chain.token.address).call(),
    }
    print(f"   escrow totals: {counts['mandates']} mandates, {counts['released']} released, "
          f"{counts['refunded']} refunded, {usdc(counts['held'])} still held")
    transcript = {
        "generatedAt": datetime.now(timezone.utc).isoformat(),
        "chainId": chain.chain_id,
        "contracts": {"agentEscrow": chain.agent_escrow.address,
                      "tripVerifier": chain.trip_verifier.address},
        "trip": trip_state,
        "totals": counts,
        "scenarios": run.scenarios,
    }
    out = ROOT / "deploy" / "agents-transcript.json"
    out.write_text(json.dumps(transcript, indent=2))
    print(f"   transcript → {out.relative_to(ROOT)}")

    if any(s["verdict"] != "PASS" for s in run.scenarios):
        raise SystemExit("at least one scenario failed its receipt — see above")


if __name__ == "__main__":
    main()
