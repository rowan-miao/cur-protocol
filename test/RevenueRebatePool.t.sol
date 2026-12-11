// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import "../src/core/CURToken.sol";
import "../src/core/sCUR.sol";
import "../src/core/CURStaking.sol";
import "../src/modules/RevenueRebatePool.sol";

// ============================================
// Mock Contracts
// ============================================

contract MockIncentiveGauge {
    IsCUR public sCURToken;

    constructor(address _sCURToken) {
        sCURToken = IsCUR(_sCURToken);
    }

    function deposit(address user, uint256 amount) external { }

    function withdraw(address user, uint256 amount) external {
        sCURToken.transfer(user, amount);
    }

    function getUserAmount(address) external pure returns (uint256) {
        return 0;
    }

    function gaugeEmergencyWithdraw(address user) external { }

    function emergencyClearReward(address user) external { }
}

contract MockVeCURLock {
    mapping(address => bool) public locked;

    function setLocked(address user, bool _locked) external {
        locked[user] = _locked;
    }

    function isLocked(address user) external view returns (bool) {
        return locked[user];
    }
}

contract RevenueRebatePoolTest is Test {
    CURToken public curToken;
    sCUR public sCURToken;
    RevenueRebatePool public revenue;
    MockIncentiveGauge public gauge;
    MockVeCURLock public veLock;
    CURStaking public staking;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    uint256 public constant PRECISION = 1e18;
    uint256 public constant DEFAULT_THRESHOLD = 1000 * 1e18;
    uint256 internal baseSnapshot;

    event RevenueDeposited(address indexed user, uint256 amount);
    event RevenueInjected(uint256 amount);
    event RevenueInjectedAll(uint256 amount);
    event ThresholdUpdated(uint256 oldThreshold, uint256 newThreshold);
    event UnallocatedEmissionRecorded(uint256 amount);
    event GaugeUpdated(address indexed oldGauge, address indexed newGauge);

    // ============================================
    // Setup
    // ============================================
    function setUp() public {
        vm.startPrank(owner);

        curToken = new CURToken();
        sCURToken = new sCUR(address(curToken), address(0));
        gauge = new MockIncentiveGauge(address(sCURToken));
        veLock = new MockVeCURLock();

        staking = new CURStaking(address(curToken), address(sCURToken), address(gauge), address(veLock), address(0));

        revenue = new RevenueRebatePool(address(curToken), address(sCURToken), address(staking));

        staking.setRevenueRebatePool(address(revenue));
        revenue.setGauge(address(gauge));

        sCURToken.addMinter(address(staking));
        sCURToken.addMinter(address(revenue));

        curToken.transfer(alice, 10_000 * 1e18);
        curToken.transfer(bob, 10_000 * 1e18);
        curToken.transfer(charlie, 10_000 * 1e18);

        vm.stopPrank();

        vm.deal(owner, 100 ether);
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        vm.deal(charlie, 100 ether);

        vm.prank(alice);
        curToken.approve(address(revenue), type(uint256).max);
        vm.prank(bob);
        curToken.approve(address(revenue), type(uint256).max);
        vm.prank(charlie);
        curToken.approve(address(revenue), type(uint256).max);

        vm.prank(alice);
        curToken.approve(address(staking), type(uint256).max);

        vm.label(address(curToken), "CURToken");
        vm.label(address(sCURToken), "sCURToken");
        vm.label(address(staking), "CURStaking");
        vm.label(address(revenue), "RevenueRebatePool");
        vm.label(address(gauge), "MockGauge");
        vm.label(address(veLock), "MockVeLock");
        vm.label(owner, "Owner");
        vm.label(alice, "Alice");
        vm.label(bob, "Bob");
        vm.label(charlie, "Charlie");

        baseSnapshot = vm.snapshotState();
    }

    // ============================================
    // Constructor Tests
    // ============================================

    function test_constructor_SetsCorrectState() public view {
        assertEq(address(revenue.curToken()), address(curToken));
        assertEq(address(revenue.sCURToken()), address(sCURToken));
        assertEq(revenue.totalUnallocatedEmission(), 0);
        assertEq(revenue.threshold(), DEFAULT_THRESHOLD);
        assertEq(revenue.owner(), owner);
    }

    function test_constructor_RevertsWhenCurTokenZero() public {
        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.ZeroAddress.selector);
        new RevenueRebatePool(address(0), address(sCURToken), address(staking));
    }

    function test_constructor_RevertsWhenSCURZero() public {
        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.ZeroAddress.selector);
        new RevenueRebatePool(address(curToken), address(0), address(staking));
    }

    function test_Constructor_RevertsWhenCurStakingZero() public {
        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.ZeroAddress.selector);
        new RevenueRebatePool(address(curToken), address(sCURToken), address(0));
    }

    // ============================================
    // DepositRevenue Tests
    // ============================================

    function test_depositRevenue_Success() public {
        uint256 amount = 1000 * 1e18;

        uint256 beforeBalance = curToken.balanceOf(address(revenue));

        vm.prank(alice);
        revenue.depositRevenue(amount);

        assertEq(curToken.balanceOf(address(revenue)), beforeBalance + amount);
    }

    function test_depositRevenue_Event() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(alice);
        vm.expectEmit(true, false, false, true);
        emit RevenueDeposited(alice, amount);
        revenue.depositRevenue(amount);
    }

    function test_depositRevenue_ZeroAmount() public {
        vm.prank(alice);
        vm.expectRevert(RevenueRebatePool.ZeroAmount.selector);
        revenue.depositRevenue(0);
    }

    function test_depositRevenue_MultipleDeposits() public {
        uint256 amount1 = 500 * 1e18;
        uint256 amount2 = 300 * 1e18;

        vm.prank(alice);
        revenue.depositRevenue(amount1);

        vm.prank(bob);
        revenue.depositRevenue(amount2);
        assertEq(curToken.balanceOf(address(revenue)), amount1 + amount2);
    }

    // ============================================
    // RecordUnallocatedEmission Tests
    // ============================================
    function test_recordUnallocatedEmission_success() public {
        uint256 amount = 500 * 1e18;

        vm.prank(address(gauge));
        revenue.recordUnallocatedEmission(amount);

        assertEq(revenue.totalUnallocatedEmission(), amount);
    }

    function test_RecordUnallocatedEmission_Event() public {
        uint256 amount = 500 * 1e18;

        vm.prank(address(gauge));
        vm.expectEmit(false, false, false, true);
        emit UnallocatedEmissionRecorded(amount);
        revenue.recordUnallocatedEmission(amount);
    }

    function test_RecordUnallocatedEmission_Unauthorized() public {
        vm.prank(alice);
        vm.expectRevert(RevenueRebatePool.Unauthorized.selector);
        revenue.recordUnallocatedEmission(500 * 1e18);
    }

    function test_RecordUnallocatedEmission_ZeroAmount() public {
        vm.prank(address(gauge));
        vm.expectRevert(RevenueRebatePool.ZeroAmount.selector);
        revenue.recordUnallocatedEmission(0);
    }

    function test_RecordUnallocatedEmission_Multiple() public {
        uint256 amount1 = 500 * 1e18;
        uint256 amount2 = 300 * 1e18;

        vm.prank(address(gauge));
        revenue.recordUnallocatedEmission(amount1);

        vm.prank(address(gauge));
        revenue.recordUnallocatedEmission(amount2);

        assertEq(revenue.totalUnallocatedEmission(), amount1 + amount2);
    }

    // ============================================
    // InjectToSCUR Tests
    // ============================================

    function test_injectToSCUR_Success() public {
        uint256 depositAmount = 1000 * 1e18;
        uint256 injectAmount = 500 * 1e18;

        vm.prank(alice);
        staking.stake(depositAmount);

        vm.prank(alice);
        revenue.depositRevenue(depositAmount);

        uint256 beforeRate = sCURToken.getExchangeRate();
        uint256 beforeStakingBalance = curToken.balanceOf(address(staking));
        uint256 beforeUnderlying = sCURToken.totalUnderlying();

        vm.prank(owner);
        revenue.injectToSCUR(injectAmount);

        assertGt(sCURToken.getExchangeRate(), beforeRate);
        assertEq(curToken.balanceOf(address(staking)), beforeStakingBalance + injectAmount);
        assertEq(curToken.balanceOf(address(revenue)), depositAmount - injectAmount);
        assertEq(sCURToken.totalUnderlying(), beforeUnderlying + injectAmount);
    }

    function test_injectToSCUR_Event() public {
        uint256 depositAmount = 1000 * 1e18;
        uint256 injectAmount = 500 * 1e18;

        vm.prank(alice);
        staking.stake(depositAmount);

        vm.prank(alice);
        revenue.depositRevenue(depositAmount);

        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit RevenueInjected(injectAmount);
        revenue.injectToSCUR(injectAmount);
    }

    function test_injectToSCUR_ZeroAmount() public {
        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.ZeroAmount.selector);
        revenue.injectToSCUR(0);
    }

    function test_InjectToSCUR_NoSCURSupply() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(alice);
        revenue.depositRevenue(amount);

        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.NoSCURSupply.selector);
        revenue.injectToSCUR(amount);
    }

    function test_injectToSCUR_InsufficientBalance() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(alice);
        staking.stake(amount);

        vm.prank(alice);
        revenue.depositRevenue(amount);

        vm.prank(address(revenue));
        curToken.transfer(owner, amount);

        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.InsufficientBalance.selector);
        revenue.injectToSCUR(amount);
    }

    function test_InjectToSCUR_NotOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        revenue.injectToSCUR(1000 * 1e18);
    }

    // ============================================
    // InjectAll Tests
    // ============================================

    function test_injectAll_Success() public {
        uint256 depositAmount = 1000 * 1e18;

        vm.prank(alice);
        staking.stake(depositAmount);

        vm.prank(alice);
        revenue.depositRevenue(depositAmount);

        uint256 beforeRate = sCURToken.getExchangeRate();
        uint256 beforeStakingBalance = curToken.balanceOf(address(staking));

        vm.prank(owner);
        revenue.injectAll();

        assertEq(curToken.balanceOf(address(revenue)), 0);
        assertEq(curToken.balanceOf(address(staking)), beforeStakingBalance + depositAmount);
        assertGt(sCURToken.getExchangeRate(), beforeRate);
    }

    function test_injectAll_Event() public {
        uint256 depositAmount = 1000 * 1e18;

        vm.prank(alice);
        staking.stake(depositAmount);

        vm.prank(alice);
        revenue.depositRevenue(depositAmount);

        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit RevenueInjectedAll(depositAmount);
        revenue.injectAll();
    }

    function test_injectAll_BelowThreshold() public {
        uint256 depositAmount = 500 * 1e18;

        vm.prank(alice);
        staking.stake(depositAmount);

        vm.prank(alice);
        revenue.depositRevenue(depositAmount);

        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.BelowThreshold.selector);
        revenue.injectAll();
    }

    function test_InjectAll_NotOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        revenue.injectAll();
    }

    // ============================================
    // SetThreshold Tests
    // ============================================
    function test_setNewthreshold_Success() public {
        uint256 newThreshold = 500 * 1e18;

        vm.prank(owner);
        revenue.setNewthreshold(newThreshold);

        assertEq(revenue.threshold(), newThreshold);
    }

    function test_setNetThreshold_Event() public {
        uint256 oldThreshold = revenue.threshold();
        uint256 newThreshold = 2000 * 1e18;

        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit ThresholdUpdated(oldThreshold, newThreshold);
        revenue.setNewthreshold(newThreshold);
    }

    function test_setNewthreshold_NotOwner() public {
        uint256 newThreshold = 500 * 1e18;

        vm.prank(alice);
        vm.expectRevert();
        revenue.setNewthreshold(newThreshold);
    }

    // ============================================
    // SetGauge Tests
    // ============================================

    function test_SetGauge_Success() public {
        vm.prank(owner);
        RevenueRebatePool newPool = new RevenueRebatePool(address(curToken), address(sCURToken), address(staking));

        address newGauge = makeAddr("newGauge");

        vm.prank(owner);
        vm.expectEmit(true, true, false, true);
        emit GaugeUpdated(address(0), newGauge);
        newPool.setGauge(newGauge);

        assertEq(address(newPool.gauge()), newGauge);
    }

    function test_SetGauge_ZeroAddress() public {
        vm.prank(owner);
        RevenueRebatePool newPool = new RevenueRebatePool(address(curToken), address(sCURToken), address(staking));

        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.ZeroAddress.selector);
        newPool.setGauge(address(0));
    }

    function test_SetGauge_NotOwner() public {
        vm.prank(owner);
        RevenueRebatePool newPool = new RevenueRebatePool(address(curToken), address(sCURToken), address(staking));

        vm.prank(alice);
        vm.expectRevert();
        newPool.setGauge(makeAddr("newGauge"));
    }

    function test_SetGauge_SelfAddress() public {
        vm.prank(owner);
        RevenueRebatePool newPool = new RevenueRebatePool(address(curToken), address(sCURToken), address(staking));
        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.InvalidAddress.selector);
        newPool.setGauge(address(newPool));
    }

    function test_SetGauge_RevertAlreadySet() public {
        address newGauge = makeAddr("newGauge");

        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.AlreadySet.selector);
        revenue.setGauge(newGauge);
    }

    // ============================================
    // GetContractBalance Tests
    // ============================================
    function test_GetContractBalance() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(alice);
        revenue.depositRevenue(amount);

        assertEq(revenue.getContractBalance(), amount);
    }

    // ============================================
    // Pause Tests
    // ============================================

    function test_pause_Success() public {
        vm.prank(owner);
        revenue.pause();

        assertTrue(revenue.paused());
    }

    function test_Guardian_CanPauseButCannotUnpause() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        vm.prank(owner);
        revenue.setGuardian(alice);

        vm.prank(alice);
        revenue.pause();
        assertTrue(revenue.paused());

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        revenue.unpause();

        vm.prank(owner);
        revenue.unpause();
        assertFalse(revenue.paused());

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(RevenueRebatePool.Unauthorized.selector));
        revenue.pause();

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob));
        revenue.unpause();
    }

    function test_unpause_Success() public {
        vm.prank(owner);
        revenue.pause();

        vm.prank(owner);
        revenue.unpause();

        assertFalse(revenue.paused());
    }

    function test_Pause_FailsIfNotOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        revenue.pause();
    }

    function test_Unpause_FailsIfNotOwner() public {
        vm.prank(owner);
        revenue.pause();

        vm.prank(alice);
        vm.expectRevert();
        revenue.unpause();
    }

    function test_DepositRevenue_WhenPaused() public {
        vm.prank(owner);
        revenue.pause();

        vm.prank(alice);
        vm.expectRevert();
        revenue.depositRevenue(1000 * 1e18);
    }

    function test_InjectToSCUR_WhenPaused() public {
        vm.prank(owner);
        revenue.pause();

        vm.prank(owner);
        vm.expectRevert();
        revenue.injectToSCUR(500 * 1e18);
    }

    // ============================================
    // Edge Case Tests
    // ============================================

    function test_EdgeCase_DepositAndInjectSameAmount() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(alice);
        staking.stake(amount);

        vm.prank(alice);
        revenue.depositRevenue(amount);

        vm.prank(owner);
        revenue.injectToSCUR(amount);

        assertEq(curToken.balanceOf(address(revenue)), 0);
        assertEq(revenue.getContractBalance(), 0);
        assertEq(curToken.balanceOf(address(staking)), amount * 2);
    }

    function test_EdgeCase_ExactlyAtThreshold() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(alice);
        staking.stake(amount);

        vm.prank(alice);
        revenue.depositRevenue(amount);

        vm.prank(owner);
        revenue.injectAll();

        assertEq(curToken.balanceOf(address(revenue)), 0);
    }

    function test_EdgeCase_ZeroThreshold() public {
        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.InvalidThreshold.selector);
        revenue.setNewthreshold(0);
    }

    function test_EdgeCase_InjectPartialThenInjectAll() public {
        uint256 amount = 2000 * 1e18;
        vm.prank(alice);
        staking.stake(amount);

        vm.prank(alice);
        revenue.depositRevenue(amount);

        vm.prank(owner);
        revenue.injectToSCUR(800 * 1e18);
        assertEq(curToken.balanceOf(address(revenue)), 1200 * 1e18);

        vm.prank(owner);
        revenue.injectAll();
        assertEq(curToken.balanceOf(address(revenue)), 0);
    }

    function test_EdgeCase_MultipleDepositsAndInjections() public {
        vm.prank(alice);
        staking.stake(1000 * 1e18);

        for (uint256 i = 0; i < 5; i++) {
            uint256 depositAmount = 200 * 1e18;
            uint256 injectAmount = 100 * 1e18;

            vm.prank(alice);
            revenue.depositRevenue(depositAmount);

            vm.prank(owner);
            revenue.injectToSCUR(injectAmount);
        }

        assertEq(curToken.balanceOf(address(revenue)), 500 * 1e18);
    }

    function test_EdgeCase_ChangeThresholdAfterDeposit() public {
        uint256 amount = 600 * 1e18;
        vm.prank(alice);
        staking.stake(amount);

        vm.prank(alice);
        revenue.depositRevenue(amount);

        vm.prank(owner);
        vm.expectRevert(RevenueRebatePool.BelowThreshold.selector);
        revenue.injectAll();

        vm.prank(owner);
        revenue.setNewthreshold(500 * 1e18);

        vm.prank(owner);
        revenue.injectAll();
        assertEq(curToken.balanceOf(address(revenue)), 0);
    }

    // ============================================
    // Fuzz Tests
    // ============================================

    function test_Fuzz_DepositRevenue(uint256 amount) public {
        amount = bound(amount, 1, 10_000 * 1e18);
        uint256 beforeRevenueBalance = curToken.balanceOf(address(revenue));

        vm.prank(alice);
        revenue.depositRevenue(amount);

        assertEq(curToken.balanceOf(address(revenue)), beforeRevenueBalance + amount);
    }

    function test_Fuzz_InjectToSCUR(uint256 depositAmount, uint256 injectAmount) public {
        address user = makeAddr("fuzzUser");
        depositAmount = bound(depositAmount, 1e12, 10_000 * 1e18);
        injectAmount = bound(injectAmount, 1, depositAmount);

        vm.prank(owner);
        curToken.transfer(user, depositAmount * 2);

        vm.prank(user);
        curToken.approve(address(staking), type(uint256).max);
        vm.prank(user);
        curToken.approve(address(revenue), type(uint256).max);

        vm.prank(user);
        staking.stake(depositAmount);

        vm.prank(user);
        revenue.depositRevenue(depositAmount);

        uint256 beforeRevenueBalance = curToken.balanceOf(address(revenue));

        vm.prank(owner);
        revenue.injectToSCUR(injectAmount);

        assertEq(curToken.balanceOf(address(revenue)), beforeRevenueBalance - injectAmount);
    }
}
