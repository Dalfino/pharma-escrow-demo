#!/usr/bin/env python3
"""Seller's agent for the AgentEscrow demo (v0.5).

The seller's agent holds the seller's STOCK (keys, artifacts, offers) and its own
unlocked account. It can only get paid through proofs the mandate accepts: the
preimage of the committed hash, the buyer's wallet-signed acceptance, or a
verifier-approved delivery commitment. It also shows what happens when it tries to
cheat (self-signed acceptance, forged verifier proof) — the contract answers, not
the demo script.

Commands (run_agents.py does the choreography):
  reveal            Reveal mode: present the preimage (paid in the same block)
  deliver           Accept mode: announce the artifact hash, opening the review window
  redeem-acceptance redeem the buyer's wallet-signed acceptance file
  self-accept       DISHONEST: try to redeem an acceptance signed by the seller
  claim             Accept mode: take the money once the review window closed
  prove             Verifier mode: hand over a delivery proof to the verifier
"""

import argparse
import hashlib
import json
from pathlib import Path

from eth_abi import encode as abi_encode
from eth_utils import keccak

from common import (MODE, PROOF_KIND, STATUS, Chain, eip712_digest, emit,
                    load_mandate, short, sign_typed, tx_hex, usdc)


def cmd_reveal(args):
    chain = Chain()
    file = load_mandate(args.mandate)
    mandate_id = file["mandateId"]
    key = bytes.fromhex(Path(args.key).read_text().strip().removeprefix("0x"))
    if not args.force and "0x" + keccak(key).hex() != file["mandate"]["deliverableHash"]:
        raise SystemExit("key does not match the mandate's commitment — not submitting "
                         "(use --force to let the chain judge)")
    err = chain.would_revert(chain.agent_escrow.functions.releaseWithPreimage(mandate_id, key),
                             chain.seller)
    if err:
        print(f"contract refused the key: {err} — funds stay frozen, nothing sent")
        emit(action="reveal", mandateId=mandate_id, verdict="rejected", error=err)
        return
    r = chain.send(chain.agent_escrow.functions.releaseWithPreimage(mandate_id, key),
                   chain.seller)
    rec = chain.record(mandate_id)
    print(f"revealed the key: delivered + paid in ONE transaction (block {r.blockNumber}, "
          f"settlementBlock {rec['settlementBlock']}) — {usdc(rec['amount'])} to the seller")
    emit(action="reveal", mandateId=mandate_id, tx=tx_hex(r), block=r.blockNumber,
         proofKind="Reveal", status=STATUS[rec["status"]])


def cmd_deliver(args):
    chain = Chain()
    file = load_mandate(args.mandate)
    mandate_id = file["mandateId"]
    artifact = Path(args.artifact).read_bytes()
    artifact_hash = "0x" + hashlib.sha256(artifact).hexdigest()
    r = chain.send(lambda: chain.agent_escrow.functions.deliver(mandate_id, artifact_hash),
                   chain.seller)
    rec = chain.record(mandate_id)
    window = rec["reviewWindow"]
    print(f"announced delivery: artifact sha256 {artifact_hash[2:18]}… "
          f"(block {r.blockNumber}); review window open for {window} s — "
          f"buyer silent until then means accepted")
    emit(action="deliver", mandateId=mandate_id, artifactHash=artifact_hash,
         tx=tx_hex(r), block=r.blockNumber, reviewWindow=window,
         status=STATUS[rec["status"]])


def cmd_redeem_acceptance(args):
    chain = Chain()
    file = load_mandate(args.mandate)
    mandate_id = file["mandateId"]
    acceptance = json.loads(Path(args.acceptance).read_text())
    if acceptance["mandateId"] != mandate_id:
        raise SystemExit("acceptance is for a different mandate")
    r = chain.send(
        lambda: chain.agent_escrow.functions.releaseWithAcceptance(mandate_id, acceptance["signature"]),
        chain.seller)
    rec = chain.record(mandate_id)
    print(f"redeemed the buyer's wallet-signed acceptance (block {r.blockNumber}) — "
          f"{usdc(rec['amount'])} to the seller, settlementBlock {rec['settlementBlock']}")
    emit(action="redeem-acceptance", mandateId=mandate_id, tx=tx_hex(r),
         block=r.blockNumber, proofKind="Acceptance", status=STATUS[rec["status"]])


def cmd_self_accept(args):
    """Dishonest shortcut: the seller signs the acceptance itself."""
    chain = Chain()
    file = load_mandate(args.mandate)
    mandate_id = file["mandateId"]
    rec = chain.record(mandate_id)
    domain = chain.mandate_domain()
    message = {"mandateId": mandate_id, "artifactHash": "0x" + bytes(rec["deliveredHash"]).hex()}
    signature = sign_typed(chain, chain.seller, "Acceptance", domain, message)
    err = chain.would_revert(
        lambda: chain.agent_escrow.functions.releaseWithAcceptance(mandate_id, "0x" + signature.hex()),
        chain.seller)
    if err:
        print(f"tried to redeem an acceptance signed by MYSELF — contract refused: {err}")
        emit(action="self-accept", mandateId=mandate_id, verdict="rejected", error=err)
    else:
        raise SystemExit("self-signed acceptance was ACCEPTED — contract invariant broken")


def cmd_claim(args):
    chain = Chain()
    file = load_mandate(args.mandate)
    mandate_id = file["mandateId"]
    rec = chain.record(mandate_id)
    err = chain.would_revert(lambda: chain.agent_escrow.functions.claim(mandate_id), chain.seller)
    if err:
        print(f"claim refused: {err}")
        emit(action="claim", mandateId=mandate_id, verdict="refused", error=err)
        return
    r = chain.send(lambda: chain.agent_escrow.functions.claim(mandate_id), chain.seller)
    rec = chain.record(mandate_id)
    print(f"review window closed with no response — claimed as SilentBuyer "
          f"(block {r.blockNumber}, settlementBlock {rec['settlementBlock']})")
    emit(action="claim", mandateId=mandate_id, tx=tx_hex(r), block=r.blockNumber,
         proofKind="SilentBuyer", status=STATUS[rec["status"]])


def cmd_prove(args):
    chain = Chain()
    file = load_mandate(args.mandate)
    mandate_id = file["mandateId"]
    if args.trip:
        commitment = "0x" + bytes(chain.trip_escrow.functions.evidenceHash().call()).hex()
        print(f"offering the attested trip's evidence commitment {short(commitment)} as delivery proof")
    else:
        commitment = args.commitment
        print(f"offering a forged commitment {short(commitment)} as delivery proof")
    proof = abi_encode(["bytes32"], [bytes.fromhex(commitment[2:])])
    err = chain.would_revert(
        lambda: chain.agent_escrow.functions.releaseWithVerifier(mandate_id, proof), chain.seller)
    if err:
        print(f"verifier refused — mandate stays funded, seller unpaid: {err}")
        emit(action="prove", mandateId=mandate_id, commitment=commitment, verdict="rejected",
             error=err)
        return
    r = chain.send(lambda: chain.agent_escrow.functions.releaseWithVerifier(mandate_id, proof),
                   chain.seller)
    rec = chain.record(mandate_id)
    print(f"verifier approved the trip evidence — paid (block {r.blockNumber}, "
          f"settlementBlock {rec['settlementBlock']})")
    emit(action="prove", mandateId=mandate_id, commitment=commitment, verdict="paid",
         tx=tx_hex(r), block=r.blockNumber, proofKind="Verifier",
         status=STATUS[rec["status"]])


def main():
    p = argparse.ArgumentParser(description="seller's agent (AgentEscrow demo)")
    sub = p.add_subparsers(dest="cmd", required=True)

    sp = sub.add_parser("reveal", help="present the preimage of the committed hash")
    sp.add_argument("--mandate", required=True)
    sp.add_argument("--key", required=True)
    sp.add_argument("--force", action="store_true",
                    help="submit even when the local pre-check fails (the chain is the judge)")
    sp.set_defaults(fn=cmd_reveal)

    sp = sub.add_parser("deliver", help="announce the artifact hash (Accept mode)")
    sp.add_argument("--mandate", required=True)
    sp.add_argument("--artifact", required=True)
    sp.set_defaults(fn=cmd_deliver)

    sp = sub.add_parser("redeem-acceptance", help="redeem the buyer's signed acceptance")
    sp.add_argument("--mandate", required=True)
    sp.add_argument("--acceptance", required=True)
    sp.set_defaults(fn=cmd_redeem_acceptance)

    sp = sub.add_parser("self-accept", help="DISHONEST: redeem a self-signed acceptance")
    sp.add_argument("--mandate", required=True)
    sp.set_defaults(fn=cmd_self_accept)

    sp = sub.add_parser("claim", help="claim after the review window closed")
    sp.add_argument("--mandate", required=True)
    sp.set_defaults(fn=cmd_claim)

    sp = sub.add_parser("prove", help="Verifier mode: hand over a delivery proof")
    sp.add_argument("--mandate", required=True)
    g = sp.add_mutually_exclusive_group(required=True)
    g.add_argument("--trip", action="store_true", help="use the linked cold-chain trip's evidence")
    g.add_argument("--commitment", help="raw bytes32 commitment (forged demo)")
    sp.set_defaults(fn=cmd_prove)

    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
