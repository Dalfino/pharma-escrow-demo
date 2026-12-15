// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AgentEscrow} from "../contracts/AgentEscrow.sol";

/// @title Weird-token resistance for AgentEscrow
/// @notice Fee-on-transfer and reentrant ERC-20s are the classic way a clean
///         escrow turns into a stuck one. The escrow now locks the balance
///         DELTA (what actually landed), so the fee is borne by the mandate —
///         never minted out of thin air, never borrowed from another mandate —
///         and reentrant callbacks die on the status gate / nonReentrant guard.
contract WeirdTokensTest is Test {
    MockFeeOnTransfer internal fot;
    AgentEscrow internal escrow;
    ReentrantEscrowAttack internal attackerToken;

    uint256 internal constant BUYER_PK = 0xA11CE5;
    address internal buyer;
    address internal seller = makeAddr("weird-seller");
    bytes32 internal constant PREIMAGE = keccak256("qc-report-decryption-key");

    function setUp() public {
        vm.warp(1_000_000);
        buyer = vm.addr(BUYER_PK);
        fot = new MockFeeOnTransfer();
        escrow = new AgentEscrow();
        attackerToken = new ReentrantEscrowAttack(escrow);
        fot.mint(buyer, 1_000_000e6);
        attackerToken.mint(buyer, 1_000_000e6);
    }

    function _mandate(address token, uint256 amount, uint256 nonce)
        internal view returns (AgentEscrow.Mandate memory m)
    {
        m = AgentEscrow.Mandate({
            buyer: buyer, seller: seller, token: token,
            amount: amount,
            expiry: uint64(block.timestamp + 1 days),
            reviewWindow: 0,
            scope: keccak256("weird-token scope"),
            deliverableHash: keccak256(abi.encodePacked(PREIMAGE)),
            verifier: address(0), nonce: nonce
        });
    }

    function _openAndFund(AgentEscrow.Mandate memory m, IERC20 token)
        internal returns (bytes32 id)
    {
        id = escrow.mandateId(m);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(BUYER_PK, id);
        escrow.open(m, abi.encodePacked(r, s, v));
        vm.startPrank(buyer);
        token.approve(address(escrow), m.amount);
        escrow.fund(id);
        vm.stopPrank();
    }

    function test_FoT_EscrowLocksExactlyWhatLanded() public {
        AgentEscrow.Mandate memory m = _mandate(address(fot), 1000e6, 1);
        bytes32 id = _openAndFund(m, IERC20(address(fot)));
        // 1% fee: escrow holds 990, and the record says so — NOT 1000
        assertEq(escrow.held(address(fot)), 990e6, "escrow holds net");
        AgentEscrow.Record memory rec1 = escrow.getMandate(id);
        assertEq(rec1.locked, 990e6, "record carries the landed delta");
    }

    function test_FoT_ReleasePaysNetWithoutBricking() public {
        AgentEscrow.Mandate memory m = _mandate(address(fot), 1000e6, 2);
        bytes32 id = _openAndFund(m, IERC20(address(fot)));
        uint256 sellerBefore = fot.balanceOf(seller);
        escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE));
        // this mock BURNS 1% on outgoing transfers: seller nets 980.1, escrow
        // drains fully — no revert, no shortfall debt, no residue to sweep
        assertEq(fot.balanceOf(seller) - sellerBefore, (990e6 * 99) / 100,
            "seller paid the payout-net amount; no revert, no shortfall debt");
        assertEq(escrow.held(address(fot)), 0, "escrow drained exactly");
    }

    function test_FoT_RefundReturnsNetWithoutBricking() public {
        AgentEscrow.Mandate memory m = _mandate(address(fot), 1000e6, 3);
        bytes32 id = _openAndFund(m, IERC20(address(fot)));
        uint256 buyerBefore = fot.balanceOf(buyer);
        vm.warp(block.timestamp + 1 days + 1);
        escrow.expireRefund(id); // permissionless
        assertEq(fot.balanceOf(buyer) - buyerBefore, (990e6 * 99) / 100,
            "buyer refunded the payout-net amount; mandate never deadlocks");
        assertEq(escrow.held(address(fot)), 0, "escrow drained exactly");
    }

    function test_FoT_CannotCrossSubsidizeAnotherMandate() public {
        // the fee must never come out of another mandate's collateral: with
        // delta accounting the second mandate's locked amount is independent
        AgentEscrow.Mandate memory m1 = _mandate(address(fot), 1000e6, 4);
        AgentEscrow.Mandate memory m2 = _mandate(address(fot), 1000e6, 5);
        bytes32 id1 = _openAndFund(m1, IERC20(address(fot)));
        bytes32 id2 = _openAndFund(m2, IERC20(address(fot)));
        escrow.releaseWithPreimage(id1, abi.encodePacked(PREIMAGE));
        AgentEscrow.Record memory rec2 = escrow.getMandate(id2);
        assertEq(rec2.locked, 990e6, "second mandate unaffected by the first's fee");
        assertEq(escrow.held(address(fot)), 990e6,
            "m1's payout fee was burned by the token; m2's locked amount intact");
        vm.warp(block.timestamp + 1 days + 1);
        escrow.expireRefund(id2);
        assertEq(escrow.held(address(fot)), 0, "everything reconciles to zero");
    }

    function test_ReentrantToken_CannotSettleDuringTransfer() public {
        // attacker token re-enters releaseWithPreimage/expireRefund mid-transfer,
        // both during fund() and during release()
        AgentEscrow.Mandate memory m =
            _mandate(address(attackerToken), 100e6, 6);
        bytes32 id = _openAndFund(m, IERC20(address(attackerToken)));
        attackerToken.setReentryTarget(id, PREIMAGE);
        vm.prank(seller);
        escrow.releaseWithPreimage(id, abi.encodePacked(PREIMAGE)); // reentry dies on guards
        AgentEscrow.Record memory rec = escrow.getMandate(id);
        assertEq(uint8(rec.status), uint8(AgentEscrow.Status.Released),
            "mandate settled despite reentry attempts");
        assertGt(rec.settlementBlock, 0, "on-chain settlement receipt exists");
        assertEq(escrow.held(address(attackerToken)), 0, "no funds stuck");
        assertEq(attackerToken.attempts() >= 1, true, "reentry was attempted");
    }
}

/// @dev ERC20 with a 1% transfer fee and a mint faucet.
contract MockFeeOnTransfer {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    string public constant name = "Fee On Transfer";
    string public constant symbol = "FOT";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }
    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        emit Approval(msg.sender, s, a);
        return true;
    }
    function transfer(address to, uint256 amount) public returns (bool) {
        return _t(msg.sender, to, amount);
    }
    function transferFrom(address f, address to, uint256 amount) external returns (bool) {
        allowance[f][msg.sender] -= amount;
        return _t(f, to, amount);
    }
    function _t(address f, address to, uint256 amount) private returns (bool) {
        balanceOf[f] -= amount;
        uint256 net = (amount * 99) / 100;
        balanceOf[to] += net;
        emit Transfer(f, to, net); // fee never leaves this pair
        return true;
    }
}

/// @dev Token that re-enters the escrow from inside its own transfer.
contract ReentrantEscrowAttack {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    string public constant name = "Reentrant";
    string public constant symbol = "RE";
    uint8 public constant decimals = 6;
    AgentEscrow public immutable escrow;
    bytes32 public targetId;
    bytes32 public preimage;
    uint256 public attempts;

    constructor(AgentEscrow e) { escrow = e; }
    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a; return true;
    }
    function setReentryTarget(bytes32 id, bytes32 pre) external {
        targetId = id; preimage = pre;
    }
    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        _try();
        return true;
    }
    function transferFrom(address f, address to, uint256 amount) external returns (bool) {
        allowance[f][msg.sender] -= amount;
        balanceOf[f] -= amount;
        balanceOf[to] += amount;
        _try();
        return true;
    }
    function _try() internal {
        attempts += 1;
        try escrow.releaseWithPreimage(targetId, abi.encodePacked(preimage)) {} catch {}
        try escrow.expireRefund(targetId) {} catch {}
    }
}
