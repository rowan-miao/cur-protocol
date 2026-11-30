// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "../src/core/CURToken.sol";
import "../src/core/sCUR.sol";
import "../src/core/CURStaking.sol";
import "../src/modules/veCURLock.sol";
import "../src/modules/NFTChecker.sol";
import "../src/modules/IncentiveGauge.sol";
import "../src/modules/RevenueRebatePool.sol";

contract MockERC721 is ERC721 {
    constructor() ERC721("Mock", "M") { }

    function mint(address to, uint256 tokenId) external {
        _mint(to, tokenId);
    }
}

contract IntegrationTest is Test {
    CURToken public curToken;
    sCUR public sCURToken;
    CURStaking public staking;
    veCURLock public veLock;
    NFTChecker public nftChecker;
    IncentiveGauge public gauge;
    RevenueRebatePool public revenue;
    MockERC721 public mockMidNFT;
    MockERC721 public mockHighNFT;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address owner = makeAddr("owner");

    function setUp() public {
        vm.startPrank(owner);
        curToken = new CURToken();

        sCURToken = new sCUR(address(curToken), address(0));

        nftChecker = new NFTChecker(address(0));

        staking = new CURStaking(address(curToken), address(sCURToken), address(0), address(0), address(0));

        veLock = new veCURLock(address(sCURToken), address(nftChecker), address(0));

        revenue = new RevenueRebatePool(address(curToken), address(sCURToken), address(staking));

        sCURToken.addMinter(address(revenue));

        gauge = new IncentiveGauge(
            address(curToken), address(sCURToken), address(staking), address(veLock), address(revenue)
        );

        sCURToken.setIncentiveGauge(address(gauge));
        sCURToken.setCurStaking(address(staking));

        nftChecker.setVeLock(address(veLock));

        staking.setGauge(address(gauge));
        staking.setVeLock(address(veLock));
        staking.setRevenueRebatePool(address(revenue));

        veLock.setIncentiveGauge(address(gauge));
        veLock.setCurStaking(address(staking));

        revenue.setGauge(address(gauge));

        mockMidNFT = new MockERC721();
        nftChecker.addWhiteListedContract(address(mockMidNFT), 1);
        mockHighNFT = new MockERC721();
        nftChecker.addWhiteListedContract(address(mockHighNFT), 2);

        curToken.transfer(address(gauge), 40_000_000 * 1e18);
        curToken.transfer(alice, 10_000 * 1e18);
        curToken.transfer(bob, 10_000 * 1e18);
        vm.stopPrank();

        vm.prank(alice);
        curToken.approve(address(staking), type(uint256).max);
        vm.prank(alice);
        sCURToken.approve(address(staking), type(uint256).max);
        vm.prank(alice);
        curToken.approve(address(revenue), type(uint256).max);

        vm.prank(bob);
        curToken.approve(address(staking), type(uint256).max);
        vm.prank(bob);
        sCURToken.approve(address(staking), type(uint256).max);

        vm.prank(owner);
        curToken.approve(address(revenue), type(uint256).max);
    }

    function test_Integration_SingleUser_MultipleClaims_WeightDecay() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        assertEq(veLock.getBonus(alice), 1.15e18);
        (, uint256 weight,,) = gauge.users(alice);
        assertEq(weight, 1150 * 1e18);

        vm.warp(block.timestamp + 15 days);
        uint256 curBalBefore1 = curToken.balanceOf(alice);

        vm.prank(alice);
        gauge.getReward();

        uint256 reward1 = curToken.balanceOf(alice) - curBalBefore1;
        assertGt(reward1, 0);

        (, uint256 weightDuringLock,,) = gauge.users(alice);
        assertEq(weightDuringLock, 1150 * 1e18);

        vm.warp(block.timestamp + 20 days);

        uint256 curBalBefore2 = curToken.balanceOf(alice);
        vm.prank(alice);
        gauge.getReward();
        uint256 reward2 = curToken.balanceOf(alice) - curBalBefore2;

        assertGt(reward2, 0);

        (, uint256 weightAfterExpiry,,) = gauge.users(alice);
        assertEq(weightAfterExpiry, 1000 * 1e18);

        assertEq(veLock.getBonus(alice), 1.0e18);
    }

    function test_Integration_longLock() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(veCURLock.DurationExceedsPermission.selector);
        veLock.lock(365 days);

        vm.prank(owner);
        mockMidNFT.mint(alice, 1);
        vm.prank(alice);
        nftChecker.bindNFT(address(mockMidNFT), 1);

        vm.prank(alice);
        veLock.lock(365 days);
        assertEq(veLock.getBonus(alice), 2.0e18);

        vm.warp(block.timestamp + 200 days);
        uint256 balBefore = curToken.balanceOf(alice);
        vm.prank(alice);
        gauge.getReward();
        assertGt(curToken.balanceOf(alice), balBefore);
    }

    function test_Integration_MultiUser_DifferentLockDurations() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        vm.startPrank(bob);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(180 days);
        vm.stopPrank();

        assertEq(gauge.totalWeight(), (1150 + 1650) * 1e18);

        vm.warp(block.timestamp + 100 days);
        gauge.checkpoint(50);

        (, uint256 aliceWeight,,) = gauge.users(alice);
        (, uint256 bobWeight,,) = gauge.users(bob);
        assertEq(aliceWeight, 1000 * 1e18);
        assertEq(bobWeight, 1650 * 1e18);
        assertEq(gauge.totalWeight(), 2650 * 1e18);

        uint256 aliceBefore = curToken.balanceOf(alice);
        uint256 bobBefore = curToken.balanceOf(bob);

        vm.prank(alice);
        gauge.getReward();
        vm.prank(bob);
        gauge.getReward();

        uint256 aliceReward = curToken.balanceOf(alice) - aliceBefore;
        uint256 bobReward = curToken.balanceOf(bob) - bobBefore;

        assertGt(bobReward, aliceReward);

        uint256 dailyRate = uint256(15_000_000 * 1e18) / 365 days;
        uint256 aliceExpected = dailyRate * 30 days * 1150 / 2800 + dailyRate * 70 days * 1000 / 2650;
        uint256 bobExpected = dailyRate * 30 days * 1650 / 2800 + dailyRate * 70 days * 1650 / 2650;

        assertApproxEqRel(aliceReward, aliceExpected, 1e12);
        assertApproxEqRel(bobReward, bobExpected, 1e12);
    }

    function test_Integration_MultipleLocksSamePosition() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        uint256 pid = gauge.currentPositionId(alice);
        (,,,, uint256 version1,,) = gauge.positions(alice, pid);
        assertEq(version1, 2);

        vm.warp(block.timestamp + 31 days);
        gauge.checkpoint(10);
        vm.prank(alice);
        veLock.unlock();

        (,,,, uint256 version2,,) = gauge.positions(alice, pid);
        assertEq(version2, 2);

        vm.prank(owner);
        mockMidNFT.mint(alice, 1);
        vm.prank(alice);
        nftChecker.bindNFT(address(mockMidNFT), 1);

        vm.prank(alice);
        veLock.lock(180 days);

        (,,,, uint256 version3,,) = gauge.positions(alice, pid);
        assertEq(version3, 3);
        assertEq(veLock.getBonus(alice), 1.65e18);
        assertEq(gauge.currentPositionId(alice), pid);
    }

    function test_Integration_Unstake_AfterExchangeRateGrowth() public {
        vm.prank(alice);
        staking.stake(1000 * 1e18);

        vm.prank(owner);
        revenue.depositRevenue(500 * 1e18);
        vm.prank(owner);
        revenue.injectToSCUR(500 * 1e18);

        assertEq(sCURToken.getExchangeRate(), 1.5e18);

        uint256 aliceBalBefore = curToken.balanceOf(alice);

        vm.prank(alice);
        staking.unstake(1000 * 1e18);
        assertEq(curToken.balanceOf(alice) - aliceBalBefore, 1500 * 1e18);
    }

    function test_Integration_ConsecutiveSettlements_NoRecount() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        vm.stopPrank();

        vm.warp(block.timestamp + 1 hours);
        gauge.checkpoint(50);
        uint256 startEmitted = gauge.totalEmitted();

        vm.warp(block.timestamp + 1 days);
        gauge.checkpoint(50);
        uint256 emitted1 = gauge.totalEmitted() - startEmitted;
        uint256 lastUpdate1 = gauge.lastUpdateTime();

        assertGt(emitted1, 0);

        gauge.checkpoint(50);
        uint256 emitted2 = gauge.totalEmitted() - startEmitted;
        uint256 lastUpdate2 = gauge.lastUpdateTime();

        assertEq(emitted2, emitted1);
        assertEq(lastUpdate2, lastUpdate1);
    }

    function test_Integration_FullLifecycle_WithCheckpoint() public {
        uint256 initialCUR = curToken.balanceOf(alice);

        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        vm.warp(block.timestamp + 10 days);

        uint256 before1 = curToken.balanceOf(alice);
        vm.prank(alice);
        gauge.getReward();
        uint256 reward1 = curToken.balanceOf(alice) - before1;

        vm.warp(block.timestamp + 30 days);
        gauge.checkpoint(10);

        uint256 before2 = curToken.balanceOf(alice);

        vm.prank(alice);
        gauge.getReward();
        uint256 reward2 = curToken.balanceOf(alice) - before2;
        assertGt(reward2, 0);

        vm.startPrank(alice);
        veLock.unlock();
        staking.exitGauge(1000 * 1e18);
        staking.unstake(1000 * 1e18);
        vm.stopPrank();

        assertApproxEqAbs(curToken.balanceOf(alice), initialCUR + reward1 + reward2, 1e9);
    }

    function test_Integration_SmallBacklogSelfHeals() public {
        address firstUser;
        for (uint256 i = 0; i < 5; i++) {
            address u = makeAddr(string(abi.encodePacked("u", i)));
            if (i == 0) firstUser = u;

            vm.prank(owner);
            curToken.transfer(u, 1000 * 1e18);

            vm.startPrank(u);
            curToken.approve(address(staking), type(uint256).max);
            sCURToken.approve(address(staking), type(uint256).max);
            staking.stake(1000 * 1e18);
            staking.enterGauge(1000 * 1e18);
            veLock.lock(30 days);
            vm.stopPrank();
        }

        vm.warp(block.timestamp + 31 days);

        (,, bool pendingBefore) = gauge.getExpiryQueueStatus();
        assertTrue(pendingBefore);

        vm.prank(firstUser);
        gauge.getReward();

        (,, bool pendingAfter) = gauge.getExpiryQueueStatus();
        assertFalse(pendingAfter);
    }

    function test_Integration_PauseBlocksNormalOperations() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        vm.prank(bob);
        staking.stake(1000 * 1e18);

        vm.prank(owner);
        staking.pause();

        vm.prank(alice);
        vm.expectRevert();
        staking.stake(1000 * 1e18);

        vm.prank(bob);
        vm.expectRevert();
        staking.enterGauge(1000 * 1e18);

        vm.prank(bob);
        staking.unstake(100 * 1e18);

        vm.warp(block.timestamp + 31 days);
        vm.prank(alice);
        veLock.unlock();

        vm.prank(alice);
        staking.exitGauge(100 * 1e18);

        vm.prank(owner);
        staking.unpause();

        vm.prank(alice);
        staking.exitGauge(100 * 1e18);
    }

    function test_Integration_FullWithdraw_PositionClosesAfterCheckpoint() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        uint256 pid = gauge.currentPositionId(alice);

        vm.warp(block.timestamp + 10 days);

        vm.prank(alice);
        veLock.earlyUnlock();

        gauge.checkpoint(50);

        (uint256 remainingAmount,,,) = gauge.users(alice);
        assertGt(remainingAmount, 0);
        assertLt(remainingAmount, 1000 * 1e18);

        vm.prank(alice);
        staking.exitGauge(remainingAmount);

        (, uint256 weight,,) = gauge.users(alice);
        assertEq(gauge.getUserAmount(alice), 0);
        assertEq(weight, remainingAmount);

        gauge.checkpoint(50);

        (, weight,,) = gauge.users(alice);
        assertEq(weight, 0);
        assertEq(gauge.totalWeight(), 0);

        (,,,,,, bool isClosed) = gauge.positions(alice, pid);
        assertTrue(isClosed);
    }

    function test_Integration_EnterGaugeRevertsWhileLocked() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        vm.prank(alice);
        staking.stake(100 * 1e18);

        vm.prank(alice);
        vm.expectRevert(CURStaking.PositionLocked.selector);
        staking.enterGauge(100 * 1e18);
    }

    function test_Integration_GetRewardRevertsZeroReward() public {
        vm.prank(alice);
        staking.stake(1000 * 1e18);
        vm.prank(alice);
        staking.enterGauge(1000 * 1e18);

        vm.prank(alice);
        vm.expectRevert(IncentiveGauge.ZeroReward.selector);
        gauge.getReward();
    }
    function test_Integration_Expiry_KeepNFTForSeamlessRelock() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        vm.stopPrank();

        vm.prank(owner);
        mockMidNFT.mint(alice, 1);
        vm.prank(alice);
        nftChecker.bindNFT(address(mockMidNFT), 1);

        vm.prank(alice);
        veLock.lock(180 days);
        assertEq(veLock.getBonus(alice), 1.65e18); 

        vm.warp(block.timestamp + 180 days + 1);

        vm.prank(alice);
        veLock.unlock();

        gauge.checkpoint(50);

        assertTrue(nftChecker.isUserBound(alice));
    
        vm.prank(alice);
        veLock.lock(180 days);
        assertEq(veLock.getBonus(alice), 1.65e18);
    }

    function test_Integration_Unlock_RevertsWhenNotExpired() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        vm.warp(block.timestamp + 15 days);

        vm.prank(alice);
        vm.expectRevert(veCURLock.NotExpired.selector);
        veLock.unlock();
    }

    function test_Integration_EarlyUnlock_ConfiscatesPendingRewards() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(180 days);
        vm.stopPrank();

        vm.warp(block.timestamp + 100 days);

        uint256 pendingLive = gauge.getPendingReward(alice);
        assertGt(pendingLive, 0);

        uint256 expectedPenalty = veLock.calculatePenalty(alice);
        assertGt(expectedPenalty, 0);
        uint256 expectedAmount = 1000 * 1e18 - expectedPenalty;

        uint256 revenueBefore = curToken.balanceOf(address(revenue));

        (, uint256 oldWeight,,) = gauge.users(alice);
        uint256 oldTotalWeight = gauge.totalWeight();

        vm.prank(alice);
        veLock.earlyUnlock();

        (uint256 afterAmount, uint256 afterWeight,,) = gauge.users(alice);
        assertEq(afterAmount, expectedAmount);
        assertEq(afterWeight, oldWeight);
        assertEq(gauge.totalWeight(), oldTotalWeight);

        (,,, uint256 pendingAfterUnlock) = gauge.users(alice);
        assertGt(pendingAfterUnlock, 0);

        uint256 revenueAfterUnlock = curToken.balanceOf(address(revenue));

        uint256 exchangeRate = sCURToken.getExchangeRate();
        uint256 expectedCurPenalty = (expectedPenalty * exchangeRate) / 1e18;
        assertEq(revenueAfterUnlock - revenueBefore, expectedCurPenalty);

        gauge.checkpoint(50);

        (, uint256 checkAfterWeight,, uint256 pendingAfterCheckpoint) = gauge.users(alice);
        assertEq(checkAfterWeight, expectedAmount);
        assertEq(pendingAfterCheckpoint, 0);
        assertEq(gauge.totalWeight(), expectedAmount);

        uint256 revenueAfterCheckpoint = curToken.balanceOf(address(revenue));
        assertEq(revenueAfterCheckpoint - revenueAfterUnlock, pendingAfterUnlock);
        assertEq(revenueAfterCheckpoint - revenueBefore, expectedPenalty + pendingAfterUnlock);
    }

    function test_Integration_EarlyUnlock_penalty() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        vm.warp(block.timestamp + 15 days);
        vm.prank(alice);
        gauge.getReward();

        uint256 expectedPenalty = veLock.calculatePenalty(alice);
        assertGt(expectedPenalty, 0);

        uint256 guageSCURBalBefore = sCURToken.balanceOf(address(gauge));
        uint256 revenueCURBalBefore = curToken.balanceOf(address(revenue));

        uint256 stakingCURBalBefore = curToken.balanceOf(address(staking));
        uint256 underlyingBefore = sCURToken.totalUnderlying();

        (, uint256 oldWeight,,) = gauge.users(alice);
        uint256 oldTotalWeight = gauge.totalWeight();

        vm.prank(alice);
        veLock.earlyUnlock();

        assertEq(gauge.getUserAmount(alice), 1000 * 1e18 - expectedPenalty);

        (, uint256 weight,,) = gauge.users(alice);
        assertEq(weight, oldWeight);
        assertEq(gauge.totalWeight(), oldTotalWeight);

        gauge.checkpoint(50);

        (, weight,,) = gauge.users(alice);
        assertEq(weight, 750 * 1e18);
        assertEq(gauge.totalWeight(), 750 * 1e18);

        assertEq(sCURToken.balanceOf(address(gauge)), guageSCURBalBefore - expectedPenalty);
        assertEq(curToken.balanceOf(address(staking)), stakingCURBalBefore - expectedPenalty);
        assertEq(sCURToken.totalUnderlying(), underlyingBefore - expectedPenalty);
        assertEq(curToken.balanceOf(address(revenue)), revenueCURBalBefore + expectedPenalty);

        assertFalse(veLock.isLocked(alice));
    }

    function test_Integration_EarlyUnlockPenalty_CanBeInjectedToStaking() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(180 days);
        vm.stopPrank();

        vm.warp(block.timestamp + 90 days);

        uint256 expectedPenalty = veLock.calculatePenalty(alice);
        assertGt(expectedPenalty, 0);
    
        vm.prank(alice);
        veLock.earlyUnlock();

        assertEq(curToken.balanceOf(address(revenue)), expectedPenalty);
    
        uint256 rateBefore = sCURToken.getExchangeRate();
    
        vm.prank(owner);
        revenue.injectToSCUR(expectedPenalty);

        uint256 rateAfter = sCURToken.getExchangeRate();
        assertGt(rateAfter, rateBefore);
        assertEq(curToken.balanceOf(address(revenue)), 0);
    }

    function test_Integration_IdleRewards_CanBeInjectedToStaking() public {
        vm.prank(alice);
        staking.stake(1000 * 1e18);

        vm.warp(block.timestamp + 10 days);
        gauge.checkpoint(50);

        uint256 idleAmount = gauge.accumulatedIdleRewards();
        assertGt(idleAmount, 0);

        gauge.flushIdleRewards();

        uint256 beforeRevenueBalance = curToken.balanceOf(address(revenue));
        assertEq(beforeRevenueBalance, idleAmount);

        uint256 beforeRate = sCURToken.getExchangeRate();
        uint256 beforeStakingBalance = curToken.balanceOf(address(staking));
    
        vm.prank(owner);
        revenue.injectToSCUR(idleAmount);

        assertEq(curToken.balanceOf(address(revenue)), beforeRevenueBalance - idleAmount);
        assertEq(curToken.balanceOf(address(staking)), beforeStakingBalance + idleAmount);
        assertGt(sCURToken.getExchangeRate(), beforeRate);
    }

    function test_Integration_EarlyUnlock_AfterRateGrowth() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(180 days);
        vm.stopPrank();

        vm.prank(owner);
        revenue.depositRevenue(500 * 1e18);
        vm.prank(owner);
        revenue.injectToSCUR(500 * 1e18);

        vm.warp(block.timestamp + 90 days);

        vm.prank(alice);
        gauge.getReward();

        uint256 revenueBefore = curToken.balanceOf(address(revenue));

        uint256 expectedPenalty = veLock.calculatePenalty(alice);
        assertEq(expectedPenalty, 250 * 1e18);

        uint256 expectedCurPenalty = (expectedPenalty * sCURToken.getExchangeRate()) / 1e18;

        vm.prank(alice);
        veLock.earlyUnlock();

        assertEq(curToken.balanceOf(address(revenue)) - revenueBefore, expectedCurPenalty);

        gauge.checkpoint(50);

        (, uint256 weight,,) = gauge.users(alice);
        assertEq(weight, 750 * 1e18);
        assertEq(gauge.totalWeight(), 750 * 1e18);

        vm.prank(alice);
        staking.exitGauge(750 * 1e18);

        uint256 actualSCURInWallet = sCURToken.balanceOf(alice);
        uint256 aliceCURBefore = curToken.balanceOf(alice);

        vm.prank(alice);
        staking.unstake(750 * 1e18);

        uint256 expectedCUR = actualSCURInWallet * 1.5e18 / 1e18;
        assertEq(curToken.balanceOf(alice) - aliceCURBefore, expectedCUR);
    }

    function test_Integration_EarlyUnlockWithNFT_AutoUnbind() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        vm.stopPrank();

        vm.prank(owner);
        mockMidNFT.mint(alice, 1);
        vm.prank(alice);
        nftChecker.bindNFT(address(mockMidNFT), 1);

        vm.prank(alice);
        veLock.lock(180 days);
        assertTrue(nftChecker.isUserBound(alice));

        vm.prank(alice);
        veLock.earlyUnlock();

        assertFalse(nftChecker.isUserBound(alice));
    }

    function test_Integration_EarlyUnlock_ConfiscatesRewardsAndBlocksClaim() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(180 days);
        vm.stopPrank();

        vm.warp(block.timestamp + 90 days);

        uint256 pendingLive = gauge.getPendingReward(alice);
        assertGt(pendingLive, 0);

        uint256 revenueBefore = curToken.balanceOf(address(revenue));

        (uint256 amountBefore, uint256 weightBefore,,) = gauge.users(alice);
        assertEq(amountBefore, 1000 * 1e18);
        assertEq(weightBefore, 1650 * 1e18);

        vm.prank(alice);
        veLock.earlyUnlock();

        uint256 amountAfterUnlock = gauge.getUserAmount(alice);
        assertLt(amountAfterUnlock, amountBefore);

        (, uint256 weight,, uint256 pendingAfterUnlock) = gauge.users(alice);
        assertEq(weight, weightBefore);
        assertGt(pendingAfterUnlock, 0);
        assertEq(gauge.totalWeight(), weightBefore);

        uint256 revenueAfterUnlock = curToken.balanceOf(address(revenue));
        assertGt(revenueAfterUnlock, revenueBefore);

        vm.prank(alice);
        vm.expectRevert(IncentiveGauge.ZeroReward.selector);
        gauge.getReward();

        (,,, uint256 pendingAfterRevert) = gauge.users(alice);
        assertEq(pendingAfterRevert, pendingAfterUnlock);

        gauge.checkpoint(50);

        uint256 expectedWeight = amountAfterUnlock;

        (, uint256 weightAfter,, uint256 pendingAfterCheckpoint) = gauge.users(alice);
        assertEq(weightAfter, expectedWeight);
        assertEq(pendingAfterCheckpoint, 0);
        assertEq(gauge.totalWeight(), expectedWeight);

        uint256 revenueAfterCheckpoint = curToken.balanceOf(address(revenue));
        assertEq(revenueAfterCheckpoint - revenueAfterUnlock, pendingAfterUnlock);

        vm.warp(block.timestamp + 1 days);
        gauge.checkpoint(50);

        vm.prank(alice);
        gauge.getReward();
    }

    function test_Integration_EarlyUnlock_WorksWhenStakingIsPaused() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(180 days);
        vm.stopPrank();

        vm.warp(block.timestamp + 90 days);

        uint256 revenueBefore = curToken.balanceOf(address(revenue));
        uint256 aliceCURBefore = curToken.balanceOf(alice);

        uint256 expectedPenalty = veLock.calculatePenalty(alice);
        assertGt(expectedPenalty, 0);

        vm.prank(owner);
        staking.pause();
        assertTrue(staking.paused());

        vm.prank(alice);
        veLock.earlyUnlock();
        assertFalse(veLock.isLocked(alice));

        uint256 revenueAfter = curToken.balanceOf(address(revenue));
        assertEq(revenueAfter - revenueBefore, expectedPenalty);

        uint256 aliceCURAfter = curToken.balanceOf(alice);
        assertEq(aliceCURAfter, aliceCURBefore);
        assertEq(gauge.getUserAmount(alice), 1000 * 1e18 - expectedPenalty);

        assertTrue(staking.paused());

        vm.prank(owner);
        staking.unpause();
        assertFalse(staking.paused());
    }

    function test_Integration_EmergencyWithdraw_RecordsAndClearsPendingWeight() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        uint256 initialWeight = gauge.totalWeight();
        assertEq(initialWeight, 1150 * 1e18);

        vm.prank(owner);
        staking.pause();

        vm.prank(alice);
        staking.emergencyWithdraw();

        (uint256 amount, uint256 weight,,) = gauge.users(alice);
        assertEq(amount, 0);
        assertEq(weight, initialWeight);
        assertEq(gauge.totalWeight(), initialWeight);

        (,, bool hasPending) = gauge.getExpiryQueueStatus();
        assertTrue(hasPending);

        gauge.checkpoint(10);

        (amount, weight,,) = gauge.users(alice);
        assertEq(amount, 0);
        assertEq(weight, 0);
        assertEq(gauge.totalWeight(), 0);

        (,, bool hasPendingAfter) = gauge.getExpiryQueueStatus();
        assertFalse(hasPendingAfter);
    }

    function test_Integration_EmergencyWithdraw_WhilePaused() public {
        uint256 amount = 1000 * 1e18;
        vm.startPrank(alice);
        staking.stake(amount);
        staking.enterGauge(amount);
        veLock.lock(30 days);
        vm.stopPrank();

        uint256 initialWeight = gauge.totalWeight();

        assertTrue(veLock.isLocked(alice));
        assertEq(gauge.getUserAmount(alice), amount);

        vm.prank(owner);
        staking.pause();

        uint256 expectedPenalty = veLock.calculatePenalty(alice);
        assertGt(expectedPenalty, 0);
        uint256 expectedReturn = amount - expectedPenalty;

        uint256 aliceCURBefore = curToken.balanceOf(alice);

        vm.prank(alice);
        staking.emergencyWithdraw();

        assertApproxEqAbs(curToken.balanceOf(alice) - aliceCURBefore, expectedReturn, 1e15);
        assertEq(sCURToken.balanceOf(alice), 0);
        assertEq(gauge.getUserAmount(alice), 0);
        assertFalse(veLock.isLocked(alice));
        assertEq(gauge.totalWeight(), initialWeight);

        vm.prank(owner);
        staking.unpause();

        gauge.checkpoint(10);

        assertEq(gauge.totalWeight(), 0);
    }

    function test_Integration_EmergencyWithdraw_ConfiscatesPendingRewards() public {
        uint256 amount = 1000 * 1e18;
        vm.startPrank(alice);
        staking.stake(amount);
        staking.enterGauge(amount);
        vm.stopPrank();

        vm.warp(block.timestamp + 90 days);

        uint256 pendingLive = gauge.getPendingReward(alice);
        assertGt(pendingLive, 0);

        uint256 revenueBefore = curToken.balanceOf(address(revenue));

        uint256 initialWeight = amount;

        vm.prank(owner);
        staking.pause();

        vm.prank(alice);
        staking.emergencyWithdraw();

        (, uint256 weight,, uint256 pendingAfter) = gauge.users(alice);
        assertEq(gauge.getUserAmount(alice), 0);
        assertEq(weight, initialWeight);
        assertEq(gauge.totalWeight(), initialWeight);
        assertEq(pendingAfter, 0);
        assertGe(curToken.balanceOf(address(revenue)), revenueBefore + pendingLive);

        uint256 revenueAfterEmergency = curToken.balanceOf(address(revenue));
        gauge.checkpoint(50);

        (, weight,, pendingAfter) = gauge.users(alice);
        assertEq(weight, 0);
        assertEq(gauge.totalWeight(), 0);
        assertEq(pendingAfter, 0);
        assertGe(curToken.balanceOf(address(revenue)), revenueAfterEmergency);
    }

    function test_Integration_MultiSlotBacklog_BlocksGetReward() public {
        uint256 userCount = 51;
        address[] memory users = new address[](userCount);

        for (uint256 i = 0; i < userCount; i++) {
            users[i] = makeAddr(string(abi.encodePacked("u", i)));
            vm.prank(owner);
            curToken.transfer(users[i], 1000 * 1e18);

            vm.startPrank(users[i]);
            curToken.approve(address(staking), type(uint256).max);
            sCURToken.approve(address(staking), type(uint256).max);
            staking.stake(1000 * 1e18);
            staking.enterGauge(1000 * 1e18);
            veLock.lock(30 days);
            vm.stopPrank();
        }

        vm.warp(block.timestamp + 31 days);

        (,, bool pendingBefore) = gauge.getExpiryQueueStatus();
        assertTrue(pendingBefore);

        vm.prank(users[0]);
        vm.expectRevert(IncentiveGauge.CheckpointRequired.selector);
        gauge.getReward();

        gauge.checkpoint(50);
        gauge.checkpoint(50);

        (,, bool pendingAfter) = gauge.getExpiryQueueStatus();
        assertFalse(pendingAfter);

        vm.prank(users[0]);
        gauge.getReward();
    }

    function test_Integration_HighNFT_730Days() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        vm.stopPrank();

        vm.prank(owner);
        mockHighNFT.mint(alice, 100);
        vm.prank(alice);
        nftChecker.bindNFT(address(mockHighNFT), 100);

        vm.prank(alice);
        veLock.lock(730 days);
        assertEq(veLock.getBonus(alice), 2.5e18);
    }

    function test_Integration_FlushIdleRewards_NoStakers() public {
        vm.warp(block.timestamp + 100 days);
        gauge.checkpoint(10);

        uint256 idle = gauge.accumulatedIdleRewards();
        assertGt(idle, 0);

        uint256 revenueBefore = curToken.balanceOf(address(revenue));

        vm.prank(bob);
        gauge.flushIdleRewards();

        assertEq(gauge.accumulatedIdleRewards(), 0);
        assertEq(curToken.balanceOf(address(revenue)), revenueBefore + idle);
    }

    function test_Integration_CrossYear_EmissionRateDecay() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        vm.stopPrank();

        vm.warp(block.timestamp + 364 days);
        gauge.checkpoint(10);

        uint256 emittedBeforeBoundary = gauge.totalEmitted();

        vm.warp(block.timestamp + 2 days);
        gauge.checkpoint(10);

        uint256 emittedAfterBoundary = gauge.totalEmitted();
        uint256 delta = emittedAfterBoundary - emittedBeforeBoundary;

        uint256 totalY1 = 15_000_000 * 1e18;
        uint256 totalY2 = 12_000_000 * 1e18;

        uint256 expectedDay1 = totalY1 / 365;
        uint256 expectedDay2 = totalY2 / 365;
        uint256 expectedDelta = expectedDay1 + expectedDay2;

        assertApproxEqRel(delta, expectedDelta, 1e10);
    }

    function test_Integration_Checkpoint_NoPendingEvents() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        vm.stopPrank();

        uint256 weightBefore = gauge.totalWeight();
        uint256 emittedBefore = gauge.totalEmitted();

        gauge.checkpoint(10);

        assertEq(gauge.totalWeight(), weightBefore);

        assertApproxEqAbs(gauge.totalEmitted(), emittedBefore, 1);

        (,, bool pending) = gauge.getExpiryQueueStatus();
        assertFalse(pending);

        assertEq(gauge.lastUpdateTime(), block.timestamp);
    }

    function test_Integration_Backlog_ButAllowsPrincipalExit() public {
        uint256 userCount = 60;
        address[] memory users = new address[](userCount);

        for (uint256 i = 0; i < userCount; i++) {
            users[i] = makeAddr(string(abi.encodePacked("u", i)));
            vm.prank(owner);
            curToken.transfer(users[i], 1000 * 1e18);

            vm.startPrank(users[i]);
            curToken.approve(address(staking), type(uint256).max);
            sCURToken.approve(address(staking), type(uint256).max);
            staking.stake(1000 * 1e18);
            staking.enterGauge(1000 * 1e18);
            veLock.lock(30 days);
            vm.stopPrank();
        }

        vm.warp(block.timestamp + 31 days);
        (,, bool pendingBefore) = gauge.getExpiryQueueStatus();
        assertTrue(pendingBefore);

        address user0 = users[0];

        vm.prank(user0);
        vm.expectRevert(IncentiveGauge.CheckpointRequired.selector);
        gauge.getReward();

        vm.startPrank(user0);
        veLock.unlock();
        staking.exitGauge(1000 * 1e18);
        staking.unstake(1000 * 1e18);
        vm.stopPrank();

        assertEq(curToken.balanceOf(user0), 1000 * 1e18);

        gauge.checkpoint(50);
        (,, bool pendingAfter) = gauge.getExpiryQueueStatus();
        assertFalse(pendingAfter);
    }

    function test_Integration_NaturalExpiry_DoesNotUnlockPosition() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(30 days);
        vm.stopPrank();

        vm.warp(block.timestamp + 31 days);

        assertTrue(veLock.isLocked(alice));
        assertEq(veLock.getBonus(alice), 1e18);

        gauge.checkpoint(50);

        (, uint256 weight,,) = gauge.users(alice);
        assertEq(weight, 1000 * 1e18);
        assertTrue(veLock.isLocked(alice));

        vm.prank(alice);
        vm.expectRevert();
        staking.exitGauge(1000 * 1e18);

        vm.prank(alice);
        veLock.unlock();

        assertFalse(veLock.isLocked(alice));
        (, uint256 weightAfter,,) = gauge.users(alice);
        assertEq(weightAfter, 1000 * 1e18);
    }

    function test_Integration_TransferNFT_LockSnapshotKept_ButCannotRelock() public {
        vm.startPrank(alice);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        vm.stopPrank();

        vm.prank(owner);
        mockHighNFT.mint(alice, 1);
        vm.prank(alice);
        nftChecker.bindNFT(address(mockHighNFT), 1);

        vm.prank(alice);
        veLock.lock(730 days);
        assertEq(veLock.getBonus(alice), 2.5e18);

        (, uint256 weightBefore,,) = gauge.users(alice);
        assertEq(weightBefore, 2500 * 1e18);

        vm.prank(alice);
        mockHighNFT.transferFrom(alice, bob, 1);

        (, uint256 weightAfterTransfer,,) = gauge.users(alice);
        assertEq(weightAfterTransfer, 2500 * 1e18);

        vm.warp(block.timestamp + 10 days);
        vm.prank(alice);
        veLock.earlyUnlock();

        vm.prank(alice);
        staking.stake(500 * 1e18);

        vm.prank(alice);
        staking.enterGauge(500 * 1e18);

        vm.prank(alice);
        vm.expectRevert(veCURLock.DurationExceedsPermission.selector);
        veLock.lock(730 days);

        vm.prank(bob);
        nftChecker.bindNFT(address(mockHighNFT), 1);

        vm.startPrank(bob);
        staking.stake(1000 * 1e18);
        staking.enterGauge(1000 * 1e18);
        veLock.lock(730 days);
        vm.stopPrank();

        assertEq(veLock.getBonus(bob), 2.5e18);
    }
}
