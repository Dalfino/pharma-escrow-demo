// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/// @title IDeliveryVerifier
/// @notice Pluggable completion check for Verifier-mode mandates. The BUYER names the
///         verifier when signing the mandate, so trusting it is the buyer's delegated
///         decision — the escrow never picks a verifier on its own.
interface IDeliveryVerifier {
    /// @dev Verifiers may be stateful (e.g. one-shot proofs): this is a CALL, not a
    ///      staticcall. It runs inside the escrow's reentrancy guard, before any
    ///      balance moves; a revert bubbles up and nothing is released.
    /// @param mandateId EIP-712 digest of the mandate being released.
    /// @param proof     Verifier-specific proof (e.g. an on-chain evidence commitment).
    function verify(bytes32 mandateId, address buyer, address seller, bytes calldata proof)
        external
        returns (bool);
}

/// @title AgentEscrow (v0.5 — signed-mandate escrow for machine-to-machine trade)
/// @notice The trust layer between a buyer's agent and a seller's agent that do not
///         trust each other. AP2 (Agent Payments Protocol) makes a user's intent
///         verifiable through wallet-signed Mandates; what it leaves open is
///         fulfillment — proof that the seller actually delivered. This contract
///         closes that loop on-chain:
///           1. **Mandate** — the buyer's wallet signs the rules of engagement
///              (seller, token, exact amount, expiry, what is being bought, and how
///              delivery will be proven) as an EIP-712 typed message. A tampered
///              mandate fails signature verification and can never open an escrow.
///              EOAs sign with secp256k1; smart-contract wallets verify via ERC-1271.
///           2. **Escrow** — the buyer deposits exactly the mandated amount.
    ///           3. **Verifiable fulfillment** — three proof modes, chosen by the mandate
    ///              and enforced by the contract (a mandate can only settle through its
    ///              own mode): Reveal (the seller publishes a preimage of the mandated
    ///              hash — delivery and payment land in one call), Accept (the seller
    ///              announces the artifact; the buyer accepts, or the seller claims
    ///              once a review window has passed in silence), Verifier (a
    ///              buyer-named contract checks the proof — e.g. a device-attested
    ///              cold-chain trip).
///           4. **Timeout** — an undelivered mandate is refundable by anyone after
///              expiry, so funds can never be locked forever.
///         Signature malleability is irrelevant here by construction: every signature
///         authorizes a one-shot, id-keyed transition that is consumed on first use.
contract AgentEscrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- errors
    error OnlyBuyer(address sender);
    error OnlySeller(address sender);
    error InvalidStatus(Status expected, Status actual);
    error ZeroAddress();
    error ZeroAmount();
    error MandateExpired(uint64 expiry, uint256 now_);
    error MandateNotExpired(uint64 expiry, uint256 now_);
    error NonceAlreadyUsed(address buyer, uint256 nonce);
    error MandateAlreadyOpened(bytes32 id);
    error InvalidMandateSignature(address buyer);
    error InvalidAcceptanceSignature(address buyer);
    error InvalidDeliveryProof(bytes32 id);
    error ReviewWindowTooLong(uint64 window, uint64 maxWindow);
    error ReviewWindowStillOpen(bytes32 id, uint64 reviewUntil);
    error VerifierWithReviewWindow();
    error ProofModeMismatch(Mode expected, Mode actual);

    // ------------------------------------------------------------------ types
    enum Status { Unused, Open, Funded, Delivered, Released, Refunded }
    enum Mode { Reveal, Accept, Verifier }
    enum ProofKind { Reveal, Acceptance, SilentBuyer, Verifier }

    /// @dev Rules of engagement signed by the buyer's wallet (AP2-style mandate).
    struct Mandate {
        address buyer;           // signs the mandate; funds it; receives any refund
        address seller;          // paid when the mandate is fulfilled
        address token;           // ERC20 settlement token
        uint256 amount;          // exact payment in token units (all-or-nothing)
        uint64 expiry;           // no funding / no delivery at or after this timestamp
        uint64 reviewWindow;     // Accept mode: seconds the buyer gets to respond
        bytes32 scope;           // keccak of the off-chain description of the purchase
        bytes32 deliverableHash; // Reveal: keccak of the preimage · Accept/Verifier: offer id
        address verifier;        // Verifier mode: IDeliveryVerifier (address(0) otherwise)
        uint256 nonce;           // buyer-scoped, one-shot
    }

    /// @dev On-chain state of one mandate.
    struct Record {
        address buyer;
        address seller;
        address token;
        address verifier;
        uint256 amount;          // contractual amount; the escrow may hold less
        uint256 locked;          // tokens actually pulled in (amount - any transfer fee)
        bytes32 scope;
        bytes32 deliverableHash;
        uint64 expiry;
        uint64 reviewWindow;
        uint64 deliveredAt;      // Accept mode: when the seller announced delivery
        bytes32 deliveredHash;   // Accept mode: artifact hash the seller announced
        Status status;
        uint64 settlementBlock;  // block of the release / refund (on-chain receipt)
    }

    // ------------------------------------------------------------ constants
    /// @dev EIP-712 domain + typed-data definitions.
    string public constant NAME = "AgentEscrow";
    string public constant VERSION = "0.5.0";
    bytes32 public constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 public constant MANDATE_TYPEHASH = keccak256(
        "Mandate(address buyer,address seller,address token,uint256 amount,uint64 expiry,uint64 reviewWindow,bytes32 scope,bytes32 deliverableHash,address verifier,uint256 nonce)"
    );
    bytes32 public constant ACCEPTANCE_TYPEHASH =
        keccak256("Acceptance(bytes32 mandateId,bytes32 artifactHash)");
    /// @dev Upper bound for the review window in a mandate.
    uint64 public constant MAX_REVIEW_WINDOW = 30 days;

    // ------------------------------------------------------------ immutable
    uint256 private immutable _initialChainId;
    bytes32 private immutable _initialDomainSeparator;

    // ------------------------------------------------------------- mutable
    /// @dev mandateId (EIP-712 digest) => on-chain record.
    mapping(bytes32 => Record) private _mandates;
    /// @dev buyer => nonce => consumed.
    mapping(address => mapping(uint256 => bool)) public usedNonce;

    uint256 public mandateCount;   // mandates opened
    uint256 public releasedCount;  // mandates paid to the seller
    uint256 public refundedCount;  // mandates refunded to the buyer

    // --------------------------------------------------------------- events
    event MandateOpened(
        bytes32 indexed id,
        address indexed buyer,
        address indexed seller,
        address token,
        uint256 amount,
        Mode mode,
        uint64 expiry
    );
    event MandateFunded(bytes32 indexed id, address indexed buyer, uint256 amount);
    event PreimageRevealed(bytes32 indexed id, bytes preimage);
    event DeliveryAnnounced(
        bytes32 indexed id, address indexed seller, bytes32 artifactHash, uint64 reviewUntil
    );
    event MandateReleased(
        bytes32 indexed id,
        address indexed seller,
        uint256 amount,
        ProofKind kind,
        uint64 settlementBlock
    );
    event MandateRefunded(
        bytes32 indexed id,
        address indexed buyer,
        uint256 amount,
        string reason,
        uint64 settlementBlock
    );

    constructor() {
        _initialChainId = block.chainid;
        _initialDomainSeparator = _computeDomainSeparator();
    }

    // ------------------------------------------------------------ EIP-712
    /// @notice Current EIP-712 domain separator (recomputed if the chain id changes).
    function domainSeparator() public view returns (bytes32) {
        return block.chainid == _initialChainId ? _initialDomainSeparator : _computeDomainSeparator();
    }

    function _computeDomainSeparator() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                DOMAIN_TYPEHASH,
                keccak256(bytes(NAME)),
                keccak256(bytes(VERSION)),
                block.chainid,
                address(this)
            )
        );
    }

    function _mandateStructHash(Mandate memory m) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                MANDATE_TYPEHASH,
                m.buyer,
                m.seller,
                m.token,
                m.amount,
                m.expiry,
                m.reviewWindow,
                m.scope,
                m.deliverableHash,
                m.verifier,
                m.nonce
            )
        );
    }

    /// @notice EIP-712 digest of a mandate. Doubles as the mandate id.
    function mandateId(Mandate calldata m) public view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(), _mandateStructHash(m)));
    }

    /// @notice EIP-712 digest the buyer signs to accept an announced artifact.
    function acceptanceDigest(bytes32 id, bytes32 artifactHash) public view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(ACCEPTANCE_TYPEHASH, id, artifactHash));
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(), structHash));
    }

    /// @dev Every fulfillment path is reserved for its own mode, so a seller can never
    ///      swap a mandated proof type for an easier one (e.g. claim a Reveal mandate
    ///      through the review window without ever revealing the preimage).
    function _requireMode(Record storage r, Mode expected) private view {
        Mode actual = r.verifier != address(0)
            ? Mode.Verifier
            : (r.reviewWindow != 0 ? Mode.Accept : Mode.Reveal);
        if (actual != expected) revert ProofModeMismatch(expected, actual);
    }

    // -------------------------------------------------------------- opening
    /// @notice Proof mode selected by the mandate's own fields.
    function modeOf(Mandate calldata m) public pure returns (Mode) {
        if (m.verifier != address(0)) return Mode.Verifier;
        if (m.reviewWindow != 0) return Mode.Accept;
        return Mode.Reveal;
    }

    /// @notice Full on-chain record of a mandate.
    function getMandate(bytes32 id) external view returns (Record memory) {
        return _mandates[id];
    }

    /// @notice Register a wallet-signed mandate. Permissionless (buyer, seller or a
    ///         relay may submit); nothing is locked until the buyer calls `fund`.
    function open(Mandate calldata m, bytes calldata signature) external {
        if (m.buyer == address(0) || m.seller == address(0) || m.token == address(0)) {
            revert ZeroAddress();
        }
        if (m.amount == 0) revert ZeroAmount();
        if (m.expiry <= block.timestamp) revert MandateExpired(m.expiry, block.timestamp);
        if (m.reviewWindow > MAX_REVIEW_WINDOW) {
            revert ReviewWindowTooLong(m.reviewWindow, MAX_REVIEW_WINDOW);
        }
        if (m.verifier != address(0) && m.reviewWindow != 0) revert VerifierWithReviewWindow();

        bytes32 id = mandateId(m);
        if (_mandates[id].status != Status.Unused) revert MandateAlreadyOpened(id);
        if (usedNonce[m.buyer][m.nonce]) revert NonceAlreadyUsed(m.buyer, m.nonce);
        if (!SignatureChecker.isValidSignatureNowCalldata(m.buyer, id, signature)) {
            revert InvalidMandateSignature(m.buyer);
        }

        usedNonce[m.buyer][m.nonce] = true;
        Record storage r = _mandates[id];
        r.buyer = m.buyer;
        r.seller = m.seller;
        r.token = m.token;
        r.verifier = m.verifier;
        r.amount = m.amount;
        r.scope = m.scope;
        r.deliverableHash = m.deliverableHash;
        r.expiry = m.expiry;
        r.reviewWindow = m.reviewWindow;
        r.status = Status.Open;
        mandateCount += 1;

        emit MandateOpened(id, m.buyer, m.seller, m.token, m.amount, modeOf(m), m.expiry);
    }

    /// @notice Buyer locks exactly the mandated amount. The buyer must have approved
    ///         the escrow for at least `amount` first.
    function fund(bytes32 id) external nonReentrant {
        Record storage r = _mandates[id];
        if (r.status != Status.Open) revert InvalidStatus(Status.Open, r.status);
        if (msg.sender != r.buyer) revert OnlyBuyer(msg.sender);
        if (block.timestamp >= r.expiry) revert MandateExpired(r.expiry, block.timestamp);

        // msg.sender is provably the mandate buyer (OnlyBuyer above); pulling from
        // msg.sender instead of r.buyer keeps the transfer source trivially local.
        // Balance-delta accounting: the escrow locks what actually LANDED, so
        // fee-on-transfer / rebasing tokens can never promise a payout the
        // escrow does not hold (the fee is borne by the mandate, never minted
        // out of thin air and never borrowed from another mandate).
        // Effects land AFTER the external call: during the pull the status is
        // still Open, so a reentrant settle attempt dies on the status gate
        // (and a reentrant fund dies on this function's nonReentrant guard).
        uint256 balBefore = IERC20(r.token).balanceOf(address(this));
        IERC20(r.token).safeTransferFrom(msg.sender, address(this), r.amount);
        r.status = Status.Funded;
        r.locked = IERC20(r.token).balanceOf(address(this)) - balBefore;
        emit MandateFunded(id, r.buyer, r.amount);
    }

    // ------------------------------------------------- fulfillment: reveal
    /// @notice Reveal mode — anyone presents the preimage of the mandated hash. The
    ///         seller is paid in this same call (delivery and settlement in one block).
    ///         Permissionless: a buyer who learned the preimage off-chain can only
    ///         trigger the payment the seller is owed.
    function releaseWithPreimage(bytes32 id, bytes calldata preimage) external nonReentrant {
        Record storage r = _mandates[id];
        if (r.status != Status.Funded) revert InvalidStatus(Status.Funded, r.status);
        _requireMode(r, Mode.Reveal);
        if (block.timestamp >= r.expiry) revert MandateExpired(r.expiry, block.timestamp);
        if (keccak256(preimage) != r.deliverableHash) revert InvalidDeliveryProof(id);

        emit PreimageRevealed(id, preimage);
        _release(id, r, ProofKind.Reveal);
    }

    // ------------------------------------------------- fulfillment: accept
    /// @notice Accept mode — the seller announces the delivered artifact's hash and
    ///         starts the buyer's review window.
    function deliver(bytes32 id, bytes32 artifactHash) external {
        Record storage r = _mandates[id];
        if (r.status != Status.Funded) revert InvalidStatus(Status.Funded, r.status);
        _requireMode(r, Mode.Accept);
        if (msg.sender != r.seller) revert OnlySeller(msg.sender);
        if (block.timestamp >= r.expiry) revert MandateExpired(r.expiry, block.timestamp);

        r.status = Status.Delivered;
        r.deliveredAt = uint64(block.timestamp);
        r.deliveredHash = artifactHash;
        emit DeliveryAnnounced(
            id, r.seller, artifactHash, uint64(block.timestamp) + r.reviewWindow
        );
    }

    /// @notice Accept mode — buyer approves the announced artifact directly.
    function accept(bytes32 id) external nonReentrant {
        Record storage r = _mandates[id];
        if (r.status != Status.Delivered) revert InvalidStatus(Status.Delivered, r.status);
        _requireMode(r, Mode.Accept);
        if (msg.sender != r.buyer) revert OnlyBuyer(msg.sender);

        _release(id, r, ProofKind.Acceptance);
    }

    /// @notice Accept mode — the buyer signed an acceptance of the announced artifact
    ///         off-chain; anyone (typically the seller) redeems it.
    function releaseWithAcceptance(bytes32 id, bytes calldata signature) external nonReentrant {
        Record storage r = _mandates[id];
        if (r.status != Status.Delivered) revert InvalidStatus(Status.Delivered, r.status);
        _requireMode(r, Mode.Accept);
        bytes32 digest = acceptanceDigest(id, r.deliveredHash);
        if (!SignatureChecker.isValidSignatureNowCalldata(r.buyer, digest, signature)) {
            revert InvalidAcceptanceSignature(r.buyer);
        }

        _release(id, r, ProofKind.Acceptance);
    }

    /// @notice Accept mode — buyer rejects the delivery; the deposit is refunded.
    function reject(bytes32 id, string calldata reason) external nonReentrant {
        Record storage r = _mandates[id];
        if (r.status != Status.Delivered) revert InvalidStatus(Status.Delivered, r.status);
        _requireMode(r, Mode.Accept);
        if (msg.sender != r.buyer) revert OnlyBuyer(msg.sender);

        _refund(id, r, reason);
    }

    /// @notice Accept mode — the seller is paid once the review window has passed
    ///         without the buyer accepting or rejecting. Silence is acceptance.
    function claim(bytes32 id) external nonReentrant {
        Record storage r = _mandates[id];
        if (r.status != Status.Delivered) revert InvalidStatus(Status.Delivered, r.status);
        _requireMode(r, Mode.Accept);
        if (msg.sender != r.seller) revert OnlySeller(msg.sender);
        uint64 reviewUntil = r.deliveredAt + r.reviewWindow;
        if (block.timestamp < reviewUntil) revert ReviewWindowStillOpen(id, reviewUntil);

        _release(id, r, ProofKind.SilentBuyer);
    }

    // ---------------------------------------------- fulfillment: verifier
    /// @notice Verifier mode — the buyer-named verifier contract checks the proof.
    function releaseWithVerifier(bytes32 id, bytes calldata proof) external nonReentrant {
        Record storage r = _mandates[id];
        if (r.status != Status.Funded) revert InvalidStatus(Status.Funded, r.status);
        _requireMode(r, Mode.Verifier);
        if (block.timestamp >= r.expiry) revert MandateExpired(r.expiry, block.timestamp);
        if (!IDeliveryVerifier(r.verifier).verify(id, r.buyer, r.seller, proof)) {
            revert InvalidDeliveryProof(id);
        }

        _release(id, r, ProofKind.Verifier);
    }

    // -------------------------------------------------------------- timeout
    /// @notice Permissionless timeout: once the mandate has expired undelivered,
    ///         anyone can refund the buyer. A delivery that arrived on time is not
    ///         affected — it settles through accept / reject / claim.
    function expireRefund(bytes32 id) external nonReentrant {
        Record storage r = _mandates[id];
        if (r.status != Status.Funded) revert InvalidStatus(Status.Funded, r.status);
        if (block.timestamp < r.expiry) revert MandateNotExpired(r.expiry, block.timestamp);

        _refund(id, r, "mandate-expired");
    }

    // ------------------------------------------------------------- settlement
    /// @dev Checks-effects-interactions: status, counters and the receipt event are
    ///      written before the token leaves the contract.
    function _release(bytes32 id, Record storage r, ProofKind kind) private {
        r.status = Status.Released;
        r.settlementBlock = uint64(block.number);
        releasedCount += 1;
        emit MandateReleased(id, r.seller, r.amount, kind, uint64(block.number));
        IERC20(r.token).safeTransfer(r.seller, r.locked);
    }

    function _refund(bytes32 id, Record storage r, string memory reason) private {
        r.status = Status.Refunded;
        r.settlementBlock = uint64(block.number);
        refundedCount += 1;
        emit MandateRefunded(id, r.buyer, r.amount, reason, uint64(block.number));
        IERC20(r.token).safeTransfer(r.buyer, r.locked);
    }

    /// @notice Tokens currently held in escrow for `token`.
    function held(address token) external view returns (uint256) {
        return IERC20(token).balanceOf(address(this));
    }
}
