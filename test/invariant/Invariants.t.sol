// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import "./Handler.sol";
import "../../src/core/CURToken.sol";
import "../../src/core/sCUR.sol";
import "../../src/core/CURStaking.sol";
import "../../src/modules/veCURLock.sol";
import "../../src/modules/NFTChecker.sol";
import "../../src/modules/IncentiveGauge.sol";
import "../../src/modules/RevenueRebatePool.sol";

contract InvariantsTest is Test {
    CURToken public curToken;
    sCUR public sCURToken;
    CURStaking public staking;
    veCURLock public veLock;
    IncentiveGauge public gauge;
    RevenueRebatePool public revenue;
    NFTChecker public nftChecker;

    MockERC721 public mockMidNFT;
    MockERC721 public mockHighNFT;

    Handler public handler;

    address public owner;
    address public alice;
    address public bob;
    address public charlie;

    function setUp() public {
        owner = makeAddr("owner");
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

        mockMidNFT = new MockERC721();
        mockHighNFT = new MockERC721();

        nftChecker.addWhiteListedContract(address(mockMidNFT), 1);
        nftChecker.addWhiteListedContract(address(mockHighNFT), 2);

        sCURToken.setIncentiveGauge(address(gauge));
        sCURToken.setCurStaking(address(staking));

        nftChecker.setVeLock(address(veLock));

        staking.setGauge(address(gauge));
        staking.setVeLock(address(veLock));
        staking.setRevenueRebatePool(address(revenue));

        veLock.setIncentiveGauge(address(gauge));
        veLock.setCurStaking(address(staking));

        revenue.setGauge(address(gauge));
        curToken.transfer(address(gauge), 40_000_000 * 1e18);

        vm.stopPrank();

        handler = new Handler(
            curToken, sCURToken, staking, veLock, gauge, revenue, nftChecker, mockMidNFT, mockHighNFT, owner
        );

        vm.prank(owner);
        curToken.transfer(address(handler), 10_000_000 * 1e18);

        targetContract(address(handler));
    }

    function invariant_UnderlyingMatchesStakingBalance() public view {
        assertEq(sCURToken.totalUnderlying(), curToken.balanceOf(address(staking)));
    }

    function invariant_TotalEmittedNeverExceedsCap() public view {
        assertLe(gauge.totalEmitted(), 40_000_000 * 1e18);
    }

    function invariant_TotalWeightEqualsSum() public view {
        uint256 sumWeights = 0;
        uint256 length = handler.actorsLength();
        (,, bool hasPending) = gauge.getExpiryQueueStatus();
        if (hasPending) return;

        for (uint256 i = 0; i < length; i++) {
            address actor = handler.getActor(i);
            (, uint256 weight,,) = gauge.users(actor);
            sumWeights += weight;
        }

        assertEq(gauge.totalWeight(), sumWeights);
    }

    function invariant_TotalEmittedNeverExceedsTimeUpperBound() public view {
        uint256 elapsed = block.timestamp - gauge.startTime();
        uint256 maxRate = gauge.ALLOCATION_Y1() / gauge.YEAR();
        uint256 maxTheoreticalEmission = elapsed * maxRate;

        assertLe(gauge.totalEmitted(), maxTheoreticalEmission + 1e18);
    }

    function invariant_LastUpdateTimeNotInFuture() public view {
        assertLe(gauge.lastUpdateTime(), block.timestamp);
        assertGe(gauge.lastUpdateTime(), gauge.startTime());
    }

    function invariant_RewardPerTokenMonotonic() public view {
        assertFalse(handler.rptMonotonicViolation());
        assertGe(gauge.rewardPerToken(), handler.lastRPT());
    }

    function invariant_UserRPTNeverExceedsGlobalRPT() public view {
        uint256 globalRPT = gauge.rewardPerToken();
        uint256 length = handler.actorsLength();

        for (uint256 i = 0; i < length; i++) {
            address actor = handler.getActor(i);
            (,, uint256 paid,) = gauge.users(actor);
            assertLe(paid, globalRPT);
        }
    }

    function invariant_GaugeBalanceCoversPendingRewards() public view {
        uint256 totalPending = 0;
        uint256 length = handler.actorsLength();

        for (uint256 i = 0; i < length; i++) {
            address actor = handler.getActor(i);
            totalPending += gauge.getPendingReward(actor);
        }

        uint256 idle = gauge.accumulatedIdleRewards();

        assertGe(curToken.balanceOf(address(gauge)), totalPending + idle);
    }

    function invariant_SCURSupplyMatchesHolders() public view {
        uint256 actorCount = handler.actorsLength();
        uint256 sum = sCURToken.balanceOf(address(gauge)) + sCURToken.balanceOf(address(staking))
            + sCURToken.balanceOf(address(revenue));

        for (uint256 i = 0; i < actorCount; i++) {
            address actor = handler.getActor(i);
            sum += sCURToken.balanceOf(actor);
        }

        assertEq(sCURToken.totalSupply(), sum);
    }

    function invariant_UserAccountingMatchesPosition() public view {
        uint256 length = handler.actorsLength();
        for (uint256 i = 0; i < length; i++) {
            address actor = handler.getActor(i);
            (uint256 userAmount, uint256 userWeight,,) = gauge.users(actor);
            uint256 positionId = gauge.currentPositionId(actor);
            if (positionId == 0) {
                assertEq(userAmount, 0);
                assertEq(userWeight, 0);
                continue;
            }

            (uint256 positionAmount, uint256 positionWeight,,,,, bool isClosed) = gauge.positions(actor, positionId);
            if (isClosed) {
                assertEq(userAmount, 0);
                assertEq(userWeight, 0);
            } else {
                assertLe(userAmount, positionAmount);
                assertEq(userWeight, positionWeight);
            }
        }
    }

    function invariant_NoLeakedSCURInGauge() public view {
        uint256 gaugeSCURBalance = sCURToken.balanceOf(address(gauge));
        uint256 sumUserAmounts = 0;

        uint256 length = handler.actorsLength();
        for (uint256 i = 0; i < length; i++) {
            address actor = handler.getActor(i);
            (uint256 amount,,,) = gauge.users(actor);
            sumUserAmounts += amount;
        }

        assertEq(gaugeSCURBalance, sumUserAmounts);
    }

    function invariant_LockedUserAmountMatchesVeLock() public view {
        uint256 length = handler.actorsLength();

        for (uint256 i = 0; i < length; i++) {
            address actor = handler.getActor(i);
            (uint256 lockAmount,,,, bool isLocked) = veLock.locks(actor);

            if (!isLocked) continue;
            (uint256 gaugeAmount,,,) = gauge.users(actor);
            assertEq(gaugeAmount, lockAmount);
        }
    }

    function invariant_ExpiredLockWeightIsBase() public view {
        (,, bool hasPending) = gauge.getExpiryQueueStatus();
        if (hasPending) return;

        uint256 length = handler.actorsLength();
        for (uint256 i = 0; i < length; i++) {
            address actor = handler.getActor(i);
            uint256 positionId = gauge.currentPositionId(actor);
            if (positionId == 0) continue;

            (
                uint256 accountedAmount,
                uint256 accountedWeight,
                uint256 lockEndTime,,,
                bool isBoostEnded,
                bool isClosed
            ) = gauge.positions(actor, positionId);
            if (isClosed) continue;
            if (lockEndTime == 0) continue;
            if (block.timestamp <= lockEndTime) continue;
            if (!isBoostEnded) continue;

            (uint256 amount, uint256 weight,,) = gauge.users(actor);
            assertEq(amount, accountedAmount);
            assertEq(weight, accountedWeight);
            assertEq(weight, amount);
        }
    }

    function invariant_TotalLockedMatchesSum() public view {
        uint256 length = handler.actorsLength();
        uint256 sum;
        for (uint256 i = 0; i < length; i++) {
            (uint256 amount,,,, bool isLocked) = veLock.locks(handler.getActor(i));
            if (isLocked) sum += amount;
        }
        assertEq(veLock.totalLocked(), sum);
    }
}
