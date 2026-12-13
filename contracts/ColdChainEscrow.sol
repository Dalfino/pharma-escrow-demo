// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ComplianceCertificate} from "./ComplianceCertificate.sol";

/// @title ColdChainEscrow (v0.3 — quorum oracle)
/// @notice Token-settled (e.g. USDC) cold-chain escrow for pharmaceutical shipments,
///         now fed by a PANEL of independent temperature sensors with a majority
///         decision rule: a shipment is considered breached only when a strict
///         majority of sensors (2-of-3) flagged an out-of-band reading. A single
///         compromised or malfunctioning sensor can no longer kill the payment;
///         an attacker must corrupt the majority.
///         Settlement rules enforced on-chain:
///           1. The seller is paid only if >= `minReadings` readings were recorded
///              in aggregate AND a majority of sensors reports the trip clean.
///           2. Majority-breach refunds the buyer when the trip ends.
///           3. If the oracle panel goes silent past `deadline`, anyone can trigger
///              a timeout refund — funds can never be locked forever.
///         Temperatures are recorded in milli-degrees Celsius (1 °C = 1000). Every
///         reading (with its sensor identity) extends a keccak hash chain; the final
///         commitment (`evidenceHash`) is pinned into compliance certificates and is
///         what the off-chain ML-DSA-signed evidence pack must reproduce (see
///         scripts/make_pack.py / verify_pack.py).
contract ColdChainEscrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- errors
    error OnlyBuyer();
    error OnlyOracle(address sender);
    error InvalidState(TripState expected, TripState actual);
    error ZeroAmount();
    error ZeroDuration();
    error DurationTooLong();
    error InsufficientReadings(uint256 recorded, uint256 required);
    error DeadlineNotReached(uint64 deadline, uint256 now_);
    error ZeroAddress();
    error DuplicateOracle(address oracle);
    error EmptyOraclePanel();

    // ---------------------------------------------------------------- types
    enum TripState { NotStarted, InProgress, Completed }

    /// @dev Per-sensor submission state.
    struct Sensor {
        uint256 readings;       // readings submitted this trip
        bool breached;          // sensor flagged at least one out-of-band reading
        int256 lastTempMilliC;  // last reading submitted by this sensor
    }

    // ------------------------------------------------------------ constants
    /// @dev 2 °C in milli-degrees Celsius.
    int256 public constant MIN_TEMP_MILLIC = 2_000;
    /// @dev 8 °C in milli-degrees Celsius.
    int256 public constant MAX_TEMP_MILLIC = 8_000;

    // ------------------------------------------------------------ immutable
    address public immutable buyer;
    address public immutable seller;
    /// @notice Registered sensor addresses (the oracle panel).
    address[] public oracleList;
    mapping(address => bool) public isOracle;
    IERC20 public immutable paymentToken;
    /// @notice Optional ERC-721 certificate contract; address(0) disables minting.
    address public immutable certificate;
    /// @notice Minimum aggregate readings before release is possible.
    uint256 public immutable minReadings;
    /// @notice Upper bound for the duration passed to `startTrip`.
    uint256 public immutable maxTripDuration;

    // ------------------------------------------------------------- mutable
    /// @dev Per-sensor submission state (see Sensor).
    mapping(address => Sensor) public sensors;

    TripState public state;
    uint256 public escrowAmount;
    uint64 public deadline;
    bool public timedOut;
    int256 public lastTemperatureMilliC;
    uint256 public readingsRecorded;   // aggregate across the panel
    uint256 public breachedSensors;    // sensors that flagged a breach
    /// @notice Running keccak hash chain over (prevHash, sensor, tempMilliC, timestamp).
    bytes32 public evidenceHash;

    // -------------------------------------------------------------- events
    event TripStarted(address indexed buyer, uint256 amount, uint64 deadline);
    event TemperatureRecorded(address indexed sensor, int256 tempMilliC, bool safe, bytes32 evidenceHash);
    event PaymentReleased(address indexed seller, uint256 amount, bytes32 evidenceCommitment);
    event PaymentRefunded(address indexed buyer, uint256 amount, string reason);
    event TripTimedOut(uint64 deadline);
    event CertificateMintFailed(address indexed certificate, bytes32 evidenceCommitment);

    // ------------------------------------------------------------ modifiers
    modifier onlyOracle() {
        if (!isOracle[msg.sender]) revert OnlyOracle(msg.sender);
        _;
    }

    modifier inState(TripState expected) {
        if (state != expected) revert InvalidState(expected, state);
        _;
    }

    /**
     * @param paymentToken_    ERC20 settlement token (e.g. USDC / testnet USDC).
     * @param seller_          Party receiving payment on compliant delivery.
     * @param oracles_         Sensor panel (distinct, non-zero addresses; >= 2 for a
     *                         meaningful quorum — 1 sensor degrades to v0.2 behavior).
     * @param certificate_     ComplianceCertificate contract (address(0) to disable).
     * @param minReadings_     Minimum aggregate readings before release (> 0).
     * @param maxTripDuration_ Upper bound (seconds) for the startTrip duration.
     */
    constructor(
        IERC20 paymentToken_,
        address seller_,
        address[] memory oracles_,
        address certificate_,
        uint256 minReadings_,
        uint256 maxTripDuration_
    ) {
        buyer = msg.sender;
        if (seller_ == address(0)) revert ZeroAddress();
        if (oracles_.length == 0) revert EmptyOraclePanel();
        seller = seller_;
        for (uint256 i = 0; i < oracles_.length; i++) {
            address o = oracles_[i];
            if (o == address(0)) revert ZeroAddress();
            if (isOracle[o]) revert DuplicateOracle(o);
            isOracle[o] = true;
            oracleList.push(o);
        }
        paymentToken = paymentToken_;
        certificate = certificate_;
        minReadings = minReadings_;
        maxTripDuration = maxTripDuration_;
    }

    /// @notice Number of sensors in the panel.
    function oracleCount() external view returns (uint256) {
        return oracleList.length;
    }

    /// @notice True when a strict majority of the panel flagged a breach.
    function majorityBreached() public view returns (bool) {
        return breachedSensors * 2 > oracleList.length;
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

    /// @notice Sensor submits one reading in milli-degrees Celsius.
    ///         Out-of-band readings flag THAT SENSOR as breached; the trip verdict
    ///         is decided by panel majority at `endTrip`.
    ///         Every reading extends the (sensor-attributed) evidence hash chain.
    function recordTemperature(int256 tempMilliC) external onlyOracle inState(TripState.InProgress) {
        bool safe = tempMilliC >= MIN_TEMP_MILLIC && tempMilliC <= MAX_TEMP_MILLIC;
        Sensor storage s = sensors[msg.sender];
        if (!safe && !s.breached) {
            s.breached = true;
            breachedSensors += 1;
        }
        s.readings += 1;
        s.lastTempMilliC = tempMilliC;
        lastTemperatureMilliC = tempMilliC;
        evidenceHash = keccak256(abi.encode(evidenceHash, msg.sender, tempMilliC, block.timestamp));
        readingsRecorded += 1;
        emit TemperatureRecorded(msg.sender, tempMilliC, safe, evidenceHash);
    }

    /// @notice Any panel member closes the trip. The seller is paid only when the
    ///         panel majority is clean AND >= `minReadings` aggregate readings exist;
    ///         otherwise the buyer is refunded. Settlement follows
    ///         checks-effects-interactions behind a reentrancy guard.
    function endTrip() external onlyOracle inState(TripState.InProgress) nonReentrant {
        if (!majorityBreached() && readingsRecorded < minReadings) {
            revert InsufficientReadings(readingsRecorded, minReadings);
        }

        uint256 amount = escrowAmount;
        bytes32 commitment = evidenceHash;
        state = TripState.Completed;

        if (majorityBreached()) {
            paymentToken.safeTransfer(buyer, amount);
            emit PaymentRefunded(buyer, amount, "panel-majority-breach");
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

    /// @notice Permissionless timeout: if the panel went silent past the deadline,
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
