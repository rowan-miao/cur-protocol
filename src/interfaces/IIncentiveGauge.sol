// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 * @title IIncentiveGauge
 * @dev Interface for IncentiveGauge;
 */
interface IIncentiveGauge {
    function deposit(address user, uint256 amount) external;
    function withdraw(address user, uint256 amount) external;
    function getReward() external;
    function executeLock(address user) external;
    function executeUnlock(address user) external;
    function executeEarlyUnlock(address user, uint256 penalty) external;
    function gaugeEmergencyWithdraw(address user) external;
    function getPendingReward(address user) external view returns (uint256);
    function getRemainingRewards() external view returns (uint256);
    function getCurrentEmissionRate() external view returns (uint256);
    function getUserAmount(address user) external view returns (uint256);
    function getExpiryQueueStatus()
        external
        view
        returns (uint256 queueLength, uint256 nextExpiryTime, bool hasPendingExpiry);
    function checkpoint(uint256 maxSteps) external;
    function flushIdleRewards() external;
    function paused() external view returns (bool);

    event Deposit(address indexed user, uint256 amount);
    event Withdraw(address indexed user);
    event GetReward(address indexed user, uint256 reward);
    event LockExecuted(address indexed user);
    event UnlockExecuted(address indexed user);
    event EarlyUnlockExecuted(address indexed user, uint256 penalty, uint256 oldWeight, uint256 newWeight);
    event EmergencyWithdrawn(address indexed user, uint256 amount);
    event IdleRewardsAccumulated(uint256 rewardAdded);
    event ExpiryEventInvalidated(address indexed user, uint256 newVersion);
    event IdleRewardsFlushed(uint256 amount);
    event RewardsConfiscated(address indexed user, uint256 pendingReward);
    event Checkpointed(address indexed caller, uint256 processedSteps, uint256 remainingQueueLength);
}
