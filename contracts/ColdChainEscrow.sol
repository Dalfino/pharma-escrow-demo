// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {P256} from "@openzeppelin/contracts/utils/cryptography/P256.sol";
import {ComplianceCertificate} from "./ComplianceCertificate.sol";

/// @title ColdChainEscrow (v0.4 — hardware-attested quorum oracle)
/// @notice Token-settled (e.g. USDC) cold-chain escrow for pharmaceutical shipments.
///         Building on v0.3's 2-of-3 sensor quorum, v0.4 adds:
///           1. **Device attestation** — every sensor is bound to a P-256 (secp256r1)
///              device public key at deploy. Each reading must carry a valid ECDSA
///              signature from that device over
///              `sha256(abi.encode(sensor, tempMilliC, deviceTimestamp, readingIndex))`,
///              exactly the digest scheme an ATECC608B secure element produces (it
///              signs SHA-256 digests with a P-256 key). A stolen sensor EOA can no
///              longer forge readings: without the device key, signatures fail.
///              Low-s signatures are enforced (malleability-safe); device timestamps
///              must be within `DEVICE_TS_TOLERANCE` of block time (skew guard).
///           2. **Clean-evidence rule** — release requires ≥ `minReadings` readings
///              from NON-breached sensors (v0.3 counted aggregate readings, so a
///              chatty compromised sensor could satisfy the evidence gate with
///              readings that then got disowned by its own breach flag).
///         Unchanged from v0.3: strict-majority breach verdict (one tampered sensor
///         cannot kill the payment), permissionless timeout refund, sensor-attributed
///         keccak evidence chain, non-blocking certificate mint, milli-degree temps.
contract ColdChainEscrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- errors
    error OnlyBuyer();
    error OnlyOracle(address sender);
    error InvalidState(TripState expected, TripState actual);
    error ZeroAmount();
    error ZeroDuration();
    error DurationTooLong();
    error InsufficientCleanReadings(uint256 cleanReadings, uint256 required);
    error DeadlineNotReached(uint64 deadline, uint256 now_);
    error ZeroAddress();
    error DuplicateOracle(address oracle);
    error EmptyOraclePanel();
    error PanelDeviceMismatch(uint256 oracles, uint256 devices);
    error DeviceNotInPanel(address sensor);
    error DuplicateDeviceKey(address sensor);
    error InvalidDevicePublicKey(bytes32 qx, bytes32 qy);
    error DeviceTimestampSkew(uint64 deviceTimestamp, uint64 blockTimestamp);
    error BadDeviceSignature(address sensor);

    // ---------------------------------------------------------------- types
    enum TripState { NotStarted, InProgress, Completed }

    /// @dev Per-sensor submission state.
    struct Sensor {
        uint256 readings;       // readings submitted this trip
        bool breached;          // sensor flagged at least one out-of-band reading
        int256 lastTempMilliC;  // last reading submitted by this sensor
    }

    /// @dev Sensor address bound to its P-256 device public key (ATECC608B style).
    struct DeviceKey {
        address sensor;
        bytes32 qx;
        bytes32 qy;
    }

    // ------------------------------------------------------------ constants
    /// @dev 2 °C in milli-degrees Celsius.
    int256 public constant MIN_TEMP_MILLIC = 2_000;
    /// @dev 8 °C in milli-degrees Celsius.
    int256 public constant MAX_TEMP_MILLIC = 8_000;
    /// @dev Max |block.timestamp - deviceTimestamp| for a reading to be accepted.
    ///      The device clock lives on the sensor MCU (the ATECC608B itself has no
    ///      RTC), so generous skew tolerance is required on real hardware.
    uint64 public constant DEVICE_TS_TOLERANCE = 15 minutes;

    // ------------------------------------------------------------ immutable
    address public immutable buyer;
    address public immutable seller;
    /// @notice Registered sensor addresses (the oracle panel).
    address[] public oracleList;
    mapping(address => bool) public isOracle;
    IERC20 public immutable paymentToken;
    /// @notice Optional ERC-721 certificate contract; address(0) disables minting.
    address public immutable certificate;
    /// @notice Minimum readings from NON-breached sensors before release.
    uint256 public immutable minReadings;
    /// @notice Upper bound for the duration passed to `startTrip`.
    uint256 public immutable maxTripDuration;

    // ------------------------------------------------------------- mutable
    /// @dev Per-sensor submission state (see Sensor).
    mapping(address => Sensor) public sensors;
    /// @dev P-256 device public key per sensor (set once in the constructor).
    mapping(address => bytes32) public deviceQx;
    mapping(address => bytes32) public deviceQy;

    TripState public state;
    uint256 public escrowAmount;
    uint64 public deadline;
    bool public timedOut;
    int256 public lastTemperatureMilliC;
    uint256 public readingsRecorded;   // aggregate across the panel (informational)
    uint256 public breachedSensors;    // sensors that flagged a breach
    /// @notice Running keccak hash chain over (prevHash, sensor, tempMilliC, timestamp).
    bytes32 public evidenceHash;

    // -------------------------------------------------------------- events
    event TripStarted(address indexed buyer, uint256 amount, uint64 deadline);
    event TemperatureRecorded(
        address indexed sensor, int256 tempMilliC, bool safe, bytes32 evidenceHash
    );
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
     * @param oracles_         Sensor panel (distinct, non-zero addresses).
     * @param devices_         P-256 device public keys, one per sensor, same order.
     * @param certificate_     ComplianceCertificate contract (address(0) to disable).
     * @param minReadings_     Minimum NON-BREACHED readings before release (> 0).
     * @param maxTripDuration_ Upper bound (seconds) for the startTrip duration.
     */
    constructor(
        IERC20 paymentToken_,
        address seller_,
        address[] memory oracles_,
        DeviceKey[] memory devices_,
        address certificate_,
        uint256 minReadings_,
        uint256 maxTripDuration_
    ) {
        buyer = msg.sender;
        if (seller_ == address(0)) revert ZeroAddress();
        if (oracles_.length == 0) revert EmptyOraclePanel();
        if (oracles_.length != devices_.length) {
            revert PanelDeviceMismatch(oracles_.length, devices_.length);
        }
        seller = seller_;
        for (uint256 i = 0; i < oracles_.length; i++) {
            address o = oracles_[i];
            if (o == address(0)) revert ZeroAddress();
            if (isOracle[o]) revert DuplicateOracle(o);
            isOracle[o] = true;
            oracleList.push(o);
        }
        for (uint256 i = 0; i < devices_.length; i++) {
            address d = devices_[i].sensor;
            if (d == address(0)) revert ZeroAddress();
            if (!isOracle[d]) revert DeviceNotInPanel(d);
            if (deviceQx[d] != bytes32(0)) revert DuplicateDeviceKey(d);
            // (0,0) is not a point on P-256; OZ validates the curve equation.
            if (!P256.isValidPublicKey(devices_[i].qx, devices_[i].qy)) {
                revert InvalidDevicePublicKey(devices_[i].qx, devices_[i].qy);
            }
            deviceQx[d] = devices_[i].qx;
            deviceQy[d] = devices_[i].qy;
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

    /// @notice Sum of readings submitted by sensors that never breached — the
    ///         evidence that actually counts for release.
    function cleanReadings() public view returns (uint256 total) {
        for (uint256 i = 0; i < oracleList.length; i++) {
            Sensor storage s = sensors[oracleList[i]];
            if (!s.breached) total += s.readings;
        }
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

    /// @notice Sensor submits one device-signed reading in milli-degrees Celsius.
    ///         `sigR`/`sigS` must be a valid low-s ECDSA P-256 signature from THIS
    ///         sensor's registered device key over
    ///         `sha256(abi.encode(msg.sender, tempMilliC, deviceTimestamp, readingIndex))`
    ///         — the ATECC608B digest scheme. `readingIndex` is the sensor's own
    ///         0-based counter, making signatures non-replayable across readings.
    ///         Out-of-band readings flag THAT SENSOR as breached; the trip verdict
    ///         is decided by panel majority at `endTrip`. Every accepted reading
    ///         extends the (sensor-attributed) evidence hash chain.
    function recordTemperature(
        int256 tempMilliC,
        uint64 deviceTimestamp,
        bytes32 sigR,
        bytes32 sigS
    ) external onlyOracle inState(TripState.InProgress) {
        // clock-skew guard: the device clock must roughly agree with the chain
        uint64 now64 = uint64(block.timestamp);
        if (deviceTimestamp > now64 + DEVICE_TS_TOLERANCE
            || deviceTimestamp + DEVICE_TS_TOLERANCE < now64) {
            revert DeviceTimestampSkew(deviceTimestamp, now64);
        }

        Sensor storage s = sensors[msg.sender];
        bytes32 digest = sha256(abi.encode(msg.sender, tempMilliC, deviceTimestamp, s.readings));
        if (!P256.verify(digest, sigR, sigS, deviceQx[msg.sender], deviceQy[msg.sender])) {
            revert BadDeviceSignature(msg.sender);
        }

        bool safe = tempMilliC >= MIN_TEMP_MILLIC && tempMilliC <= MAX_TEMP_MILLIC;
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
    ///         panel majority is clean AND ≥ `minReadings` readings exist from
    ///         NON-breached sensors (compromised sensors cannot back the evidence);
    ///         otherwise the buyer is refunded. Settlement follows
    ///         checks-effects-interactions behind a reentrancy guard.
    function endTrip() external onlyOracle inState(TripState.InProgress) nonReentrant {
        if (!majorityBreached()) {
            uint256 clean = cleanReadings();
            if (clean < minReadings) revert InsufficientCleanReadings(clean, minReadings);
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
