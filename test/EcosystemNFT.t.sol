// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import "../src/core/EcosystemNFT.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";

contract EcosystemNFTTest is Test {
    EcosystemNFT public nft;
    
    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public timelockMock = makeAddr("timelock");

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);

    // ============================================
    // Setup
    // ============================================
    function setUp() public {
        vm.prank(owner);
        nft = new EcosystemNFT("CUR Contributor", "CUR-C");

        vm.label(owner, "Owner");
        vm.label(alice, "Alice");
        vm.label(bob, "Bob");
        vm.label(timelockMock, "TimelockMock");
        vm.label(address(nft), "EcosystemNFT");
    }

    // ============================================
    // Constructor Tests
    // ============================================
    function test_Constructor_SetsCorrectState() public view {
        assertEq(nft.name(), "CUR Contributor");
        assertEq(nft.symbol(), "CUR-C");
        assertEq(nft.owner(), owner);
    }

    // ============================================
    //  Mint Tests
    // ============================================
    function test_Mint_Success_StartsFromOne() public {
        vm.prank(owner);
        
        vm.expectEmit(true, true, true, true);
        emit Transfer(address(0), alice, 1);
        
        nft.mint(alice);

        assertEq(nft.ownerOf(1), alice);
        assertEq(nft.balanceOf(alice), 1);
    }

    function test_Mint_IncrementsTokenId() public {
        vm.startPrank(owner);
        nft.mint(alice);
        nft.mint(bob);
        nft.mint(alice);
        vm.stopPrank();

        assertEq(nft.ownerOf(1), alice);
        assertEq(nft.ownerOf(2), bob);
        assertEq(nft.ownerOf(3), alice);
        
        assertEq(nft.balanceOf(alice), 2);
        assertEq(nft.balanceOf(bob), 1);
    }

    function test_Mint_RevertsWhenNotOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        nft.mint(alice);
    }

    // ============================================
    // TransferOwnership Tests
    // ============================================
    function test_TransferOwnership_AllowsNewOwnerToMint() public {
        vm.prank(owner);
        nft.transferOwnership(timelockMock);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        nft.mint(alice);

        vm.prank(timelockMock);
        nft.mint(bob);
        
        assertEq(nft.ownerOf(1), bob);
    }

    // ============================================
    // Transfer Tests
    // ============================================
    function test_Transfer_NFT_WorksNormally() public {
        vm.prank(owner);
        nft.mint(alice);
        assertEq(nft.ownerOf(1), alice);

        vm.prank(alice);
        nft.transferFrom(alice, bob, 1);

        assertEq(nft.ownerOf(1), bob);
        assertEq(nft.balanceOf(alice), 0);
        assertEq(nft.balanceOf(bob), 1);
    }
}