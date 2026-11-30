// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import "../src/core/CURToken.sol";

contract CURTokenTest is Test {
    CURToken public token;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    uint256 constant TOTAL_SUPPLY = 100_000_000 * 1e18;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // ============================================
    // Setup
    // ============================================
    function setUp() public {
        vm.prank(owner);
        token = new CURToken();

        vm.label(owner, "Owner");
        vm.label(alice, "Alice");
        vm.label(bob, "Bob");
        vm.label(charlie, "Charlie");
    
    }

    // ============================================
    // Constructor Tests
    // ============================================

    function test_Constructor() public view {
        assertEq(token.name(), "CURToken");
        assertEq(token.symbol(), "CUR");
        assertEq(token.decimals(), 18);
        assertEq(token.totalSupply(), TOTAL_SUPPLY);
        assertEq(token.balanceOf(owner), TOTAL_SUPPLY);
 
    }

    // ============================================
    // Transfer Tests
    // ============================================
    function test_Transfer() public {
        uint256 supplyBefore = token.balanceOf(owner);
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        token.transfer(alice, amount);

        assertEq(token.balanceOf(owner), supplyBefore - amount);
        assertEq(token.balanceOf(alice), amount);
    }

    function test_Transfer_InsufficientBalance() public {
        uint256 amount = TOTAL_SUPPLY + 1;

        vm.prank(owner);
        vm.expectRevert();
        token.transfer(alice, amount);
    }

    function test_Transfer_ZeroAddress() public {
        uint256 amount = 6000 * 1e18;

        vm.prank(owner);
        vm.expectRevert();
        token.transfer(address(0), amount);
    }

    function test_Transfer_ZeroAmount() public {
        vm.prank(owner);
        token.transfer(alice, 0);

        assertEq(token.balanceOf(owner), TOTAL_SUPPLY);
        assertEq(token.balanceOf(alice), 0);
    }

    function test_Transfer_Event() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        vm.expectEmit(true, true, false, true);
        emit Transfer(owner, alice, amount);
        token.transfer(alice, amount);
    }

    // ============================================
    // Approve Tests
    // ============================================
    function test_Approve() public {
        uint256 amount = 5000 * 1e18;

        vm.prank(alice);
        token.approve(bob, amount);

        assertEq(token.allowance(alice, bob), amount);
    }

    function test_Approve_Event() public {
        uint256 amount = 5000 * 1e18;

        vm.expectEmit(true, true, false, true);
        emit Approval(alice, bob, amount);

        vm.prank(alice);
        token.approve(bob, amount);
    }

    function test_Approve_ZeroAmount() public {
        vm.prank(alice);
        token.approve(bob, 0);

        assertEq(token.allowance(alice, bob), 0);
    }

    // ============================================
    // TransferFrom Tests
    // ============================================

    function test_TransferFrom() public {
        uint256 amount = 1000 * 1e18;

        vm.prank(owner);
        token.transfer(alice, 4000 * 1e18);

        vm.prank(alice);
        token.approve(bob, amount);

        vm.prank(bob);
        token.transferFrom(alice, charlie, amount);

        assertEq(token.balanceOf(alice), 3000 * 1e18);
        assertEq(token.balanceOf(charlie), amount);
        assertEq(token.allowance(alice, bob), 0);
    }

    function test_TransferFrom_InsufficientAllowance() public {
        uint256 amount = 1000 * 10 ** 18;
        vm.prank(owner);
        token.transfer(alice, 4000 * 10 ** 18);

        vm.prank(bob);
        vm.expectRevert();
        token.transferFrom(alice, charlie, amount);
    }

    function test_TransferFrom_InsufficientBalance() public {
        uint256 amount = 5000 * 1e18;
        vm.prank(owner);
        token.transfer(alice, 2000 * 1e18);

        vm.prank(alice);
        token.approve(bob, amount);

        vm.prank(bob);
        vm.expectRevert();
        token.transferFrom(alice, charlie, amount);
    }

    function test_TransferFrom_ZeroAddress() public {
        uint256 amount = 5000 * 1e18;
        vm.prank(owner);
        token.transfer(alice, amount);

        vm.prank(alice);
        token.approve(bob, amount);

        vm.prank(bob);
        vm.expectRevert();
        token.transferFrom(alice, address(0), amount);
    }

   
    // ============================================
    // Edge Cases Tests
    // ============================================

    function test_EdgeCase_TransferMaxAmount() public {
        uint256 maxAmount = token.balanceOf(owner);

        vm.prank(owner);
        token.transfer(alice, maxAmount);

        assertEq(token.balanceOf(owner), 0);
        assertEq(token.balanceOf(alice), maxAmount);
    }

    function test_EdgeCase_ApproveMaxAmount() public {
        uint256 maxAmount = type(uint256).max;

        vm.prank(alice);
        token.approve(bob, maxAmount);

        assertEq(token.allowance(alice, bob), maxAmount);
    }

    // ============================================
    // Fuzz Tests
    // ============================================

    function test_Fuzz_Transfer(uint256 amount) public {
        amount = bound(amount, 1, TOTAL_SUPPLY);
        vm.prank(owner);
        token.transfer(alice, amount);

        assertEq(token.balanceOf(alice), amount);
        assertEq(token.balanceOf(owner), TOTAL_SUPPLY - amount);
    }

    function test_Fuzz_Approve(uint256 amount) public {
        amount = bound(amount, 1, TOTAL_SUPPLY);

        vm.prank(alice);
        token.approve(bob, amount);

        assertEq(token.allowance(alice, bob), amount);
    }

    function test_Fuzz_TransferFrom(uint256 amount, uint256 aliceBalance) public {
        aliceBalance = bound(aliceBalance, 1, TOTAL_SUPPLY);
        amount = bound(amount, 1, aliceBalance);

        vm.prank(owner);
        token.transfer(alice, aliceBalance);

        vm.prank(alice);
        token.approve(bob, amount);

        vm.prank(bob);
        token.transferFrom(alice, charlie, amount);

        assertEq(token.balanceOf(charlie), amount);
        assertEq(token.balanceOf(owner), TOTAL_SUPPLY - aliceBalance);
        assertEq(token.balanceOf(alice), aliceBalance - amount);
        assertEq(token.allowance(alice, bob), 0);
    }
}

