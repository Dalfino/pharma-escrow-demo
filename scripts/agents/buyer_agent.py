#!/usr/bin/env python3
"""Buyer's agent for the AgentEscrow demo (v0.5).

The buyer's POLICY lives here; the buyer's WALLET is the unlocked Hardhat account
named in the manifest. Every authorization the agent needs — a Mandate, an
Acceptance — is a typed EIP-712 message signed by that wallet through the node
(eth_signTypedData_v4). The agent can therefore never spend outside what the wallet
signed: a mandate caps the seller, the token, the exact amount, the expiry and the
proof mode. Agent-to-agent messages travel as files under deploy/agents/.

Commands (run_agents.py does the choreography):
  mandate   build + wallet-sign a Mandate from an offer, submit it, fund it
  review    inspect an announced artifact; on a policy pass wallet-sign an
            Acceptance (a file the seller redeems), otherwise reject on-chain
  unlock    read the key revealed on-chain and decrypt the purchased file
  refund    permissionless timeout refund once the mandate expired undelivered
"""

import argparse
import base64
import hashlib
import json
from pathlib import Path

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from eth_abi import decode as abi_decode
from eth_utils import keccak, to_checksum_address

from common import (AGENTS_DIR, MANDATE_DIR, MODE, PROOF_KIND, STATUS, ZERO_ADDRESS,
                    Chain, eip712_digest, emit, load_mandate, short, sign_typed, tx_hex,
                    usdc, write_mandate)

WALLET_FILE = AGENTS_DIR / "buyer" / "wallet.json"
TOPIC_PREIMAGE_REVEALED = keccak(text="PreimageRevealed(bytes32,bytes)")


def policy(offer: dict, data: bytes, announced_hash: bytes) -> "tuple[list[str], str]":
    """The buyer's acceptance rules — fixed before the seller delivered anything."""
    reasons = []
    digest = hashlib.sha256(data).hexdigest()
    if announced_hash != bytes.fromhex(digest):
        reasons.append("announced hash differs from the artifact received")
    if offer.get("promisedSha256") and "0x" + digest != offer["promisedSha256"]:
        reasons.append("artifact is not the file that was offered")
    try:
        doc = json.loads(data)
        if doc.get("excursions", 1) != 0:
            reasons.append(f"dossier reports {doc['excursions']} temperature excursion(s)")
    except ValueError:
        reasons.append("artifact is not a readable dossier")
    return reasons, digest


def cmd_mandate(args):
    chain = Chain()
    offer = json.loads(Path(args.offer).read_text())
    state = json.loads(WALLET_FILE.read_text()) if WALLET_FILE.exists() else {"nextNonce": 0}
    domain = chain.mandate_domain()
    # the chain is the source of truth: usedNonce persists across runs (and
    # across re-deploys of the same keyset), the local state file does not
    nonce = state["nextNonce"]
    while chain.agent_escrow.functions.usedNonce(chain.buyer, nonce).call():
        nonce += 1
    mandate = {
        "buyer": chain.buyer,
        "seller": chain.seller,
        "token": to_checksum_address(chain.token.address),
        "amount": int(offer["amountUnits"]),
        "expiry": chain.now() + args.expiry,
        "reviewWindow": args.review_window,
        "scope": "0x" + keccak(text=offer["description"]).hex(),
        "deliverableHash": offer["deliverableHash"],
        "verifier": to_checksum_address(args.verifier) if args.verifier else ZERO_ADDRESS,
        "nonce": nonce,
    }
    mandate_id = "0x" + eip712_digest("Mandate", domain, mandate).hex()
    if chain.agent_escrow.functions.usedNonce(chain.buyer, mandate["nonce"]).call():
        raise SystemExit(f"nonce {mandate['nonce']} was consumed mid-flight — rerun, "
                         "the next free nonce is derived from the chain")
    onchain_id = "0x" + bytes(chain.agent_escrow.functions.mandateId(mandate).call()).hex()
    if onchain_id != mandate_id:
        raise SystemExit(f"independent EIP-712 digest {mandate_id} disagrees with the "
                         f"contract's {onchain_id} — refusing to sign")
    signature = sign_typed(chain, chain.buyer, "Mandate", domain, mandate)
    mode = MODE[chain.agent_escrow.functions.modeOf(mandate).call()]
    print(f"wallet signed a {mode}-mode mandate {short(mandate_id)}: "
          f"{usdc(mandate['amount'])} to the seller, nonce {mandate['nonce']}, "
          f"expires in {args.expiry} s")
    state["nextNonce"] += 1
    WALLET_FILE.parent.mkdir(parents=True, exist_ok=True)
    WALLET_FILE.write_text(json.dumps(state, indent=2))
    path = MANDATE_DIR / f"n{mandate['nonce']}-{mandate_id[2:10]}.json"
    write_mandate(path, chain, mandate_id, mandate, signature, offer)
    if args.hold:
        print(f"signed mandate parked for the relay to deliver: {path.name} (not submitted yet)")
        emit(action="mandate", mandateId=mandate_id, path=str(path), mode=mode,
             amount=mandate["amount"], nonce=mandate["nonce"], expiry=mandate["expiry"],
             status="Signed")
        return
    r_open = chain.send(chain.agent_escrow.functions.open(mandate, signature), chain.buyer)
    chain.send(chain.token.functions.approve(chain.agent_escrow.address, mandate["amount"]),
               chain.buyer)
    r_fund = chain.send(chain.agent_escrow.functions.fund(mandate_id), chain.buyer)
    print(f"submitted (block {r_open.blockNumber}) and funded (block {r_fund.blockNumber}); "
          f"signed mandate handed to the seller: {path.name}")
    emit(action="mandate", mandateId=mandate_id, path=str(path), mode=mode,
         amount=mandate["amount"], nonce=mandate["nonce"], expiry=mandate["expiry"],
         openBlock=r_open.blockNumber, fundTx=tx_hex(r_fund), status="Funded")


def cmd_fund(args):
    """Submit + fund a mandate that was signed earlier (the two-phase 'mandate --hold')."""
    chain = Chain()
    file = load_mandate(args.mandate)
    mandate_id, mandate = file["mandateId"], file["mandate"]
    status = STATUS[chain.record(mandate_id)["status"]]
    if status == "Unused":
        r_open = chain.send(chain.agent_escrow.functions.open(mandate, file["signature"]),
                            chain.buyer)
        print(f"submitted the mandate (block {r_open.blockNumber})")
    else:
        print(f"mandate already on-chain ({status}) — funding only")
    chain.send(chain.token.functions.approve(chain.agent_escrow.address, mandate["amount"]),
               chain.buyer)
    r_fund = chain.send(chain.agent_escrow.functions.fund(mandate_id), chain.buyer)
    print(f"funded {usdc(mandate['amount'])} (block {r_fund.blockNumber})")
    emit(action="fund", mandateId=mandate_id, tx=tx_hex(r_fund),
         block=r_fund.blockNumber, status="Funded")


def cmd_review(args):
    chain = Chain()
    file = load_mandate(args.mandate)
    mandate_id, offer = file["mandateId"], file["offer"]
    rec = chain.record(mandate_id)
    status = STATUS[rec["status"]]
    if status != "Delivered":
        late = f" — settled in block {rec['settlementBlock']}" if rec["settlementBlock"] else ""
        print(f"nothing to review: mandate is {status}{late}")
        emit(action="review", mandateId=mandate_id, verdict="nothing-to-review", status=status)
        return
    if not args.artifact:
        print("no artifact arrived from the seller — the window will decide")
        emit(action="review", mandateId=mandate_id, verdict="silent", status=status)
        return
    data = Path(args.artifact).read_bytes()
    reasons, digest = policy(offer, data, bytes(rec["deliveredHash"]))
    if reasons:
        reason = "; ".join(reasons)
        print(f"policy REJECT: {reason}")
        r = chain.send(lambda: chain.agent_escrow.functions.reject(mandate_id, reason), chain.buyer)
        print(f"rejected on-chain (block {r.blockNumber}) — refund is on its way back")
        emit(action="review", mandateId=mandate_id, verdict="reject", reason=reason,
             tx=tx_hex(r), block=r.blockNumber, status="Refunded")
        return

    domain = chain.mandate_domain()
    message = {"mandateId": mandate_id, "artifactHash": "0x" + digest}
    accept_digest = "0x" + eip712_digest("Acceptance", domain, message).hex()
    onchain = "0x" + bytes(chain.agent_escrow.functions.acceptanceDigest(
        mandate_id, message["artifactHash"]).call()).hex()
    if onchain != accept_digest:
        raise SystemExit("independent Acceptance digest disagrees with the contract")
    signature = sign_typed(chain, chain.buyer, "Acceptance", domain, message)
    out = AGENTS_DIR / "buyer" / "acceptances" / f"{mandate_id[2:10]}.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps({"mandateId": mandate_id, "artifactHash": message["artifactHash"],
                               "signature": "0x" + signature.hex()}, indent=2))
    print(f"policy PASS (sha256 {digest[:16]}… matches the offer): wallet signed the acceptance")
    print(f"acceptance handed to the seller to redeem: {out.name}")
    emit(action="review", mandateId=mandate_id, verdict="accept", acceptancePath=str(out),
         artifactSha256="0x" + digest, status=status)


def cmd_unlock(args):
    chain = Chain()
    file = load_mandate(args.mandate)
    offer, mandate_id = file["offer"], file["mandateId"]
    receipt = chain.w3.eth.get_transaction_receipt(args.tx)
    logs = [bytes(l["data"]) for l in receipt["logs"]
            if l["address"].lower() == chain.agent_escrow.address.lower()
            and l["topics"] and bytes(l["topics"][0]) == TOPIC_PREIMAGE_REVEALED]
    if not logs:
        raise SystemExit("no PreimageRevealed event in that receipt")
    key = abi_decode(["bytes"], logs[0])[0]
    if "0x" + keccak(key).hex() != file["mandate"]["deliverableHash"]:
        raise SystemExit("revealed preimage is not the committed key")
    plaintext = AESGCM(key).decrypt(base64.b64decode(offer["nonceBase64"]),
                                    base64.b64decode(offer["ciphertextBase64"]),
                                    offer["offerId"].encode())
    ok = "0x" + hashlib.sha256(plaintext).hexdigest() == offer["plaintextSha256"]
    first = plaintext.decode("utf-8", "replace").splitlines()[0][:60]
    print(f"decrypted with the revealed key: sha256 {'matches' if ok else 'MISMATCH'} — “{first}”")
    emit(action="unlock", mandateId=mandate_id, ok=ok)


def cmd_refund(args):
    chain = Chain()
    mandate_id = load_mandate(args.mandate)["mandateId"]
    rec = chain.record(mandate_id)
    status = STATUS[rec["status"]]
    if status == "Refunded":
        print("already refunded")
        emit(action="refund", mandateId=mandate_id, verdict="already", status=status)
        return
    err = chain.would_revert(lambda: chain.agent_escrow.functions.expireRefund(mandate_id),
                             chain.buyer)
    if err:
        raise SystemExit(f"refund refused: {err}")
    r = chain.send(lambda: chain.agent_escrow.functions.expireRefund(mandate_id), chain.buyer)
    print(f"mandate expired undelivered — permissionless refund executed (block {r.blockNumber})")
    emit(action="refund", mandateId=mandate_id, tx=tx_hex(r), block=r.blockNumber,
         status="Refunded")


def main():
    p = argparse.ArgumentParser(description="buyer's agent (AgentEscrow demo)")
    sub = p.add_subparsers(dest="cmd", required=True)

    sp = sub.add_parser("mandate", help="sign + submit + fund a mandate for an offer")
    sp.add_argument("--offer", required=True)
    sp.add_argument("--expiry", type=int, default=3600, help="seconds from now")
    sp.add_argument("--review-window", type=int, default=0)
    sp.add_argument("--verifier", default="", help="IDeliveryVerifier address (Verifier mode)")
    sp.add_argument("--hold", action="store_true",
                    help="sign and park the mandate file WITHOUT submitting (relay delivers it)")
    sp.set_defaults(fn=cmd_mandate)

    sp = sub.add_parser("fund", help="submit + fund a previously signed (--hold) mandate")
    sp.add_argument("--mandate", required=True)
    sp.set_defaults(fn=cmd_fund)

    sp = sub.add_parser("review", help="inspect a delivered artifact; accept or reject")
    sp.add_argument("--mandate", required=True)
    sp.add_argument("--artifact", default="")
    sp.set_defaults(fn=cmd_review)

    sp = sub.add_parser("unlock", help="decrypt the purchased file with the revealed key")
    sp.add_argument("--mandate", required=True)
    sp.add_argument("--tx", required=True, help="reveal transaction hash")
    sp.set_defaults(fn=cmd_unlock)

    sp = sub.add_parser("refund", help="permissionless expiry refund")
    sp.add_argument("--mandate", required=True)
    sp.set_defaults(fn=cmd_refund)

    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
