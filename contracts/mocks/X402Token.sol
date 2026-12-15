// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @title X402Token
/// @notice Demo stablecoin that speaks x402 natively: it implements the full
///         EIP-3009 (TransferWithAuthorization) surface, so an HTTP-402 seller
///         or a facilitator can settle a payment from a single buyer signature —
///         the buyer never needs gas and never trusts the seller with an
///         allowance. This is the rail the x402 "exact" scheme was designed
///         around (Circle USDC is the canonical real-world EIP-3009 token; the
///         demo mirrors its domain convention: EIP712(name, "2")).
///         6 decimals, open mint faucet for demos/tests.
contract X402Token is ERC20, EIP712 {
    uint8 private immutable _decimals;

    // ---- EIP-3009 type hashes (canonical, verbatim from the EIP) ----
    bytes32 private constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH =
        keccak256(
            "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
        );
    bytes32 private constant RECEIVE_WITH_AUTHORIZATION_TYPEHASH =
        keccak256(
            "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
        );
    bytes32 private constant CANCEL_AUTHORIZATION_TYPEHASH =
        keccak256("CancelAuthorization(address authorizer,bytes32 nonce)");

    /// @notice Nonce -> burned. Every accepted authorization consumes its nonce
    ///         exactly once — replaying an X-PAYMENT header cannot double-spend.
    mapping(bytes32 => bool) private _authorizationStates;

    event AuthorizationUsed(address indexed authorizer, bytes32 indexed nonce);
    event AuthorizationCanceled(address indexed authorizer, bytes32 indexed nonce);

    error AuthorizationNotUsed(); // for introspection symmetry with USDC
    error AuthorizationAlreadyUsed();
    error AuthorizationExpired();
    error AuthorizationNotYetValid();
    error InvalidSignature();
    error CallerMustBePayee(address expected);
    error CallerMustBeAuthorizer(address expected);

    constructor(string memory name_, string memory symbol_, uint8 decimals_)
        ERC20(name_, symbol_)
        EIP712(name_, "2")
    {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    /// @notice Open faucet for local demos and tests.
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// @notice Whether `nonce` has been consumed by an accepted authorization.
    function authorizationState(address authorizer, bytes32 nonce)
        external view returns (bool)
    {
        return _authorizationStates[_authorizationKey(authorizer, nonce)];
    }

    /// @dev EIP-3009 keys the nonce to the authorizer — stealing a signed
    ///      nonce pair for a different authorizer cannot burn someone else's
    ///      slot (USDC hardening over the raw EIP text).
    function _authorizationKey(address authorizer, bytes32 nonce)
        internal pure returns (bytes32)
    {
        return keccak256(abi.encode(authorizer, nonce));
    }

    /// @notice Gasless transfer: anyone may submit the buyer's signature.
    function transferWithAuthorization(
        address from, address to, uint256 value,
        uint256 validAfter, uint256 validBefore, bytes32 nonce,
        uint8 v, bytes32 r, bytes32 s
    ) external {
        _authorize(
            TRANSFER_WITH_AUTHORIZATION_TYPEHASH,
            from, to, value, validAfter, validBefore, nonce, v, r, s);
        _transfer(from, to, value);
    }

    /// @notice Gasless pull-payment: only the PAYEE may submit. This is the
    ///         function an x402 seller (or facilitator) calls after receiving
    ///         the X-PAYMENT header — the buyer's signature is the only
    ///         approval needed, no allowance ever exists to drain.
    function receiveWithAuthorization(
        address from, address to, uint256 value,
        uint256 validAfter, uint256 validBefore, bytes32 nonce,
        uint8 v, bytes32 r, bytes32 s
    ) external {
        if (msg.sender != to) revert CallerMustBePayee(to);
        _authorize(
            RECEIVE_WITH_AUTHORIZATION_TYPEHASH,
            from, to, value, validAfter, validBefore, nonce, v, r, s);
        _transfer(from, to, value);
    }

    /// @notice Void an unused authorization (e.g. before it becomes payable).
    function cancelAuthorization(address authorizer, bytes32 nonce,
                                 uint8 v, bytes32 r, bytes32 s) external {
        if (msg.sender != authorizer) revert CallerMustBeAuthorizer(authorizer);
        bytes32 digest = keccak256(abi.encodePacked(
            "\x19\x01",
            DOMAIN_SEPARATOR(),
            keccak256(abi.encode(CANCEL_AUTHORIZATION_TYPEHASH, authorizer, nonce))));
        if (ECDSA.recover(digest, v, r, s) != authorizer) revert InvalidSignature();
        bytes32 key = _authorizationKey(authorizer, nonce);
        if (_authorizationStates[key]) revert AuthorizationAlreadyUsed();
        _authorizationStates[key] = true;
        emit AuthorizationCanceled(authorizer, nonce);
    }

    function _authorize(
        bytes32 typehash,
        address from, address to, uint256 value,
        uint256 validAfter, uint256 validBefore, bytes32 nonce,
        uint8 v, bytes32 r, bytes32 s
    ) internal {
        if (block.timestamp < validAfter) revert AuthorizationNotYetValid();
        if (block.timestamp >= validBefore) revert AuthorizationExpired();
        bytes32 key = _authorizationKey(from, nonce);
        if (_authorizationStates[key]) revert AuthorizationAlreadyUsed();
        bytes32 digest = keccak256(abi.encodePacked(
            "\x19\x01",
            DOMAIN_SEPARATOR(),
            keccak256(abi.encode(typehash, from, to, value, validAfter, validBefore, nonce))));
        if (ECDSA.recover(digest, v, r, s) != from) revert InvalidSignature();
        _authorizationStates[key] = true;
        emit AuthorizationUsed(from, nonce);
    }

    /// @notice Exposed for verifiers/facilitators that check the domain before
    ///         trusting a payment requirement's `extra.name`/`extra.version`.
    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return _domainSeparatorV4();
    }
}
