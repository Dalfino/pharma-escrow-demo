// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ComplianceCertificate} from "./ComplianceCertificate.sol";

/// @title ColdChainEscrow
/// @notice Token-settled (e.g. USDC) cold-chain escrow for pharmaceutical shipments.
///         Settlement rules enforced on-chain:
///           1. The seller is paid only if at least `minReadings` sensor readings were
///              recorded and none of them fell outside the safe temperature band.
///           2. Any out-of-band reading refunds the buyer when the trip ends.
///           3. If the oracle goes silent past `deadline`, anyone can trigger a timeout
///              refund — funds can never be locked forever.
///         Temperatures are recorded in milli-degrees Celsius (1 °C = 1000) so breaches
///         such as 8.4 °C are detectable. Each reading extends a keccak hash chain;
///         the final commitment (`evidenceHash`) can be pinned into compliance
///         certificates and verified off-chain against the raw readings log.
contract ColdChainEscrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- errors
    error OnlyBuyer();
    error OnlyOracle();
    error InvalidState(TripState expected, TripState actual);
    error ZeroAmount();
    error ZeroDuration();
    error DurationTooLong();
    error InsufficientReadings(uint256 recorded, uint256 required);
    error DeadlineNotReached(uint64 deadline, uint256 now_);
    error ZeroAddress();

    // ---------------------------------------------------------------- types
    enum TripState { NotStarted, InProgress, Completed }

    // ------------------------------------------------------------ constants
    /// @dev 2 °C in milli-degrees Celsius.
    int256 public constant MIN_TEMP_MILLIC = 2_000;
    /// @dev 8 °C in milli-degrees Celsius.
    int256 public constant MAX_TEMP_MILLIC = 8_000;

    // ------------------------------------------------------------ immutable
    address public immutable buyer;
    address public immutable seller;
    address public immutable oracle;
    IERC20 public immutable paymentToken;
    /// @notice Optional ERC-721 certificate contract; address(0) disables minting.
    address public immutable certificate;
    /// @notice Minimum number of sensor readings required before the seller can be paid.
    uint256 public immutable minReadings;
    /// @notice Upper bound for the duration passed to `startTrip`.
    uint256 public immutable maxTripDuration;

    // ------------------------------------------------------------- mutable
    TripState public state;
    uint256 public escrowAmount;
    uint64 public deadline;
    bool public tempBreached;
    bool public timedOut;
    int256 public lastTemperatureMilliC;
    uint256 public readingsRecorded;
    /// @notice Running keccak hash chain over (previousHash, tempMilliC, timestamp).
    ///         Equals the final evidence commitment once the trip is Completed.
    bytes32 public evidenceHash;

    // -------------------------------------------------------------- events
    event TripStarted(address indexed buyer, uint256 amount, uint64 deadline);
    event TemperatureRecorded(int256 tempMilliC, bool safe, bytes32 evidenceHash);
    event PaymentReleased(address indexed seller, uint256 amount, bytes32 evidenceCommitment);
    event PaymentRefunded(address indexed buyer, uint256 amount, string reason);
    event TripTimedOut(uint64 deadline);
    event CertificateMintFailed(address indexed certificate, bytes32 evidenceCommitment);

    // ------------------------------------------------------------ modifiers
    modifier onlyOracle() {
        if (msg.sender != oracle) revert OnlyOracle();
        _;
    }

    modifier inState(TripState expected) {
        if (state != expected) revert InvalidState(expected, state);
        _;
    }

    /**
     * @param paymentToken_    ERC20 settlement token (e.g. USDC / testnet USDC).
     * @param seller_          Party receiving payment on compliant delivery.
     * @param oracle_          Party allowed to submit readings and end the trip.
     * @param certificate_     ComplianceCertificate contract (address(0) to disable).
     * @param minReadings_     Minimum readings before release is possible (> 0).
     * @param maxTripDuration_ Upper bound (seconds) for the startTrip duration.
     */
    constructor(
        IERC20 paymentToken_,
        address seller_,
        address oracle_,
        address certificate_,
        uint256 minReadings_,
        uint256 maxTripDuration_
    ) {
        buyer = msg.sender;
        if (seller_ == address(0) || oracle_ == address(0)) revert ZeroAddress();
        seller = seller_;
        oracle = oracle_;
        paymentToken = paymentToken_;
        certificate = certificate_;
        minReadings = minReadings_;
        maxTripDuration = maxTripDuration_;
        evidenceHash = 0;
    }

    /// @notice Buyer funds the escrow with `amount` of the payment token and sets
    ///         the trip deadline to `block.timestamp + durationSeconds`.
    ///         The buyer must have approved the escrow for at least `amount` first.
    function startTrip(uint256 amount, uint256 durationSeconds) external inState(TripState.NotStarted) {
        if (msg.sender != buyer) revert OnlyBuyer();
        if (amount == 0) revert ZeroAmount();
        if (durationSeconds == 0) revert ZeroDuration();
        if (durationSeconds > maxTripDuration) revert DurationTooLong();

        escrowAmount = amount;
        deadline = uint64(block.timestamp + durationSeconds);
        state = TripState.InProgress;

        paymentToken.safeTransferFrom(buyer, address(this), amount);
        emit TripStarted(buyer, amount, deadline);
    }

    /// @notice Oracle submits one sensor reading in milli-degrees Celsius.
    ///         Out-of-band readings flag the trip as breached (refund on end).
    ///         Every reading extends the evidence hash chain.
    function recordTemperature(int256 tempMilliC) external onlyOracle inState(TripState.InProgress) {
        bool safe = tempMilliC >= MIN_TEMP_MILLIC && tempMilliC <= MAX_TEMP_MILLIC;
        if (!safe) {
            tempBreached = true;
        }
        lastTemperatureMilliC = tempMilliC;
        evidenceHash = keccak256(abi.encode(evidenceHash, tempMilliC, block.timestamp));
        readingsRecorded += 1;
        emit TemperatureRecorded(tempMilliC, safe, evidenceHash);
    }

    /// @notice Oracle closes the trip. The seller is paid only when at least
    ///         `minReadings` readings exist and none breached the safe band;
    ///         otherwise the buyer is refunded. Settlement follows
    ///         checks-effects-interactions behind a reentrancy guard.
    function endTrip() external onlyOracle inState(TripState.InProgress) nonReentrant {
        // A breach can be reported with a short log; a clean release needs full evidence.
        if (readingsRecorded < minReadings && !tempBreached) {
            revert InsufficientReadings(readingsRecorded, minReadings);
        }

        uint256 amount = escrowAmount;
        bytes32 commitment = evidenceHash;
        state = TripState.Completed;

        if (tempBreached) {
            paymentToken.safeTransfer(buyer, amount);
            emit PaymentRefunded(buyer, amount, "temperature-breach");
        } else {
            paymentToken.safeTransfer(seller, amount);
            emit PaymentReleased(seller, amount, commitment);
            if (certificate != address(0)) {
                // Non-blocking: a misbehaving certificate contract must never
                // trap the payment after a compliant delivery.
                try ComplianceCertificate(certificate).mintCertificate(buyer, commitment) {
                    // certificate minted
                } catch {
                    emit CertificateMintFailed(certificate, commitment);
                }
            }
        }
    }

    /// @notice Permissionless timeout: if the oracle went silent past the deadline,
    ///         anyone can refund the buyer. Prevents permanently locked funds.
    function timeoutRefund() external inState(TripState.InProgress) nonReentrant {
        if (block.timestamp <= deadline) {
            revert DeadlineNotReached(deadline, block.timestamp);
        }
        uint256 amount = escrowAmount;
        timedOut = true;
        state = TripState.Completed;
        paymentToken.safeTransfer(buyer, amount);
        emit TripTimedOut(deadline);
        emit PaymentRefunded(buyer, amount, "oracle-timeout");
    }

    /// @notice Current balance held by the escrow (payment token).
    function getBalance() external view returns (uint256) {
        return paymentToken.balanceOf(address(this));
    }
}
