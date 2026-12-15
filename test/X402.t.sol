// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {X402Token} from "../contracts/mocks/X402Token.sol";

/// @title X402Token — EIP-3009 / x402 rail
/// @notice The x402 "exact" scheme settles a payment from ONE buyer signature
///         via transfer/receiveWithAuthorization. These tests pin the security
///         of that rail: wrong submitter, forged sig, time-window edges, nonce
///         replay, cancel semantics, and authorizationState cross-authorizer.
contract X402Test is Test {
    X402Token internal tok;
    uint256 internal buyerPk = 0xA11CE;
    address internal buyer;
    address internal seller = makeAddr("seller");
    address internal stranger = makeAddr("stranger");

    bytes32 constant TRANSFER_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)");
    bytes32 constant RECEIVE_TYPEHASH = keccak256(
        "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)");
    bytes32 constant CANCEL_TYPEHASH = keccak256(
        "CancelAuthorization(address authorizer,bytes32 nonce)");

    function setUp() public {
        vm.warp(1_000_000); // foundry starts at ts=1 — real-window math needs headroom
        buyer = vm.addr(buyerPk);
        tok = new X402Token("Demo xUSDC (pharma-escrow x402)", "xUSDC", 6);
        tok.mint(buyer, 10_000e6);
    }

    function _digest(bytes32 typehash, address from, address to, uint256 value,
                     uint256 validAfter, uint256 validBefore, bytes32 nonce)
        internal view returns (bytes32)
    {
        return keccak256(abi.encodePacked("\x19\x01", tok.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(typehash, from, to, value, validAfter, validBefore, nonce))));
    }

    function _submitXfer(bytes32 typehash, uint256 pk, address from, address to,
                         uint256 value, uint256 va, uint256 vb, bytes32 n)
        internal
    {
        bytes32 d = keccak256(abi.encodePacked("\x19\x01", tok.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(typehash, from, to, value, va, vb, n))));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        tok.transferWithAuthorization(from, to, value, va, vb, n, v, r, s);
    }

    function _cancelDigest(address authorizer, bytes32 nonce)
        internal view returns (bytes32)
    {
        return keccak256(abi.encodePacked("\x19\x01", tok.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(CANCEL_TYPEHASH, authorizer, nonce))));
    }

    function _auth(uint256 salt)
        internal view returns (uint256 va, uint256 vb, bytes32 n)
    {
        va = block.timestamp - 1;
        vb = block.timestamp + 300;
        n = keccak256(abi.encode("nonce", salt));
    }

    function test_X402HappyPath_TransferSubmittedByStranger() public {
        (uint256 va, uint256 vb, bytes32 n) = _auth(1);
        bytes32 d = _digest(TRANSFER_TYPEHASH, buyer, seller, 2_500_000, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);

        vm.prank(stranger); // anyone can submit a transfer authorization
        tok.transferWithAuthorization(buyer, seller, 2_500_000, va, vb, n, v, r, s);
        assertEq(tok.balanceOf(seller), 2_500_000);
        assertTrue(tok.authorizationState(buyer, n), "nonce must burn");
    }

    function test_X402HappyPath_ReceiveSubmittedByPayee() public {
        (uint256 va, uint256 vb, bytes32 n) = _auth(2);
        bytes32 d = _digest(RECEIVE_TYPEHASH, buyer, seller, 2_500_000, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);

        vm.prank(seller); // only the payee may pull
        tok.receiveWithAuthorization(buyer, seller, 2_500_000, va, vb, n, v, r, s);
        assertEq(tok.balanceOf(seller), 2_500_000);
    }

    function test_X402ReceiveByNonPayeeReverts() public {
        (uint256 va, uint256 vb, bytes32 n) = _auth(3);
        bytes32 d = _digest(RECEIVE_TYPEHASH, buyer, seller, 2_500_000, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(
            X402Token.CallerMustBePayee.selector, seller));
        tok.receiveWithAuthorization(buyer, seller, 2_500_000, va, vb, n, v, r, s);
    }

    function test_X402ForgedAmountReverts() public {
        (uint256 va, uint256 vb, bytes32 n) = _auth(4);
        bytes32 d = _digest(TRANSFER_TYPEHASH, buyer, seller, 2_500_000, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);

        // header says 2.5 mUSDC, signature was over 2.5 — submitter swaps the
        // on-chain value to 2500: the recovered address no longer matches
        vm.prank(stranger);
        vm.expectRevert(X402Token.InvalidSignature.selector);
        tok.transferWithAuthorization(buyer, seller, 2_500_000_000, va, vb, n, v, r, s);
        assertEq(tok.balanceOf(seller), 0, "nothing may move on a forged auth");
    }

    function test_X402ExpiredReverts() public {
        (, , bytes32 n) = _auth(5);
        uint256 va = block.timestamp - 10;
        uint256 vb = block.timestamp; // validBefore is exclusive
        bytes32 d = _digest(TRANSFER_TYPEHASH, buyer, seller, 1e6, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);
        vm.prank(stranger);
        vm.expectRevert(X402Token.AuthorizationExpired.selector);
        tok.transferWithAuthorization(buyer, seller, 1e6, va, vb, n, v, r, s);
    }

    function test_X402NotYetValidReverts() public {
        (, uint256 vb, bytes32 n) = _auth(6);
        uint256 va = block.timestamp + 100;
        uint256 value = 1e6;
        bytes32 d = _digest(TRANSFER_TYPEHASH, buyer, seller, value, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);
        vm.prank(stranger);
        vm.expectRevert(X402Token.AuthorizationNotYetValid.selector);
        tok.transferWithAuthorization(buyer, seller, value, va, vb, n, v, r, s);
    }

    function test_X402NonceReplayReverts() public {
        (uint256 va, uint256 vb, bytes32 n) = _auth(7);
        bytes32 d = _digest(TRANSFER_TYPEHASH, buyer, stranger, 1e6, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);
        vm.prank(stranger);
        tok.transferWithAuthorization(buyer, stranger, 1e6, va, vb, n, v, r, s);
        vm.prank(stranger);
        vm.expectRevert(X402Token.AuthorizationAlreadyUsed.selector);
        tok.transferWithAuthorization(buyer, stranger, 1e6, va, vb, n, v, r, s);
    }

    function test_X402CrossAuthorizerNonceStolenKeyCannotBurnVictimSlot() public {
        // an attacker replays a (nonce) they saw, as themselves, with their own
        // signature — the authorizer-keyed state means the victim's slot is NOT
        // burned, so the victim's own signed payment still settles
        (uint256 va, uint256 vb, bytes32 n) = _auth(8);
        uint256 attackerPk = 0xBAD;
        address attacker = vm.addr(attackerPk);
        tok.mint(attacker, 1e6);
        _submitXfer(TRANSFER_TYPEHASH, attackerPk, attacker, attacker,
            1e6, va, vb, n);
        assertTrue(tok.authorizationState(attacker, n));
        // victim's slot untouched — victim payment still lands
        _submitXfer(TRANSFER_TYPEHASH, buyerPk, buyer, seller, 1e6, va, vb, n);
        assertEq(tok.balanceOf(seller), 1e6);
    }

    function test_X402CancelVoidsThenBlocks() public {
        (uint256 va, uint256 vb, bytes32 n) = _auth(9);
        bytes32 dc = _cancelDigest(buyer, n);
        (uint8 cv, bytes32 cr, bytes32 cs) = vm.sign(buyerPk, dc);
        vm.prank(buyer);
        tok.cancelAuthorization(buyer, n, cv, cr, cs);
        assertTrue(tok.authorizationState(buyer, n), "cancel burns the slot");

        bytes32 d = _digest(TRANSFER_TYPEHASH, buyer, seller, 1e6, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);
        vm.prank(stranger);
        vm.expectRevert(X402Token.AuthorizationAlreadyUsed.selector);
        tok.transferWithAuthorization(buyer, seller, 1e6, va, vb, n, v, r, s);
    }

    function test_X402CancelByNonAuthorizerReverts() public {
        // attacker steals the victim's signed cancel and submits it themselves —
        // msg.sender != authorizer reverts before the signature is even checked
        (, , bytes32 n) = _auth(10);
        bytes32 dc = _cancelDigest(buyer, n);
        (uint8 cv, bytes32 cr, bytes32 cs) = vm.sign(buyerPk, dc);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(
            X402Token.CallerMustBeAuthorizer.selector, buyer));
        tok.cancelAuthorization(buyer, n, cv, cr, cs);
    }

    function testFuzz_X402SignatureBindsExactFields(uint256 value, uint256 mode)
        public
    {
        value = bound(value, 1, 10_000e6);
        mode = bound(mode, 0, 1); // mode 0 tampers the amount, mode 1 the payee
        (uint256 va, uint256 vb, bytes32 n) = _auth(11);
        address payee = mode == 0 ? seller : stranger;
        uint256 tamperedValue = mode == 0
            ? bound(value + 1, 1, type(uint256).max - 1)
            : value;
        bytes32 d = _digest(TRANSFER_TYPEHASH, buyer, seller, value, va, vb, n);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, d);

        vm.prank(stranger);
        vm.expectRevert(); // forged field set — recover mismatch (or a plain
        tok.transferWithAuthorization( // balance revert; both are safe outcomes)
            buyer, payee, tamperedValue, va, vb, n, v, r, s);
        assertEq(tok.balanceOf(payee), 0, "nothing moves on a forged field");
    }
}
