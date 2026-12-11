// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/structs/Heap.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../interfaces/IsCUR.sol";
import "../interfaces/IveCURLock.sol";
import "../interfaces/ICURStaking.sol";
import "../interfaces/IRevenueRebatePool.sol";

/**
 * @title IncentiveGauge
 * @author CUR Protocol Team
 * @notice Incentive gauge contract for distributing inflation rewards
 * @dev Manages user weights and distributes CUR rewards based on locked positions
 *
 * Features:
 * - Users deposit sCUR to earn inflation rewards based on time-weighted shares.
 * - Weights are calculated using lock bonuses from veCURLock.
 * - Lock bonuses automatically expire at the original lock end time, even if users do not manually unlock their positions.
 * - Global Expiry Queue (Min-Heap): Tracks lock expirations and deferred weight changes chronologically to preserve historical accounting.
 * - Two-phase Settlement: Rewards are settled using the boosted weight up to the exact expiry time, then using the 1.0x weight afterward.
 * - Deferred Weight Changes: Withdrawals, early unlocks, and emergency withdrawals update historical accounting through queued events,
 *   preserving reward calculation correctness.
 * - Backlog Protection: Reward claims and operations requiring an up-to-date global state revert with `CheckpointRequired` while expired
 * - or deferred events remain pending.
 * - Incremental Checkpointing: Anyone can call `checkpoint()` to process queued events in batches without requiring a single transaction
 * - to process the entire backlog.
 * - Position Accounting: Separates real-time user balances from historically accounted position balances and weights.
 * - All core dependencies (`curToken`, `sCURToken`, `curStake`,`veLock`, `revenueRebatePool`) are immutable to reduce configuration and attack surfaces.
 */
contract IncentiveGauge is Pausable, Ownable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Heap for Heap.Uint256Heap;
    IERC20 public immutable curToken;
    IsCUR public immutable sCURToken;
    ICURStaking public immutable curStake;
    IveCURLock public immutable veLock;
    IRevenueRebatePool public immutable revenueRebatePool;

    address public guardian;

    uint256 public constant PRECISION = 1e18;

    uint256 public constant YEAR = 365 days;

    uint256 public constant ALLOCATION_Y1 = 15_000_000 * 1e18;
    uint256 public constant ALLOCATION_Y2 = 12_000_000 * 1e18;
    uint256 public constant ALLOCATION_Y3 = 8_000_000 * 1e18;
    uint256 public constant ALLOCATION_Y4 = 5_000_000 * 1e18;

    uint256 public constant MAX_EMISSION = 40_000_000 * 1e18;
    uint256 public constant MAX_EXPIRIES_PER_CALL = 50;
    uint256 public constant MAX_EXPIRIES_PER_USER_INTERACTION = 10;

    uint256 public startTime;
    uint256 public rewardPerToken;
    uint256 public lastUpdateTime;
    uint256 public totalWeight;
    uint256 public accumulatedIdleRewards;
    uint256 public totalEmitted;

    // ============================================
    // Structs
    // ============================================

    /**
     * @title UserInfo
     * @notice User-specific staking information
     */
    struct UserInfo {
        uint256 amount;
        uint256 weight;
        uint256 rewardPerTokenPaid;
        uint256 pendingRewards;
    }

    /**
     * @notice Discriminator for events pushed into the expiry heap.
     * @dev Each variant maps to a distinct `_process<Type>` handler in `_processExpiryEvent`:
     *      - LockExpiry lock matured; drop boosted weight back to 1.0x
     *      - WeightRemoval user withdrew; remove the recorded weight snapshot
     *      - EarlyUnlock user broke the lock early; zero the boost immediately
     *      - EmergencyRemoval user emergency-exited; remove weight at next checkpoint
     */
    enum ExpiryEventType {
        LockExpiry,
        WeightRemoval,
        EarlyUnlock,
        EmergencyRemoval
    }

    /**
     * @notice Per-position accounting. A user may own multiple positions over time
     *         (one active at a time; a new one is opened after the previous is closed).
     * @dev Accounting model:
     *      - `users[user].amount` = live principal, updated synchronously.
     *      - `accountedAmount`    = historical principal, updated when the corresponding
     *                               WeightRemoval / EarlyUnlock event is processed.
     *      - `users[user].weight` MUST equal `accountedWeight` at all times.
     *      - `accountedAmount >= users[user].amount` is an invariant; the gap equals
     *        the sum of pending deferred removals.
     *      Violation of the weight equality triggers `PositionWeightMismatch`.
     * @param accountedAmount sCUR principal tracked at position level (mirrors `userInfo.amount`).
     * @param accountedWeight Effective weight tracked at position level (mirrors `userInfo.weight`).
     * @param lockEndTime Timestamp at which the boost expires (`0` if never locked).
     * @param bonusFactor Multiplier applied to principal when computing weight (`1e18` = 1.0x).
     * @param lockVersion Monotonically increasing; invalidates stale `LockExpiry` events.
     * @param isBoostEnded `true` once the boosted weight has been dropped back to 1.0x.
     * @param isClosed `true` when the position has been fully withdrawn or emergency-removed.
     */
    struct PositionInfo {
        uint256 accountedAmount;
        uint256 accountedWeight;
        uint256 lockEndTime;
        uint256 bonusFactor;
        uint128 lockVersion;
        bool isBoostEnded;
        bool isClosed;
    }

    /**
     * @notice Payload for an event scheduled in the expiry priority queue
     * @dev The heap stores only the packed key `endTime | eventType | eventId`
     *      (see `_encodeHeapKey`); this struct is fetched from `expiryEvents[eventId]`
     *      on pop. `_processExpiryEvent` dispatches on `eventType` to a dedicated
     *      `_process<Type>` handler.
     * @param endTime Timestamp at which the event becomes processable
     * @param user The address whose position this event affects
     * @param positionId The position this event belongs to. Captured at creation time
     * @param eventType Discriminator selecting the `_process<Type>` handler
     * @param lockVersion Snapshot of `positionInfo.lockVersion` at creation time
     * @param amountToRemove Amount carried by this event; semantics depend on `eventType`:
     *        - LockExpiry:        unused (`0`); weight derived from `accountedAmount`.
     *        - WeightRemoval:     sCUR amount withdrawn; drives the new principal.
     *        - EarlyUnlock:       penalty applied; subtracted from `accountedAmount`.
     *        - EmergencyRemoval:  unused (`0`); the entire position is zeroed.
     */
    struct ExpiryEvent {
        uint256 endTime;
        address user;
        uint256 positionId;
        ExpiryEventType eventType;
        uint256 lockVersion;
        uint256 amountToRemove;
    }

    /// @notice Mapping of user addresses to their staking information
    mapping(address => UserInfo) public users;
    /// @notice Maps a user and position ID to its `PositionInfo`.
    mapping(address => mapping(uint256 => PositionInfo)) public positions;
    /// @notice Maps a user to the ID of their currently active position (`0` = none yet).
    mapping(address => uint256) public currentPositionId;

    /// @notice Min-Heap (priority queue) storing expiry events sorted by endTime
    Heap.Uint256Heap private expiryHeap;
    /// @notice Maps an event ID to its full event payload.
    mapping(uint256 => ExpiryEvent) private expiryEvents;
    /// @notice Monotonically increasing ID assigned to each pushed event.
    uint256 private nextExpiryEventId;

    // ============================================
    // Events
    // ============================================

    /// @notice Emitted when a user deposits sCUR
    event Deposit(address indexed user, uint256 amount);

    /// @notice Emitted when a user withdraws sCUR
    event Withdraw(address indexed user, uint256 amount);

    /// @notice Emitted when a user claims rewards
    event GetReward(address indexed user, uint256 reward);

    /// @notice Emitted when a lock is executed
    event LockExecuted(address indexed user);

    /// @notice Emitted when an unlock is executed
    event UnlockExecuted(address indexed user);

    /// @notice Emitted when an early unlock is executed (penalty applied)
    event EarlyUnlockExecuted(address indexed user, uint256 penalty, uint256 oldWeight, uint256 newWeight);

    /// @notice Emitted during emergency withdrawal
    event EmergencyWithdrawn(address indexed user, uint256 amount);

    /// @notice Emitted when rewards accumulate into `accumulatedIdleRewards` (i.e. no stakers).
    event IdleRewardsAccumulated(uint256 rewardAdded);

    /// @notice Emitted when accumulated idle rewards are flushed to RevenueRebatePool
    event IdleRewardsFlushed(uint256 amount);

    /// @notice Emitted when a user's pending rewards are confiscated due to early unlock
    event RewardsConfiscated(address indexed user, uint256 pendingReward);

    /// @notice Emitted when anyone processes expired events via `checkpoint`
    event Checkpointed(address indexed caller, uint256 processedSteps, uint256 remainingQueueLength);

    /// @notice Emitted when a position's `lockVersion` is incremented, invalidating any previously queued `LockExpiry` events for that position.
    event ExpiryEventInvalidated(address indexed user, uint256 newVersion);

    /// @notice Emitted when the guardian address is updated.
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);

    // ============================================
    // Errors
    // ============================================

    /// @notice Thrown when zero address is provided
    error ZeroAddress();

    /// @notice Thrown when caller is not authorized
    error Unauthorized();

    /// @notice Thrown when amount is zero
    error ZeroAmount();

    /// @notice Thrown when reward is zero
    error ZeroReward();

    /// @notice Thrown when amount exceeds available balance
    error InsufficientAmount();

    /// @notice Thrown when user has no assets to withdraw
    error NoAssets();

    /// @notice Thrown when a checkpoint is required to clear the expiry queue before proceeding
    error CheckpointRequired();

    /// @notice Thrown when the provided lock end time is invalid (e.g., in the past)
    error InvalidLockTime();

    /// @notice Thrown when UserInfo and PositionInfo accounting diverges
    error PositionWeightMismatch();

    /// @notice Thrown when a user attempts to deposit while their veLock position is active
    error DepositWhileLocked();

    /// @notice Thrown when a user attempts to withdraw while their veLock position is active
    error WithdrawWhileLocked();

    /// @notice Thrown when operating on a position that has already been closed
    error PositionClosed();

    /// @notice Thrown when the caller has no active position (currentPositionId == 0)
    error PositionNotFound();

    /// @notice Thrown when withdraw is called against a closed position
    error InvalidPosition();

    /// @notice Thrown when `checkpoint` is called with an out-of-range `maxSteps`.
    error InvalidCheckpointLimit();

    /// @notice Thrown when executeLock is called for a position that is already boosted.
    error LockAlreadyActive();

    /// @notice Thrown when executeEarlyUnlock is called after the boost has already ended.
    error BoostAlreadyEnded();

    // ============================================
    // modifiers
    // ============================================

    /**
     * @notice Restricts function access to the CURStaking contract only
     * @dev Reverts with Unauthorized if caller is not curStake
     */
    modifier onlyCurStake() {
        if (msg.sender != address(curStake)) revert Unauthorized();
        _;
    }

    /**
     * @notice Restricts function access to the veCURLock contract only
     * @dev Reverts with Unauthorized if caller is not veLock
     */
    modifier onlyVeLock() {
        if (msg.sender != address(veLock)) revert Unauthorized();
        _;
    }

    /**
     * @notice Restricts function access to either the Guardian or the contract Owner (Timelock).
     * @dev Used exclusively for emergency actions (like pausing), allowing the Guardian to bypass the Timelock delay.
     */
    modifier onlyGuardianOrOwner() {
        if (msg.sender != guardian && msg.sender != owner()) revert Unauthorized();
        _;
    }

    // ============================================
    // Constructor
    // ============================================

    /**
     * @notice Initializes the IncentiveGauge contract
     * @param _curToken Address of the CUR token
     * @param _sCURToken Address of the sCUR token
     * @param _curStake Address of the CURStaking contract
     * @param _veLock Address of the veCURLock contract
     * @param _revenueRebatePool Address of the RevenueRebatePool contract
     */
    constructor(address _curToken, address _sCURToken, address _curStake, address _veLock, address _revenueRebatePool)
        Ownable(msg.sender)
    {
        if (_curToken == address(0)) revert ZeroAddress();
        if (_sCURToken == address(0)) revert ZeroAddress();
        if (_curStake == address(0)) revert ZeroAddress();
        if (_veLock == address(0)) revert ZeroAddress();
        if (_revenueRebatePool == address(0)) revert ZeroAddress();

        curToken = IERC20(_curToken);
        sCURToken = IsCUR(_sCURToken);
        curStake = ICURStaking(_curStake);
        veLock = IveCURLock(_veLock);
        revenueRebatePool = IRevenueRebatePool(_revenueRebatePool);

        startTime = block.timestamp;
        lastUpdateTime = block.timestamp;
    }

    // ============================================
    // Core Functions
    // ============================================

    /**
     * @notice Deposits sCUR into the gauge
     * @dev Only callable by CURStaking contract
     * @param user User address
     * @param amount Amount of sCUR to deposit
     */
    function deposit(address user, uint256 amount) public onlyCurStake nonReentrant whenNotPaused {
        if (amount == 0) revert ZeroAmount();

        _updateReward(user, false);
        if (veLock.isLocked(user)) revert DepositWhileLocked();
        _flushIdleRewards();

        UserInfo storage userInfo = users[user];
        uint256 positionId = currentPositionId[user];

        if (positionId == 0 || positions[user][positionId].isClosed) {
            positionId++;
            currentPositionId[user] = positionId;

            PositionInfo storage newPos = positions[user][positionId];

            newPos.bonusFactor = PRECISION;
            newPos.isBoostEnded = true;
            newPos.isClosed = false;
            newPos.lockVersion = 1;
        }

        PositionInfo storage positionInfo = positions[user][positionId];

        if (userInfo.amount != positionInfo.accountedAmount || userInfo.weight != positionInfo.accountedWeight) {
            revert PositionWeightMismatch();
        }

        positionInfo.accountedAmount += amount;
        userInfo.amount += amount;

        userInfo.weight = userInfo.amount;

        positionInfo.accountedWeight = userInfo.weight;
        positionInfo.bonusFactor = PRECISION;
        totalWeight += amount;

        emit Deposit(user, amount);
    }

    /**
     * @notice Withdraws sCUR from the gauge
     * @dev Only callable by CURStaking contract
     * @param user User address
     * @param amount Amount of sCUR to withdraw
     */
    function withdraw(address user, uint256 amount) public onlyCurStake nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (veLock.isLocked(user)) revert WithdrawWhileLocked();

        _checkpointGlobal(MAX_EXPIRIES_PER_USER_INTERACTION);

        UserInfo storage userInfo = users[user];
        if (userInfo.amount < amount) revert InsufficientAmount();

        uint256 positionId = currentPositionId[user];
        PositionInfo storage positionInfo = positions[user][positionId];
        if (positionInfo.isClosed) revert InvalidPosition();

        _updateUserReward(user);
        userInfo.amount -= amount;
        _heapPush(
            ExpiryEvent({
                endTime: block.timestamp,
                user: user,
                positionId: positionId,
                eventType: ExpiryEventType.WeightRemoval,
                lockVersion: positionInfo.lockVersion,
                amountToRemove: amount
            })
        );

        IERC20(address(sCURToken)).safeTransfer(user, amount);

        emit Withdraw(user, amount);
    }

    /**
     * @notice Claims pending rewards for caller
     * @dev Updates reward, flushes idle rewards, transfers pending CUR
     */
    function getReward() public nonReentrant whenNotPaused {
        _updateReward(msg.sender, false);

        UserInfo storage userInfo = users[msg.sender];
        uint256 reward = userInfo.pendingRewards;

        if (reward == 0) revert ZeroReward();

        userInfo.pendingRewards = 0;
        curToken.safeTransfer(msg.sender, reward);
        emit GetReward(msg.sender, reward);
    }

    // ============================================
    // Lock Management Functions
    // ============================================

    /**
     * @notice Executes lock - updates user weight based on bonus
     * @dev Only callable by veCURLock contract
     * @param user User address
     */
    function executeLock(address user) public onlyVeLock nonReentrant whenNotPaused {
        _updateReward(user, false);

        UserInfo storage userInfo = users[user];
        uint256 positionId = currentPositionId[user];
        if (positionId == 0) revert PositionNotFound();

        PositionInfo storage positionInfo = positions[user][positionId];

        if (positionInfo.isClosed) revert PositionClosed();
        if (!positionInfo.isBoostEnded) revert LockAlreadyActive();
        if (userInfo.amount == 0) revert ZeroAmount();

        if (userInfo.amount != positionInfo.accountedAmount || userInfo.weight != positionInfo.accountedWeight) {
            revert PositionWeightMismatch();
        }

        uint256 endTime = veLock.getLockEndTime(user);
        if (endTime <= block.timestamp) revert InvalidLockTime();

        uint256 oldWeight = userInfo.weight;
        uint256 newBonus = veLock.getBonus(user);
        uint256 newWeight = (userInfo.amount * newBonus) / PRECISION;

        userInfo.weight = newWeight;
        positionInfo.accountedWeight = newWeight;
        positionInfo.lockEndTime = endTime;
        positionInfo.bonusFactor = newBonus;
        positionInfo.isBoostEnded = false;
        totalWeight = totalWeight - oldWeight + newWeight;

        positionInfo.lockVersion++;

        emit ExpiryEventInvalidated(user, positionInfo.lockVersion);

        _heapPush(
            ExpiryEvent({
                endTime: endTime,
                user: user,
                positionId: positionId,
                eventType: ExpiryEventType.LockExpiry,
                lockVersion: positionInfo.lockVersion,
                amountToRemove: 0
            })
        );

        emit LockExecuted(user);
    }

    /**
     * @notice Executes unlock — settles pending rewards only.
     * @dev Weight reduction is NOT performed here; it happens when the queued
     *      LockExpiry event is processed by `_processLockExpiry` after the lock
     *      endTime passes.
     * @param user User address
     */
    function executeUnlock(address user) public onlyVeLock nonReentrant {
        _updateReward(user, true);

        emit UnlockExecuted(user);
    }

    /**
     * @notice Executes early unlock — applies penalty to live principal and queues
     *         a deferred weight reduction.
     * @dev Only callable by veCURLock contract
     * @param user User address
     * @param penalty Penalty amount to burn
     */
    function executeEarlyUnlock(address user, uint256 penalty) public onlyVeLock nonReentrant {
        UserInfo storage userInfo = users[user];
        uint256 positionId = currentPositionId[user];
        if (positionId == 0) revert InvalidPosition();
        PositionInfo storage positionInfo = positions[user][positionId];

        if (positionInfo.isClosed) revert PositionClosed();
        if (positionInfo.isBoostEnded) revert BoostAlreadyEnded();

        _updateUserReward(user);

        uint256 curAmount = 0;
        if (penalty > 0) {
            if (userInfo.amount < penalty) revert InsufficientAmount();
            userInfo.amount -= penalty;
            curAmount = sCURToken.burnGaugePenalty(penalty);
        }

        uint256 oldWeight = positionInfo.accountedWeight;
        uint256 newWeight = positionInfo.accountedAmount - penalty;

        positionInfo.lockVersion++;

        emit ExpiryEventInvalidated(user, positionInfo.lockVersion);

        if (curAmount > 0) {
            curStake.executePenalty(user, curAmount);
        }

        _heapPush(
            ExpiryEvent({
                endTime: block.timestamp,
                user: user,
                positionId: positionId,
                eventType: ExpiryEventType.EarlyUnlock,
                lockVersion: positionInfo.lockVersion,
                amountToRemove: penalty
            })
        );

        emit EarlyUnlockExecuted(user, penalty, oldWeight, newWeight);
    }

    // ============================================
    // Emergency Functions
    // ============================================

    /**
     * @notice Emergency withdrawal
     * @dev User forfeits all pending rewards and receives their sCUR immediately.
     *      Weight removal is deferred to the checkpoint queue to preserve math correctness.
     * @param user User address to withdraw for
     */
    function gaugeEmergencyWithdraw(address user) public onlyCurStake nonReentrant {
        UserInfo storage userInfo = users[user];
        uint256 amount = userInfo.amount;

        if (amount == 0) revert NoAssets();

        _updateReward(user, true);

        uint256 positionId = currentPositionId[user];
        PositionInfo storage positionInfo = positions[user][positionId];

        uint256 pending = userInfo.pendingRewards;
        if (pending > 0) {
            userInfo.pendingRewards = 0;
            curToken.safeTransfer(address(revenueRebatePool), pending);
            emit RewardsConfiscated(user, pending);
        }

        userInfo.amount = 0;

        _heapPush(
            ExpiryEvent({
                endTime: block.timestamp,
                user: user,
                positionId: positionId,
                eventType: ExpiryEventType.EmergencyRemoval,
                lockVersion: positionInfo.lockVersion,
                amountToRemove: 0
            })
        );

        IERC20(address(sCURToken)).safeTransfer(user, amount);

        emit EmergencyWithdrawn(user, amount);
    }

    // ============================================
    // Internal Functions
    // ============================================

    /**
     * @notice Gets the current emission rate based on elapsed time
     * @dev Rate decreases over 4 years according to schedule
     * @return Current emission rate (CUR per second)
     */
    function _getCurrentEmissionRate() internal view returns (uint256) {
        if (block.timestamp <= startTime) return ALLOCATION_Y1 / YEAR;
        uint256 elapsed = block.timestamp - startTime;
        if (elapsed < YEAR) return ALLOCATION_Y1 / YEAR;
        if (elapsed < 2 * YEAR) return ALLOCATION_Y2 / YEAR;
        if (elapsed < 3 * YEAR) return ALLOCATION_Y3 / YEAR;
        if (elapsed < 4 * YEAR) return ALLOCATION_Y4 / YEAR;
        return 0;
    }

    /**
     * @notice Calculates the emission rewards for the elapsed time
     * @dev Uses current emission rate multiplied by time delta
     * @return rewardAdded Amount of CUR emitted since last update
     */
    function _calculateEmissionBetween(uint256 fromTime, uint256 toTime) internal view returns (uint256 rewardAdded) {
        if (toTime <= fromTime || toTime <= startTime) {
            return 0;
        }

        uint256 from = fromTime > startTime ? fromTime : startTime;
        uint256 elapsedStart = from - startTime;
        uint256 elapsedEnd = toTime - startTime;

        uint256[5] memory boundaries = [uint256(0), YEAR, YEAR * 2, YEAR * 3, YEAR * 4];
        uint256[4] memory allocations = [ALLOCATION_Y1, ALLOCATION_Y2, ALLOCATION_Y3, ALLOCATION_Y4];

        for (uint256 i = 0; i < 4; i++) {
            uint256 yearStart = boundaries[i];
            uint256 yearEnd = boundaries[i + 1];

            if (elapsedEnd <= yearStart) break;

            uint256 overlapStart = elapsedStart > yearStart ? elapsedStart : yearStart;
            uint256 overlapEnd = elapsedEnd < yearEnd ? elapsedEnd : yearEnd;

            if (overlapStart >= overlapEnd) continue;

            uint256 emissionAtStart = allocations[i] * (overlapStart - yearStart) / YEAR;
            uint256 emissionAtEnd = allocations[i] * (overlapEnd - yearStart) / YEAR;
            rewardAdded += emissionAtEnd - emissionAtStart;
        }
    }

    /**
     * @notice Advances the global emission and reward index up to the target time
     * @dev Enforces the MAX_EMISSION cap and handles idle rewards
     * @param targetTime Target timestamp to advance to
     */
    function _updateGlobalReward(uint256 targetTime) internal {
        if (targetTime <= lastUpdateTime) return;
        uint256 rewardAdded = _calculateEmissionBetween(lastUpdateTime, targetTime);

        if (totalEmitted >= MAX_EMISSION) {
            rewardAdded = 0;
        } else {
            uint256 remainingBudget = MAX_EMISSION - totalEmitted;
            if (rewardAdded > remainingBudget) {
                rewardAdded = remainingBudget;
            }
        }

        totalEmitted += rewardAdded;

        if (rewardAdded > 0) {
            if (totalWeight > 0) {
                rewardPerToken += (rewardAdded * PRECISION) / totalWeight;
            } else {
                accumulatedIdleRewards += rewardAdded;
                emit IdleRewardsAccumulated(rewardAdded);
            }
        }

        lastUpdateTime = targetTime;
    }

    /**
     * @notice Processes the global expiry queue in chronological order.
     * @dev Limits the number of processed events per call to avoid gas exhaustion.
     *      - Normal expiry: settles rewards and drops weight to 1.0x.
     *      - Emergency expiry: removes the recorded weight snapshot.
     * @param maxSteps Maximum number of events to process
     */
    function _checkpointGlobal(uint256 maxSteps) internal returns (uint256 step) {
        if (maxSteps == 0 || maxSteps > MAX_EXPIRIES_PER_CALL) revert InvalidCheckpointLimit();

        uint256 timeNow = block.timestamp;

        while (expiryHeap.length() > 0 && step < maxSteps) {
            uint256 key = expiryHeap.peek();
            (uint256 eventTime,,) = _decodeHeapKey(key);

            if (eventTime > timeNow) break;
            step++;
            ExpiryEvent memory eventData = _heapPop();
            _updateGlobalReward(eventData.endTime);
            _processExpiryEvent(eventData);
        }

        if (expiryHeap.length() > 0) {
            (uint256 minEventTime,,) = _decodeHeapKey(expiryHeap.peek());
            if (minEventTime <= timeNow) return step;
        }

        _updateGlobalReward(timeNow);
        return step;
    }

    /**
     * @notice Ensures the global expiry queue is fully processed, then settles the user's pending rewards
     * @dev  Calls _checkpointGlobal() first; reverts with CheckpointRequired() if backlog remains.
     * @param user User address
     */
    function _updateReward(address user, bool isExitingPrincipal) internal {
        _checkpointGlobal(MAX_EXPIRIES_PER_USER_INTERACTION);
        if (!isExitingPrincipal && _hasPendingEvent()) revert CheckpointRequired();

        if (user != address(0)) {
            _updateUserReward(user);
        }
    }

    /**
     * @notice Settles user's pending rewards using the current global reward index
     * @dev Does NOT recalculate weight (that's _updateWeight's job)
     * @param user User address
     */
    function _updateUserReward(address user) internal {
        UserInfo storage userInfo = users[user];

        uint256 rewardDelta = rewardPerToken - userInfo.rewardPerTokenPaid;
        if (rewardDelta > 0 && userInfo.weight > 0) {
            uint256 pending = (userInfo.weight * rewardDelta) / PRECISION;
            userInfo.pendingRewards += pending;
        }

        userInfo.rewardPerTokenPaid = rewardPerToken;
    }

    /**
     * @notice Calculates the theoretical rewardPerToken at the current block.timestamp without state changes
     * @return The current rewardPerToken value
     */
    function _getCurrentRewardPerToken() internal view returns (uint256) {
        uint256 timeNow = block.timestamp;

        if (timeNow <= lastUpdateTime) {
            return rewardPerToken;
        }
        uint256 rewardAdded = _calculateEmissionBetween(lastUpdateTime, timeNow);

        if (totalEmitted >= MAX_EMISSION) {
            rewardAdded = 0;
        } else {
            uint256 remainingBudget = MAX_EMISSION - totalEmitted;
            if (rewardAdded > remainingBudget) {
                rewardAdded = remainingBudget;
            }
        }

        if (totalWeight == 0 || rewardAdded == 0) {
            return rewardPerToken;
        }

        return rewardPerToken + (rewardAdded * PRECISION) / totalWeight;
    }

    /**
     * @notice Manually flushes accumulated idle rewards to RevenueRebatePool
     * @dev Anyone can call. Protected by nonReentrant for external callers.
     */
    function flushIdleRewards() public nonReentrant whenNotPaused {
        _flushIdleRewards();
    }

    /**
     * @notice Internal logic to flush idle rewards to the revenue rebate pool
     * @dev Must be called within a nonReentrant context (deposit / withdraw / getReward / flushIdleRewards).
     *      Emits IdleRewardsFlushed when rewards are actually flushed.
     */
    function _flushIdleRewards() internal {
        uint256 amount = accumulatedIdleRewards;
        if (amount == 0) return;
        if (address(revenueRebatePool) == address(0)) revert ZeroAddress();

        accumulatedIdleRewards = 0;
        revenueRebatePool.recordUnallocatedEmission(amount);

        curToken.safeTransfer(address(revenueRebatePool), amount);
        emit IdleRewardsFlushed(amount);
    }

    /**
     * @notice Dispatches an expiry event to its type-specific handler.
     * @dev Called only from `_checkpointGlobal` after popping from the min-heap.
     *      The event's `endTime` has already been validated as `<= block.timestamp`.
     * @param eventData The popped event payload (heap only stores the packed key).
     */
    function _processExpiryEvent(ExpiryEvent memory eventData) internal {
        if (eventData.eventType == ExpiryEventType.LockExpiry) {
            _processLockExpiry(eventData);
        } else if (eventData.eventType == ExpiryEventType.WeightRemoval) {
            _processWeightRemoval(eventData);
        } else if (eventData.eventType == ExpiryEventType.EarlyUnlock) {
            _processEarlyUnlock(eventData);
        } else if (eventData.eventType == ExpiryEventType.EmergencyRemoval) {
            _processEmergencyRemoval(eventData);
        }
    }

    /**
     * @notice Processes a maturing lock: drops the boosted weight back to 1.0x.
     * @dev Idempotent. Early-returns in three cases:
     *      - position already closed (fully withdrawn / emergency-removed);
     *      - stale event: `lockVersion` mismatch means a newer lock superseded it;
     *      - boost already ended (a duplicate LockExpiry was queued).
     *      Asserts `userInfo.weight == positionInfo.accountedWeight` before mutating —
     *      a mismatch here means UserInfo and PositionInfo diverged, which is a bug.
     * @param eventData The LockExpiry event payload.
     */
    function _processLockExpiry(ExpiryEvent memory eventData) internal {
        PositionInfo storage positionInfo = positions[eventData.user][eventData.positionId];
        if (positionInfo.isClosed) return;
        if (eventData.lockVersion != positionInfo.lockVersion) return;
        if (positionInfo.isBoostEnded) return;

        UserInfo storage userInfo = users[eventData.user];
        uint256 oldWeight = positionInfo.accountedWeight;
        uint256 newWeight = positionInfo.accountedAmount;

        if (userInfo.weight != oldWeight) revert PositionWeightMismatch();

        _updateUserReward(eventData.user);

        positionInfo.accountedWeight = newWeight;
        positionInfo.isBoostEnded = true;
        positionInfo.bonusFactor = PRECISION;

        userInfo.weight = newWeight;
        totalWeight = totalWeight - oldWeight + newWeight;
    }

    /**
     * @notice Processes a deferred weight removal queued by `withdraw`.
     * @dev The principal (`userInfo.amount`) was already decremented at withdraw time;
     *      only the weight snapshot is removed here. Weight to remove is computed as
     *      `oldWeight - newWeight`, where `newWeight` is derived from the post-removal
     *      principal:
     *      - boost active: `newWeight = newAmount * bonusFactor / PRECISION`;
     *      - boost ended: `newWeight = newAmount` (1.0x).
     *      Using the difference avoids cumulative rounding drift across multiple
     *      partial withdrawals. Closes the position once `accountedAmount` reaches zero.
     * @param eventData The WeightRemoval event payload (`amountToRemove` = sCUR withdrawn).
     */
    function _processWeightRemoval(ExpiryEvent memory eventData) internal {
        PositionInfo storage positionInfo = positions[eventData.user][eventData.positionId];
        if (positionInfo.isClosed) return;

        UserInfo storage userInfo = users[eventData.user];

        uint256 oldAmount = positionInfo.accountedAmount;
        uint256 oldWeight = positionInfo.accountedWeight;
        uint256 amountToRemove = eventData.amountToRemove;

        if (amountToRemove > oldAmount) revert InsufficientAmount();
        if (userInfo.weight != oldWeight) revert PositionWeightMismatch();

        _updateUserReward(eventData.user);

        uint256 newAmount = oldAmount - amountToRemove;
        uint256 newWeight;

        if (positionInfo.isBoostEnded) {
            newWeight = newAmount;
        } else {
            newWeight = (newAmount * positionInfo.bonusFactor) / PRECISION;
        }

        uint256 weightToRemove = oldWeight - newWeight;

        positionInfo.accountedAmount = newAmount;
        positionInfo.accountedWeight = newWeight;

        userInfo.weight = newWeight;
        totalWeight -= weightToRemove;

        if (newAmount == 0) {
            positionInfo.isClosed = true;
        }
    }

    /**
     * @notice Processes an early-unlock event queued by `executeEarlyUnlock`.
     * @dev `executeEarlyUnlock` only decremented `userInfo.amount` (live principal)
     *      and bumped `lockVersion`; it did NOT touch `accountedAmount`,
     *      `accountedWeight`, `isBoostEnded`, or `totalWeight`. This handler
     *      performs the historical mutation:
     *      1. settle rewards using the pre-unlock boosted weight,
     *      2. subtract `penalty` (carried in `amountToRemove`) from `accountedAmount`,
     *      3. drop weight to 1.0x (`newWeight = accountedAmount`),
     *      4. confiscate all pending rewards.
     *      Idempotent via `isBoostEnded`.
     * @param eventData The EarlyUnlock event payload.
     */
    function _processEarlyUnlock(ExpiryEvent memory eventData) internal {
        PositionInfo storage positionInfo = positions[eventData.user][eventData.positionId];
        if (positionInfo.isClosed) return;
        if (eventData.lockVersion != positionInfo.lockVersion) return;
        if (positionInfo.isBoostEnded) return;
        UserInfo storage userInfo = users[eventData.user];

        uint256 oldWeight = positionInfo.accountedWeight;
        if (userInfo.weight != oldWeight) revert PositionWeightMismatch();

        _updateUserReward(eventData.user);

        uint256 penalty = eventData.amountToRemove;
        if (penalty > positionInfo.accountedAmount) revert InsufficientAmount();
        positionInfo.accountedAmount -= penalty;

        uint256 newWeight = positionInfo.accountedAmount;

        positionInfo.accountedWeight = newWeight;
        positionInfo.isBoostEnded = true;
        userInfo.weight = newWeight;
        totalWeight = totalWeight - oldWeight + newWeight;

        uint256 pending = userInfo.pendingRewards;
        if (pending > 0) {
            userInfo.pendingRewards = 0;
            curToken.safeTransfer(address(revenueRebatePool), pending);
            emit RewardsConfiscated(eventData.user, pending);
        }
    }

    /**
     * @notice Processes an emergency-removal event queued by `gaugeEmergencyWithdraw`.
     * @dev `gaugeEmergencyWithdraw` synchronously zeroes `userInfo.amount` but
     *      deliberately leaves `userInfo.weight` untouched — `weight` represents
     *      historical accounting and must stay consistent with `accountedWeight`
     *      until this handler runs. Here we:
     *      1. settle rewards accrued between exit and this checkpoint,
     *      2. confiscate the freshly settled rewards to the revenue pool,
     *      3. drop `totalWeight` by the historical weight,
     *      4. zero `userInfo.weight` and close the position.
     *      No `lockVersion` check: an emergency exit is terminal, so any position
     *      state under `eventData.positionId` belongs to this exit.
     * @param eventData The EmergencyRemoval event payload.
     */
    function _processEmergencyRemoval(ExpiryEvent memory eventData) internal {
        PositionInfo storage positionInfo = positions[eventData.user][eventData.positionId];

        if (positionInfo.isClosed) return;
        UserInfo storage userInfo = users[eventData.user];

        uint256 oldWeight = positionInfo.accountedWeight;

        _updateUserReward(eventData.user);

        uint256 pending = userInfo.pendingRewards;
        if (pending > 0) {
            userInfo.pendingRewards = 0;
            curToken.safeTransfer(address(revenueRebatePool), pending);
            emit RewardsConfiscated(eventData.user, pending);
        }

        if (userInfo.weight != oldWeight) revert PositionWeightMismatch();

        totalWeight -= oldWeight;
        userInfo.weight = 0;

        positionInfo.accountedAmount = 0;
        positionInfo.accountedWeight = 0;
        positionInfo.isClosed = true;
    }

    /**
     * @dev Checks if the earliest event in the heap has already expired.
     * @dev Peek only — does not mutate state. Used by `_updateReward` to decide whether
     *      to revert with `CheckpointRequired`, and by `getPendingReward` to return a
     *      conservative estimate while a backlog exists.
     * @return True if there is a pending expired event, false otherwise.
     */
    function _hasPendingEvent() internal view returns (bool) {
        if (expiryHeap.length() == 0) return false;
        (uint256 nextEventTime,,) = _decodeHeapKey(expiryHeap.peek());
        return nextEventTime <= block.timestamp;
    }

    // ============================================
    // Min-heap key encoding / decoding
    // ============================================
    /**
     * @notice Packs an expiry event into a single `uint256` heap key.
     * @dev Layout (MSB → LSB): `endTime(64) | eventType(8) | eventId(184)`.
     *      Because `endTime` occupies the highest bits, unsigned integer comparison
     *      on the packed key orders events chronologically — that is the property the
     *      min-heap relies on. Ties on `endTime` are broken by `eventType`, then `eventId`.
     * @param endTime Timestamp when the event becomes processable (must fit in uint64).
     * @param eventType Discriminator selecting the `_process<Type>` handler.
     * @param eventId Monotonic ID used to look up the payload and to break ties.
     * @return key The packed heap key.
     */
    function _encodeHeapKey(uint256 endTime, ExpiryEventType eventType, uint256 eventId)
        internal
        pure
        returns (uint256)
    {
        require(endTime <= type(uint64).max, "Timestamp overflow");
        require(eventId > 0 && eventId <= type(uint184).max, "Event ID overflow");
        return (endTime << 192) | (uint256(eventType) << 184) | eventId;
    }

    /**
     * @notice Unpacks a heap key back into its components.
     * @dev Inverse of `_encodeHeapKey`. `eventType` is narrowed to uint8 before casting
     *      to the enum; values are always in range because `_encodeHeapKey` produced them.
     * @param key The packed heap key.
     * @return endTime The event's processable timestamp.
     * @return eventType The event discriminator.
     * @return eventId The monotonic ID used to look up `expiryEvents[eventId]`.
     */
    function _decodeHeapKey(uint256 key)
        internal
        pure
        returns (uint256 endTime, ExpiryEventType eventType, uint256 eventId)
    {
        endTime = key >> 192;
        eventType = ExpiryEventType(uint8(key >> 184));
        eventId = uint184(key);
    }

    /**
     * @notice Inserts a new expiry event into the min-heap.
     * @dev Allocates a fresh `eventId`, stores the payload in `expiryEvents` (heap holds
     *      only the packed key), then inserts the key. Must only be called from
     *      state-mutating paths — each call consumes one `nextExpiryEventId`.
     * @param eventData The expiry event to insert.
     */
    function _heapPush(ExpiryEvent memory eventData) internal {
        uint256 eventId = ++nextExpiryEventId;
        expiryEvents[eventId] = eventData;
        uint256 key = _encodeHeapKey(eventData.endTime, eventData.eventType, eventId);
        expiryHeap.insert(key);
    }

    /**
     * @notice Pops and returns the earliest expiry event from the min-heap.
     * @dev Reads the payload via `eventId`, then deletes the `expiryEvents` entry to
     *      reclaim storage. Caller is responsible for validating that the event is
     *      actually due (`endTime <= block.timestamp`) before calling `_processExpiryEvent`.
     * @return eventData The earliest expiry event payload.
     */
    function _heapPop() internal returns (ExpiryEvent memory eventData) {
        uint256 key = expiryHeap.pop();
        (,, uint256 eventId) = _decodeHeapKey(key);
        eventData = expiryEvents[eventId];
        delete expiryEvents[eventId];
    }

    // ============================================
    // View Functions
    // ============================================

    /**
     * @notice Calculates pending reward for a user
     * @dev If there is a backlog in the expiry queue, returns only the settled pending rewards
     *      to avoid front-end crashes and inaccurate estimations.
     * @param user User address
     * @return Total pending reward amount
     */
    function getPendingReward(address user) public view returns (uint256) {
        UserInfo storage userInfo = users[user];
        if (_hasPendingEvent()) {
            return userInfo.pendingRewards;
        }

        uint256 currentRewardPerToken = _getCurrentRewardPerToken();
        if (currentRewardPerToken <= userInfo.rewardPerTokenPaid) {
            return userInfo.pendingRewards;
        }

        uint256 rewardDelta = currentRewardPerToken - userInfo.rewardPerTokenPaid;
        uint256 pending = (userInfo.weight * rewardDelta) / PRECISION;

        return userInfo.pendingRewards + pending;
    }

    /**
     * @notice Returns the remaining CUR reward balance held by the gauge.
     * @dev Represents the amount of CUR available for reward distribution.
     * @return Remaining CUR reward amount.
     */
    function getRemainingRewards() public view returns (uint256) {
        return curToken.balanceOf(address(this));
    }

    /**
     * @notice Returns the current CUR emission rate.
     * @dev Calculates the current reward emission speed based on the protocol schedule.
     * @return Current emission rate.
     */
    function getCurrentEmissionRate() public view returns (uint256) {
        return _getCurrentEmissionRate();
    }

    /**
     * @notice Gets the amount of sCUR a user has deposited in the gauge
     * @param user User address
     * @return Amount of sCUR deposited
     */
    function getUserAmount(address user) public view returns (uint256) {
        return users[user].amount;
    }

    /**
     * @notice Gets the current status of the expiry queue.
     * @return queueLength The number of events currently in the queue.
     * @return nextExpiryTime The endTime of the earliest event in the queue (0 if empty).
     * @return hasPendingExpiry True if the earliest event has already expired and requires processing.
     */
    function getExpiryQueueStatus()
        external
        view
        returns (uint256 queueLength, uint256 nextExpiryTime, bool hasPendingExpiry)
    {
        queueLength = expiryHeap.length();

        if (queueLength > 0) {
            nextExpiryTime = expiryHeap.peek() >> 192;
        }
        hasPendingExpiry = _hasPendingEvent();
    }

    /**
     * @notice Permissionless function to process expired events in the queue.
     * @dev Anyone can call this to help clear the backlog and keep the global weight accurate.
     * @param maxSteps The maximum number of events to process in this call (bounded to prevent gas exhaustion).
     */
    function checkpoint(uint256 maxSteps) external nonReentrant returns (uint256 processedSteps) {
        processedSteps = _checkpointGlobal(maxSteps);
        emit Checkpointed(msg.sender, processedSteps, expiryHeap.length());
    }

    // ============================================
    // Configuration
    // ============================================

    /**
     * @notice Updates the Guardian address.
     * @dev Only callable by the Owner (Timelock).
     *      The Guardian is intended to be a highly responsive security multisig with the sole ability to pause the contract.
     * @param _guardian The new Guardian address.
     */
    function setGuardian(address _guardian) external onlyOwner {
        address oldGuardian = guardian;
        guardian = _guardian;
        emit GuardianUpdated(oldGuardian, _guardian);
    }

    // ============================================
    // Admin Functions
    // ============================================

    /**
     * @notice Pauses the contract in case of an emergency.
     * @dev Can be called instantly by the Guardian (multisig) or the Owner (Timelock).
     *      This acts as a fast circuit breaker to halt deposits and normal operations.
     */
    function pause() public onlyGuardianOrOwner {
        _pause();
    }

    /**
     * @notice Unpauses the contract
     * @dev Only callable by owner
     */
    function unpause() public onlyOwner {
        _unpause();
    }
}
