// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import "../src/core/CURToken.sol";
import "../src/core/sCUR.sol";
import "../src/modules/IncentiveGauge.sol";

contract MockCURStaking {
    address public lastUser;
    uint256 public lastPenalty;
    uint256 public callCount;

    function executePenalty(address user, uint256 penalty) external {
        lastUser = user;
        lastPenalty = penalty;
        callCount++;
    }
}

contract MockveCURLock {
    IncentiveGauge public gauge;
    mapping(address => uint256) public bonus;
    mapping(address => uint256) public endTime;
    mapping(address => bool) private _locked;

    function setGauge(address _gauge) external {
        gauge = IncentiveGauge(_gauge);
    }

    function setBonus(address user, uint256 _bonus) external {
        bonus[user] = _bonus;
    }

    function setLockEndTime(address user, uint256 _endTime) external {
        endTime[user] = _endTime;
    }

    function getLockEndTime(address user) external view returns (uint256) {
        return endTime[user];
    }

    function getBonus(address user) external view returns (uint256) {
        if (bonus[user] == 0) return 1e18;
        return bonus[user];
    }

    function isLocked(address user) external view returns (bool) {
        return _locked[user];
    }

    function lock(address user) external {
        _locked[user] = true;
        gauge.executeLock(user);
    }

    function unlock(address user) external {
        bonus[user] = 1e18;
        _locked[user] = false;
        gauge.executeUnlock(user);
    }

    function earlyUnlock(address user, uint256 penalty) external {
        bonus[user] = 1e18;
        _locked[user] = false;
        gauge.executeEarlyUnlock(user, penalty);
    }
}

contract MockRevenueRebatePool {
    uint256 public recordedEmission;

    function recordUnallocatedEmission(uint256 amount) external {
        recordedEmission += amount;
    }
}

contract IncentiveGaugeTest is Test {
    CURToken public curToken;
    sCUR public sCURToken;
    IncentiveGauge public gauge;
    MockCURStaking public mockCurStake;
    MockveCURLock public veLock;
    MockRevenueRebatePool public revenuePool;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    uint256 public constant PRECISION = 1e18;
    uint256 public constant YEAR = 365 days;

    uint256 public constant ALLOCATION_Y1 = 15_000_000 * 1e18;
    uint256 public constant ALLOCATION_Y2 = 12_000_000 * 1e18;
    uint256 public constant ALLOCATION_Y3 = 8_000_000 * 1e18;
    uint256 public constant ALLOCATION_Y4 = 5_000_000 * 1e18;

    uint256 public constant INITIAL_REWARDS = 1_000_000 * 1e18;

    event Deposit(address indexed user, uint256 amount);
    event Withdraw(address indexed user, uint256 amount);
    event GetReward(address indexed user, uint256 reward);
    event LockExecuted(address indexed user);
    event UnlockExecuted(address indexed user);
    event EarlyUnlockExecuted(address indexed user, uint256 penalty, uint256 oldWeight, uint256 newWeight);
    event EmergencyWithdrawn(address indexed user, uint256 amount);
    event RewardsCleared(address indexed user, uint256 amount);
    event IdleRewardsFlushed(uint256 amount);
    event ExpiryEventInvalidated(address indexed user, uint256 newVersion);
    event RewardsConfiscated(address indexed user, uint256 pendingReward);
    event Checkpointed(address indexed caller, uint256 processedSteps, uint256 remainingQueueLength);

    // ============================================
    // Setup
    // ============================================
    function setUp() public {
        vm.startPrank(owner);
        curToken = new CURToken();
        sCURToken = new sCUR(address(curToken), address(0));
        mockCurStake = new MockCURStaking();
        veLock = new MockveCURLock();
        revenuePool = new MockRevenueRebatePool();

        gauge = new IncentiveGauge(
            address(curToken), address(sCURToken), address(mockCurStake), address(veLock), address(revenuePool)
        );

        sCURToken.addMinter(owner);
        veLock.setGauge(address(gauge));
        sCURToken.setIncentiveGauge(address(gauge));

        curToken.transfer(address(gauge), 10_000_000 * 1e18);

        curToken.transfer(alice, 100_000 * 1e18);
        curToken.transfer(bob, 100_000 * 1e18);
        curToken.transfer(charlie, 100_000 * 1e18);

        vm.stopPrank();

        vm.prank(alice);
        curToken.approve(address(revenuePool), type(uint256).max);
        vm.prank(bob);
        curToken.approve(address(revenuePool), type(uint256).max);
        vm.prank(charlie);
        curToken.approve(address(revenuePool), type(uint256).max);

        vm.startPrank(owner);
        veLock.setBonus(alice, 1e18);
        veLock.setBonus(bob, 1e18);
        veLock.setBonus(charlie, 1e18);
        vm.stopPrank();
    }

    // ============================================
    // Constructor Tests
    // ============================================
    function test_Constructor_SetsCorrectState() public view {
        assertEq(address(gauge.curToken()), address(curToken));
        assertEq(address(gauge.sCURToken()), address(sCURToken));
        assertEq(address(gauge.curStake()), address(mockCurStake));
        assertEq(address(gauge.veLock()), address(veLock));
        assertEq(address(gauge.revenueRebatePool()), address(revenuePool));
        assertEq(gauge.totalWeight(), 0);
        assertEq(gauge.rewardPerToken(), 0);
        assertEq(gauge.accumulatedIdleRewards(), 0);
    }

    function test_Constructor_RevertsWhenCurTokenZero() public {
        vm.prank(owner);
        vm.expectRevert(IncentiveGauge.ZeroAddress.selector);
        new IncentiveGauge(address(0), address(sCURToken), address(mockCurStake), address(veLock), address(revenuePool));
    }

    function test_Constructor_RevertsWhenSCURTokenZero() public {
        vm.prank(owner);
        vm.expectRevert(IncentiveGauge.ZeroAddress.selector);
        new IncentiveGauge(address(curToken), address(0), address(mockCurStake), address(veLock), address(revenuePool));
    }

    function test_Constructor_RevertsWhenCURStakingZero() public {
        vm.prank(owner);
        vm.expectRevert(IncentiveGauge.ZeroAddress.selector);
        new IncentiveGauge(
            address(curToken), address(sCURToken), address(0), address(mockCurStake), address(revenuePool)
        );
    }

    function test_Constructor_RevertsWhenVeCURLockZero() public {
        vm.prank(owner);
        vm.expectRevert(IncentiveGauge.ZeroAddress.selector);
        new IncentiveGauge(
            address(curToken), address(sCURToken), address(mockCurStake), address(0), address(revenuePool)
        );
    }

    function test_Constructor_RevertsWhenRevenuePoolZero() public {
        vm.prank(owner);
        vm.expectRevert(IncentiveGauge.ZeroAddress.selector);
        new IncentiveGauge(address(curToken), address(sCURToken), address(mockCurStake), address(veLock), address(0));
    }

    // ============================================
    // Deposit Tests
    // ============================================

    function test_Deposit_Success() public {
        uint256 amount = 5000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        assertEq(gauge.totalWeight(), amount);

        (uint256 userAmount, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userAmount, amount);
        assertEq(userWeight, amount);
    }

    function test_Deposit_Event() public {
        vm.prank(owner);
        sCURToken.mint(address(gauge), 1000 * 1e18);

        vm.prank(address(mockCurStake));
        vm.expectEmit(true, false, false, true);
        emit Deposit(alice, 1000 * 1e18);
        gauge.deposit(alice, 1000 * 1e18);
    }

    function test_Deposit_ZeroAmount() public {
        vm.prank(address(mockCurStake));
        vm.expectRevert(IncentiveGauge.ZeroAmount.selector);
        gauge.deposit(alice, 0);
    }

    function test_Deposit_RevertsWhenLocked() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        veLock.setBonus(alice, 2e18);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);
        vm.prank(address(veLock));
        veLock.lock(alice);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        vm.expectRevert(IncentiveGauge.DepositWhileLocked.selector);
        gauge.deposit(alice, amount);
    }

    function test_Deposit_RevertsWhenNotCURStaking() public {
        vm.prank(alice);
        vm.expectRevert(IncentiveGauge.Unauthorized.selector);
        gauge.deposit(alice, 1000 * 1e18);
    }

    // ============================================
    // Withdraw Tests
    // ============================================

    function test_Withdraw_Success() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(address(mockCurStake));
        gauge.withdraw(alice, amount);

        (uint256 userAmount, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userAmount, 0);
        assertEq(userWeight, amount);
        assertEq(gauge.totalWeight(), amount);

        gauge.checkpoint(10);

        (userAmount, userWeight,,) = gauge.users(alice);
        assertEq(userAmount, 0);
        assertEq(userWeight, 0);
        assertEq(gauge.totalWeight(), 0);
    }

    function test_Withdraw_Event() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(address(mockCurStake));
        vm.expectEmit(true, false, false, true);
        emit Withdraw(alice, amount);
        gauge.withdraw(alice, amount);
    }

    function test_Withdraw_InsufficientAmount() public {
        vm.prank(address(mockCurStake));
        vm.expectRevert(IncentiveGauge.InsufficientAmount.selector);
        gauge.withdraw(alice, 1000 * 1e18);
    }

    function test_Withdraw_ZeroAmount() public {
        vm.prank(address(mockCurStake));
        vm.expectRevert(IncentiveGauge.ZeroAmount.selector);
        gauge.withdraw(alice, 0);
    }

    function test_Withdraw_WorksWhilePaused() public {
        vm.prank(owner);
        sCURToken.mint(address(gauge), 1000 * 1e18);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, 1000 * 1e18);

        vm.prank(owner);
        gauge.pause();

        vm.prank(address(mockCurStake));
        gauge.withdraw(alice, 100 * 1e18);

        assertEq(gauge.getUserAmount(alice), 900 * 1e18);
    }

    function test_Withdraw_PartialDeferredWeight() public {
        uint256 amount = 1000 * 1e18;
        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(address(mockCurStake));
        gauge.withdraw(alice, 400 * 1e18);

        (, uint256 w,,) = gauge.users(alice);
        assertEq(w, amount);
        assertEq(gauge.totalWeight(), amount);

        gauge.checkpoint(10);

        (uint256 a, uint256 w2,,) = gauge.users(alice);
        assertEq(a, 600 * 1e18);
        assertEq(w2, 600 * 1e18);
        assertEq(gauge.totalWeight(), 600 * 1e18);
    }

    function test_Withdraw_RevertsWhenNotCURStaking() public {
        vm.prank(alice);
        vm.expectRevert(IncentiveGauge.Unauthorized.selector);
        gauge.withdraw(alice, 1000 * 1e18);
    }

    // ============================================
    // ExecuteLock Tests
    // ============================================

    function test_ExecuteLock_Success() public {
        uint256 amount = 1000 * 1e18;
        uint256 bonus = 2.0 * 1e18;

        vm.prank(owner);
        veLock.setBonus(alice, bonus);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        vm.prank(address(veLock));
        gauge.executeLock(alice);

        (, uint256 weight,,) = gauge.users(alice);
        assertEq(weight, amount * 2);
    }

    function test_ExecuteLock_Event() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        vm.prank(address(veLock));
        vm.expectEmit(true, false, false, true);
        emit LockExecuted(alice);
        gauge.executeLock(alice);
    }

    function test_ExecuteLock_RevertsWhenNotVeLock() public {
        vm.prank(alice);
        vm.expectRevert(IncentiveGauge.Unauthorized.selector);
        gauge.executeLock(alice);
    }

    function test_ExpiryEventInvalidated_EmittedOnLockAndEarlyUnlock() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount * 2);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        veLock.setBonus(alice, 1.5e18);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        vm.expectEmit(true, false, false, true);
        emit ExpiryEventInvalidated(alice, 2);

        vm.prank(address(veLock));
        gauge.executeLock(alice);

        (,,,, uint256 v1,,) = gauge.positions(alice, 1);
        assertEq(v1, 2);

        vm.expectEmit(true, false, false, true);
        emit ExpiryEventInvalidated(alice, 3);

        vm.prank(address(veLock));
        gauge.executeEarlyUnlock(alice, 100 * 1e18);

        (,,,, uint256 v2,,) = gauge.positions(alice, 1);
        assertEq(v2, 3);
    }

    // ============================================
    // ExecuteUnlock Tests
    // ============================================

    function test_ExecuteUnlock_Success() public {
        uint256 amount = 1000 * 1e18;
        uint256 bonus = 2.0 * 1e18;

        vm.prank(owner);
        veLock.setBonus(alice, bonus);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        vm.prank(address(veLock));
        gauge.executeLock(alice);

        vm.warp(block.timestamp + 30 days + 1);

        vm.prank(owner);
        veLock.setBonus(alice, 1e18);

        gauge.checkpoint(10);

        vm.prank(address(veLock));
        gauge.executeUnlock(alice);

        (, uint256 weight,,) = gauge.users(alice);
        assertEq(weight, amount);
        assertEq(gauge.totalWeight(), amount);
    }

    function test_ExecuteUnlock_DoesNotChangeWeight() public {
        (, uint256 beforeWeight,,) = gauge.users(alice);

        vm.prank(address(veLock));
        gauge.executeUnlock(alice);

        (, uint256 afterWeight,,) = gauge.users(alice);
        assertEq(afterWeight, beforeWeight);
    }

    function test_ExecuteUnlock_RevertsWhenNotVeLock() public {
        vm.prank(alice);
        vm.expectRevert(IncentiveGauge.Unauthorized.selector);
        gauge.executeUnlock(alice);
    }

    // ============================================
    // ExecuteEarlyUnlock Tests
    // ============================================

    function test_ExecuteEarlyUnlock_success() public {
        uint256 amount = 1000 * 1e18;
        uint256 penalty = 200 * 1e18;
        uint256 bonus = 2.0 * 1e18;

        vm.prank(owner);
        veLock.setBonus(alice, bonus);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        vm.prank(address(veLock));
        veLock.lock(alice);

        (, uint256 oldWeight,,) = gauge.users(alice);
        assertEq(oldWeight, 2000 * 1e18);
        assertEq(gauge.totalWeight(), 2000 * 1e18);

        uint256 expectedCurPenalty = (penalty * sCURToken.getExchangeRate()) / PRECISION;

        vm.prank(address(veLock));
        veLock.earlyUnlock(alice, penalty);

        assertEq(mockCurStake.lastUser(), alice);
        assertEq(mockCurStake.lastPenalty(), expectedCurPenalty);
        assertEq(mockCurStake.callCount(), 1);

        (uint256 userAmount, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userAmount, 800 * 1e18);
        assertEq(userWeight, 2000 * 1e18);

        uint256 positionId = gauge.currentPositionId(alice);
        (uint256 accountedAmount, uint256 accountedWeight,,,, bool isBoostEnded, bool isClosed) =
            gauge.positions(alice, positionId);

        assertEq(accountedAmount, amount);
        assertEq(accountedWeight, 2000 * 1e18);
        assertFalse(isBoostEnded);
        assertFalse(isClosed);
        assertEq(gauge.totalWeight(), 2000 * 1e18);

        gauge.checkpoint(50);

        (userAmount, userWeight,,) = gauge.users(alice);
        assertEq(userAmount, 800 * 1e18);
        assertEq(userWeight, 800 * 1e18);

        (accountedAmount, accountedWeight,,,, isBoostEnded, isClosed) = gauge.positions(alice, positionId);
        assertEq(accountedAmount, 800 * 1e18);
        assertEq(accountedWeight, 800 * 1e18);
        assertTrue(isBoostEnded);
        assertFalse(isClosed);
        assertEq(gauge.totalWeight(), 800 * 1e18);
    }

    function test_ExecuteEarlyUnlock_Event() public {
        uint256 amount = 1000 * 1e18;
        uint256 bonus = 2e18;
        uint256 penalty = 200 * 1e18;

        vm.prank(owner);
        veLock.setBonus(alice, bonus);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        veLock.lock(alice);

        uint256 oldWeight = (amount * bonus) / PRECISION;
        uint256 newWeight = (amount - penalty) * 1e18 / PRECISION;

        vm.expectEmit(true, false, false, true);
        emit EarlyUnlockExecuted(alice, penalty, oldWeight, newWeight);
        veLock.earlyUnlock(alice, penalty);
    }

    function test_ExecuteEarlyUnlock_RevertsWhenNotVeLock() public {
        vm.prank(alice);
        vm.expectRevert(IncentiveGauge.Unauthorized.selector);
        gauge.executeEarlyUnlock(alice, 100 * 1e18);
    }

    // ============================================
    // Emergency Functions Tests
    // ============================================

    function test_EmergencyWithdraw_DeferredWeightRemoval() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        veLock.setBonus(alice, 2e18);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);
        vm.prank(address(veLock));
        gauge.executeLock(alice);

        uint256 beforeWeight = gauge.totalWeight();
        assertEq(beforeWeight, amount * 2);

        vm.prank(address(mockCurStake));
        gauge.gaugeEmergencyWithdraw(alice);

        assertEq(sCURToken.balanceOf(alice), amount);
        assertEq(gauge.totalWeight(), beforeWeight);

        vm.warp(block.timestamp + 1 days);
        gauge.checkpoint(10);
        assertEq(gauge.totalWeight(), 0);
    }

    function test_EmergencyWithdraw_NoAssets() public {
        vm.prank(address(mockCurStake));
        vm.expectRevert(IncentiveGauge.NoAssets.selector);
        gauge.gaugeEmergencyWithdraw(alice);
    }

    // ============================================
    // GetReward Tests
    // ============================================

    function test_GetReward_Success() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.warp(block.timestamp + 100 days);

        vm.prank(address(mockCurStake));
        gauge.deposit(bob, amount);

        vm.prank(alice);
        gauge.flushIdleRewards();

        uint256 reward = gauge.getPendingReward(alice);
        assertGt(reward, 0);

        uint256 beforeBalance = curToken.balanceOf(alice);

        vm.prank(alice);
        gauge.getReward();

        assertEq(curToken.balanceOf(alice), beforeBalance + reward);

        (,,, uint256 pendingRewards) = gauge.users(alice);
        assertEq(pendingRewards, 0);
    }

    function test_getReward_ZeroReward() public {
        vm.prank(alice);
        vm.expectRevert(IncentiveGauge.ZeroReward.selector);
        gauge.getReward();
    }

    function test_GetReward_Event() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.warp(block.timestamp + 100 days);
        vm.prank(address(mockCurStake));
        gauge.deposit(bob, 100 * 1e18);

        vm.prank(alice);
        gauge.flushIdleRewards();

        uint256 rewardBefore = gauge.getPendingReward(alice);
        uint256 balanceBefore = curToken.balanceOf(alice);

        vm.prank(alice);
        vm.expectEmit(true, false, false, true);
        emit GetReward(alice, rewardBefore);
        gauge.getReward();

        assertEq(curToken.balanceOf(alice), balanceBefore + rewardBefore);
        assertEq(gauge.getPendingReward(alice), 0);
    }

    function test_GetReward_MultipleUsersDifferentWeights() public {
        uint256 aliceAmount = 1000 * 1e18;
        uint256 bobAmount = 2000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), aliceAmount + bobAmount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, aliceAmount);

        vm.prank(address(mockCurStake));
        gauge.deposit(bob, bobAmount);

        (, uint256 aliceWeight,,) = gauge.users(alice);
        (, uint256 bobWeight,,) = gauge.users(bob);

        assertEq(aliceWeight, aliceAmount);
        assertEq(bobWeight, bobAmount);
        assertEq(gauge.totalWeight(), aliceAmount + bobAmount);

        vm.warp(block.timestamp + 10 days);

        uint256 aliceReward = gauge.getPendingReward(alice);
        uint256 bobReward = gauge.getPendingReward(bob);

        assertGt(aliceReward, 0);
        assertGt(bobReward, 0);

        assertApproxEqAbs(bobReward, aliceReward * 2, 1e6);

        uint256 aliceBalanceBefore = curToken.balanceOf(alice);
        uint256 bobBalanceBefore = curToken.balanceOf(bob);

        vm.prank(alice);
        gauge.getReward();

        vm.prank(bob);
        gauge.getReward();

        assertEq(curToken.balanceOf(alice), aliceBalanceBefore + aliceReward);
        assertEq(curToken.balanceOf(bob), bobBalanceBefore + bobReward);

        (,,, uint256 alicePending) = gauge.users(alice);
        (,,, uint256 bobPending) = gauge.users(bob);

        assertEq(alicePending, 0);
        assertEq(bobPending, 0);
    }

    function test_GetPendingReward_ReturnsSafeValueWhenBacklogExists() public {
        uint256 amount = 1000 * 1e18;
        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        veLock.setBonus(alice, 2e18);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);
        vm.prank(address(veLock));
        veLock.lock(alice);

        vm.warp(block.timestamp + 31 days);

        uint256 pending = gauge.getPendingReward(alice);
        assertEq(pending, 0);
    }

    function test_GetExpiryQueueStatus() public {
        uint256 amount = 1000 * 1e18;
        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        veLock.setBonus(alice, 2e18);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);
        vm.prank(address(veLock));
        veLock.lock(alice);

        vm.warp(block.timestamp + 10 days);
        uint256 pendingNoBacklog = gauge.getPendingReward(alice);
        assertGt(pendingNoBacklog, 0);

        vm.warp(block.timestamp + 25 days);
        (,, bool hasPending) = gauge.getExpiryQueueStatus();
        assertTrue(hasPending);

        uint256 pendingWithBacklog = gauge.getPendingReward(alice);
        assertEq(pendingWithBacklog, 0);
    }

    // ============================================
    // Min-Heap & Checkpoint Tests
    // ============================================

    function test_Checkpoint_ProcessesExpiredLock() public {
        uint256 amount = 1000 * 1e18;
        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        veLock.setBonus(alice, 2e18);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);
        vm.prank(address(veLock));
        gauge.executeLock(alice);

        assertEq(gauge.totalWeight(), amount * 2);

        vm.warp(block.timestamp + 31 days);

        gauge.checkpoint(10);

        (, uint256 weight,,) = gauge.users(alice);
        assertEq(weight, amount);
        assertEq(gauge.totalWeight(), amount);
    }

    function test_Checkpoint_InvalidatesStaleEvent() public {
        uint256 amount = 1000 * 1e18;
        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        veLock.setBonus(alice, 2e18);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);
        vm.prank(address(veLock));
        veLock.lock(alice);

        vm.warp(block.timestamp + 15 days);
        vm.prank(address(veLock));
        veLock.earlyUnlock(alice, 0);

        vm.warp(block.timestamp + 16 days);

        gauge.checkpoint(10);

        (, uint256 weight,,) = gauge.users(alice);
        assertEq(weight, amount);
    }

    function test_Checkpoint_Permissionless() public {
        vm.prank(owner);
        sCURToken.mint(address(gauge), 1000 * 1e18);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, 1000 * 1e18);
        vm.prank(address(mockCurStake));
        gauge.withdraw(alice, 1000 * 1e18);

        vm.prank(bob);
        uint256 processed = gauge.checkpoint(10);
        assertEq(processed, 1);
    }

    function test_Checkpoint_InvalidParams() public {
        vm.expectRevert(IncentiveGauge.InvalidCheckpointLimit.selector);
        gauge.checkpoint(0);

        vm.expectRevert(IncentiveGauge.InvalidCheckpointLimit.selector);
        gauge.checkpoint(51);
    }

    function test_Checkpoint_PartialProcessingAndContinue() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount * 3);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(bob, amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(charlie, amount);

        veLock.setBonus(alice, 2e18);
        veLock.setBonus(bob, 2e18);
        veLock.setBonus(charlie, 2e18);

        veLock.setLockEndTime(alice, block.timestamp + 30 days);
        veLock.setLockEndTime(bob, block.timestamp + 31 days);
        veLock.setLockEndTime(charlie, block.timestamp + 32 days);

        veLock.lock(alice);
        veLock.lock(bob);
        veLock.lock(charlie);

        assertEq(gauge.totalWeight(), amount * 6);

        (uint256 queueLength,, bool hasPending) = gauge.getExpiryQueueStatus();
        assertEq(queueLength, 3);

        vm.warp(block.timestamp + 33 days);

        uint256 processed = gauge.checkpoint(1);
        assertEq(processed, 1);

        (, uint256 aliceWeight,,) = gauge.users(alice);
        (, uint256 bobWeight,,) = gauge.users(bob);
        (, uint256 charlieWeight,,) = gauge.users(charlie);

        assertEq(aliceWeight, amount);
        assertEq(bobWeight, amount * 2);
        assertEq(charlieWeight, amount * 2);
        assertEq(gauge.totalWeight(), amount * 5);

        (queueLength,, hasPending) = gauge.getExpiryQueueStatus();
        assertEq(queueLength, 2);
        assertTrue(hasPending);

        processed = gauge.checkpoint(1);
        assertEq(processed, 1);

        (, bobWeight,,) = gauge.users(bob);
        assertEq(bobWeight, amount);
        assertEq(gauge.totalWeight(), amount * 4);

        (queueLength,, hasPending) = gauge.getExpiryQueueStatus();
        assertEq(queueLength, 1);
        assertTrue(hasPending);

        processed = gauge.checkpoint(1);
        assertEq(processed, 1);

        (, charlieWeight,,) = gauge.users(charlie);
        assertEq(charlieWeight, amount);
        assertEq(gauge.totalWeight(), amount * 3);

        (queueLength,, hasPending) = gauge.getExpiryQueueStatus();
        assertEq(queueLength, 0);
        assertFalse(hasPending);
    }

    // ============================================
    // Idle Rewards Tests
    // ============================================

    function test_FlushIdleRewards_Success() public {
        vm.warp(block.timestamp + 100 days);
        gauge.checkpoint(1);

        uint256 idleAmount = gauge.accumulatedIdleRewards();
        assertGt(idleAmount, 0);

        uint256 beforeBalance = curToken.balanceOf(address(revenuePool));

        vm.prank(alice);
        gauge.flushIdleRewards();

        assertEq(gauge.accumulatedIdleRewards(), 0);
        assertEq(curToken.balanceOf(address(revenuePool)), beforeBalance + idleAmount);
    }

    function test_FlushIdleRewards_ZeroAmount() public {
        vm.prank(alice);
        gauge.flushIdleRewards();

        assertEq(gauge.accumulatedIdleRewards(), 0);
    }

    function test_FlushIdleRewards_Event() public {
        assertEq(gauge.totalWeight(), 0);

        vm.warp(block.timestamp + 100 days);

        gauge.checkpoint(1);

        uint256 idleAmount = gauge.accumulatedIdleRewards();
        assertGt(idleAmount, 0);

        vm.prank(alice);
        vm.expectEmit(false, false, false, true);
        emit IdleRewardsFlushed(idleAmount);
        gauge.flushIdleRewards();
    }

    // ============================================
    //  View Functions Tests
    // ============================================
    function test_GetPendingReward_NewUser() public view {
        assertEq(gauge.getPendingReward(alice), 0);
    }

    function test_GetRemainingRewards() public view {
        assertEq(gauge.getRemainingRewards(), 10_000_000 * 1e18);
    }

    // ============================================
    // Emission Rate Tests
    // ============================================
    function test_EmissionRateYear1() public {
        vm.warp(block.timestamp + 100 days);

        assertEq(gauge.getCurrentEmissionRate(), ALLOCATION_Y1 / YEAR);
    }

    function test_EmissionRateYear2() public {
        vm.warp(block.timestamp + 400 days);

        assertEq(gauge.getCurrentEmissionRate(), ALLOCATION_Y2 / YEAR);
    }

    function test_EmissionRateYear3() public {
        vm.warp(block.timestamp + 800 days);

        assertEq(gauge.getCurrentEmissionRate(), ALLOCATION_Y3 / YEAR);
    }

    function test_EmissionRateYear4() public {
        vm.warp(block.timestamp + 1200 days);

        assertEq(gauge.getCurrentEmissionRate(), ALLOCATION_Y4 / YEAR);
    }

    function test_EmissionRateAfterFourYears() public {
        vm.warp(block.timestamp + 1500 days);

        assertEq(gauge.getCurrentEmissionRate(), 0);
    }

    function test_GetUserAmount() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        assertEq(gauge.getUserAmount(alice), amount);
    }

    // ============================================
    // Pause Tests
    // ============================================

    function test_Pause_Success() public {
        vm.prank(owner);
        gauge.pause();

        assertTrue(gauge.paused());
    }

    function test_Guardian_CanPauseButCannotUnpause() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        vm.prank(owner);
        gauge.setGuardian(alice);

        vm.prank(alice);
        gauge.pause();
        assertTrue(gauge.paused());

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gauge.unpause();

        vm.prank(owner);
        gauge.unpause();
        assertFalse(gauge.paused());

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IncentiveGauge.Unauthorized.selector));
        gauge.pause();

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob));
        gauge.unpause();
    }

    function test_Unpause_Success() public {
        vm.prank(owner);
        gauge.pause();

        vm.prank(owner);
        gauge.unpause();

        assertFalse(gauge.paused());
    }

    function test_Pause_NotOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        gauge.pause();
    }

    function test_Pause_Deposit() public {
        vm.prank(owner);
        gauge.pause();

        vm.prank(address(mockCurStake));
        vm.expectRevert();
        gauge.deposit(alice, 1000 * 1e18);
    }

    function test_Pause_GetReward() public {
        vm.prank(owner);
        gauge.pause();

        vm.prank(alice);
        vm.expectRevert();
        gauge.getReward();
    }

    function test_Pause_ExecuteLock() public {
        vm.prank(owner);
        gauge.pause();

        vm.expectRevert();
        gauge.executeLock(alice);
    }

    // ============================================
    // Edge Cases Tests
    // ============================================

    function test_EdgeCase_Deposit_MinAmount_Deposit() public {
        uint256 amount = 1;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        (uint256 userAmount, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userAmount, 1);
        assertEq(userWeight, 1);
        assertEq(gauge.totalWeight(), 1);
    }

    function test_EdgeCase_Lock_MinBonus() public {
        uint256 amount = 1000 * 1e18;
        uint256 bonus = 1.0 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setBonus(alice, bonus);
        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        veLock.lock(alice);

        (uint256 userAmount, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userAmount, amount);
        assertEq(userWeight, amount);
    }

    function test_EdgeCase_Lock_MaxBonus() public {
        uint256 amount = 1000 * 1e18;
        uint256 bonus = 2.5 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setBonus(alice, bonus);
        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        veLock.lock(alice);

        (, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userWeight, (amount * bonus) / PRECISION);
        assertEq(gauge.totalWeight(), (amount * bonus) / PRECISION);
    }

    function test_EdgeCase_Lock_TinyAmountMaxBonus() public {
        uint256 amount = 1;
        uint256 bonus = 2.5 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setBonus(alice, bonus);
        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 730 days);

        veLock.lock(alice);

        (, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userWeight, 2);
    }

    function test_EdgeCase_Withdraw_ExactBalance() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(address(mockCurStake));
        gauge.withdraw(alice, amount);

        assertEq(gauge.getUserAmount(alice), 0);
        assertEq(sCURToken.balanceOf(alice), amount);

        (, uint256 weightBeforeCheckpoint,,) = gauge.users(alice);
        assertEq(weightBeforeCheckpoint, amount);
        assertEq(gauge.totalWeight(), amount);

        gauge.checkpoint(10);
        (, uint256 weightAfterCheckpoint,,) = gauge.users(alice);
        assertEq(weightAfterCheckpoint, 0);
        assertEq(gauge.totalWeight(), 0);
    }

    function test_EdgeCase_Expiry_AtExactEndTime() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setBonus(alice, 2e18);
        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        veLock.lock(alice);

        vm.warp(block.timestamp + 30 days);
        (,, bool hasPending) = gauge.getExpiryQueueStatus();
        assertTrue(hasPending);

        gauge.checkpoint(1);
        (, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userWeight, amount);
        assertEq(gauge.totalWeight(), amount);
    }

    function test_EdgeCase_Expiry_OneSecondBefore() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setBonus(alice, 2e18);
        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        veLock.lock(alice);

        vm.warp(block.timestamp + 30 days - 1);
        (,, bool hasPending) = gauge.getExpiryQueueStatus();
        assertFalse(hasPending);

        gauge.checkpoint(1);
        (, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userWeight, (amount * 2e18) / PRECISION);
    }

    function test_EdgeCase_Lock_EndTimeInPast() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setBonus(alice, 2e18);
        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp - 1);

        vm.expectRevert(IncentiveGauge.InvalidLockTime.selector);
        veLock.lock(alice);
    }

    function test_EdgeCase_LockUnlockRelock_VersionIncrements() public {
        uint256 amount = 1000e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        uint256 endTime1 = block.timestamp + 30 days;
        veLock.setBonus(alice, 1.5e18);
        veLock.setLockEndTime(alice, endTime1);
        veLock.lock(alice);
        uint256 pid = gauge.currentPositionId(alice);
        (,,,, uint256 lockVersion1,,) = gauge.positions(alice, pid);
        assertEq(lockVersion1, 2);

        vm.warp(endTime1 + 1);
        veLock.unlock(alice);
        gauge.checkpoint(10);

        (, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userWeight, amount);
        uint256 endTime2 = block.timestamp + 180 days;

        veLock.setBonus(alice, 1.65e18);
        veLock.setLockEndTime(alice, endTime2);
        veLock.lock(alice);

        (,,,, uint256 lockVersion2,,) = gauge.positions(alice, pid);
        assertEq(lockVersion2, 3);

        (, userWeight,,) = gauge.users(alice);
        assertEq(userWeight, (amount * 1.65e18) / 1e18);
    }

    function test_EdgeCase_EarlyUnlock_FullPenalty() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);
        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        veLock.setBonus(alice, 1.65e18);
        veLock.setLockEndTime(alice, block.timestamp + 180 days);
        veLock.lock(alice);

        (, uint256 oldWeight,,) = gauge.users(alice);
        assertEq(oldWeight, 1650 * 1e18);

        veLock.earlyUnlock(alice, amount);

        (uint256 userAmount, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userAmount, 0);
        assertEq(userWeight, 1650 * 1e18);
        assertEq(gauge.totalWeight(), 1650 * 1e18);

        gauge.checkpoint(50);

        (userAmount, userWeight,,) = gauge.users(alice);
        assertEq(userAmount, 0);
        assertEq(userWeight, 0);
        assertEq(gauge.totalWeight(), 0);
    }

    // ============================================
    // Fuzz Tests
    // ============================================
    function testFuzz_Deposit(uint256 amount) public {
        amount = bound(amount, 1, 10_000_000 * 1e18);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        assertEq(gauge.totalWeight(), amount);

        (uint256 userAmount, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userAmount, amount);
        assertEq(userWeight, amount);
    }

    function testFuzz_ExecuteLock(uint256 amount, uint256 bonus) public {
        amount = bound(amount, 1, 10_000_000 * 1e18);
        bonus = bound(bonus, 1e18, 2e18);

        vm.prank(owner);
        veLock.setBonus(alice, bonus);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        vm.prank(address(veLock));
        veLock.lock(alice);

        uint256 expectedWeight = (amount * bonus) / PRECISION;
        (, uint256 userWeight,,) = gauge.users(alice);
        assertEq(userWeight, expectedWeight);
        assertEq(gauge.totalWeight(), expectedWeight);
    }

    function testFuzz_ExecuteUnlock_AfterExpiry_DropsWeight(uint256 amount, uint256 bonus) public {
        amount = bound(amount, 1e18, 10_000_000 * 1e18);
        bonus = bound(bonus, 1e18, 2e18);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setBonus(alice, bonus);

        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        veLock.lock(alice);
        (, uint256 weightLocked,,) = gauge.users(alice);
        assertEq(weightLocked, (amount * bonus) / 1e18);

        vm.warp(block.timestamp + 30 days + 1);
        veLock.unlock(alice);
        (, uint256 weightAfterUnlock,,) = gauge.users(alice);
        assertEq(weightAfterUnlock, amount);
        assertEq(gauge.totalWeight(), amount);
    }

    function testFuzz_ExecuteEarlyUnlock(uint256 amount, uint256 bonus, uint256 penalty) public {
        amount = bound(amount, 100 * 1e18, 1_000_000 * 1e18);
        bonus = bound(bonus, 1e18, 2e18);
        penalty = bound(penalty, 0, amount / 2);

        vm.prank(owner);
        veLock.setBonus(alice, bonus);

        vm.prank(owner);
        sCURToken.mint(address(gauge), amount);

        vm.prank(address(mockCurStake));
        gauge.deposit(alice, amount);

        vm.prank(owner);
        veLock.setLockEndTime(alice, block.timestamp + 30 days);

        veLock.lock(alice);

        uint256 oldTotalWeight = gauge.totalWeight();
        (, uint256 oldUserWeight,,) = gauge.users(alice);

        veLock.earlyUnlock(alice, penalty);

        uint256 actualAmount = amount - penalty;

        (uint256 userAmount, uint256 userWeight,,) = gauge.users(alice);

        assertEq(userAmount, actualAmount);
        assertEq(userWeight, oldUserWeight);
        assertEq(gauge.totalWeight(), oldTotalWeight);

        gauge.checkpoint(50);

        (userAmount, userWeight,,) = gauge.users(alice);

        assertEq(userAmount, actualAmount);
        assertEq(userWeight, actualAmount);
        assertEq(gauge.totalWeight(), actualAmount);
    }
}
