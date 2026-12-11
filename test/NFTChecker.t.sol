// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import "../src/modules/NFTChecker.sol";
import "@openzeppelin/contracts/token/ERC721/ERC721.sol";

contract MockERC721 is ERC721 {
    constructor(string memory _name, string memory _symbol) ERC721(_name, _symbol) { }

    function mint(address to, uint256 tokenId) external {
        _safeMint(to, tokenId);
    }
}

contract MockVeCURLock {
    mapping(address => bool) locks;

    function setLocked(address user, bool locked) external {
        locks[user] = locked;
    }

    function isLocked(address user) external view returns (bool) {
        return locks[user];
    }
}

contract NFTCheckerTest is Test {
    NFTChecker public nftChecker;
    MockVeCURLock public mockVeLock;
    MockERC721 public midNFT;
    MockERC721 public highNFT;
    MockERC721 public otherNFT;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public charlie = makeAddr("charlie");

    uint8 public constant TIER_NONE = 0;
    uint8 public constant TIER_MID = 1;
    uint8 public constant TIER_HIGH = 2;

    event ContractWhiteListed(address indexed nftContract, uint8 tier);
    event ContractRemoved(address indexed nftContract);
    event NFTBound(address indexed user, address indexed nftContract, uint256 tokenId, uint8 tier);
    event NFTUnbound(address indexed user, address indexed nftContract, uint256 tokenId, uint8 tier);
    event VeLockUpdated(address indexed oldVeLock, address indexed newVeLock);

    // ============================================
    // Setup
    // ============================================
    function setUp() public {
        vm.startPrank(owner);

        mockVeLock = new MockVeCURLock();
        nftChecker = new NFTChecker(address(mockVeLock));

        midNFT = new MockERC721("Intermediate NFT", "IMID");
        highNFT = new MockERC721("Advanced NFT", "ADV");
        otherNFT = new MockERC721("Other NFT", "OTHER");

        nftChecker.addWhiteListedContract(address(midNFT), TIER_MID);
        nftChecker.addWhiteListedContract(address(highNFT), TIER_HIGH);

        midNFT.mint(alice, 1);
        midNFT.mint(alice, 2);
        highNFT.mint(alice, 100);
        highNFT.mint(alice, 101);
        otherNFT.mint(alice, 999);

        vm.stopPrank();
    }

    // ============================================
    // Constructor Tests
    // ============================================

    function test_Constructor_SetsOwner() public view {
        assertEq(nftChecker.owner(), owner);
    }

    function test_Constructor_InitialState() public view {
        assertEq(address(nftChecker.veLock()), address(mockVeLock));
        assertTrue(nftChecker.isWhitelisted(address(midNFT)));
        assertTrue(nftChecker.isWhitelisted(address(highNFT)));
        assertEq(nftChecker.contractTiers(address(midNFT)), TIER_MID);
        assertEq(nftChecker.contractTiers(address(highNFT)), TIER_HIGH);
    }

    // ============================================
    // AddWhiteListedContract Tests
    // ============================================

    function test_addWhiteListedContract_Success() public {
        address newNFT = address(new MockERC721("New", "NEW"));

        vm.prank(owner);
        nftChecker.addWhiteListedContract(newNFT, TIER_MID);

        assertTrue(nftChecker.isWhitelisted(address(newNFT)));
        assertEq(nftChecker.contractTiers(newNFT), TIER_MID);
    }

    function test_addWhiteListedContract_Event() public {
        address newNFT = address(new MockERC721("New", "NEW"));

        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit ContractWhiteListed(newNFT, TIER_HIGH);
        nftChecker.addWhiteListedContract(newNFT, TIER_HIGH);
    }

    function test_addWhiteListedContract_NotOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        nftChecker.addWhiteListedContract(address(otherNFT), TIER_MID);
    }

    function test_addWhiteListedContract_ZeroAddress() public {
        vm.prank(owner);
        vm.expectRevert(NFTChecker.ZeroAddress.selector);
        nftChecker.addWhiteListedContract(address(0), TIER_MID);
    }

    function test_addWhiteListedContract_InvalidTier() public {
        vm.prank(owner);
        vm.expectRevert(NFTChecker.InvalidTier.selector);
        nftChecker.addWhiteListedContract(address(otherNFT), 99);
    }

    // ============================================
    // RemoveWhiteListedContract Tests
    // ============================================

    function test_removeWhiteListedContract_success() public {
        address newNFT = address(new MockERC721("New", "NEW"));

        vm.prank(owner);
        nftChecker.addWhiteListedContract(address(newNFT), TIER_MID);

        vm.prank(owner);
        nftChecker.removeWhiteListedContract(address(newNFT));

        assertFalse(nftChecker.isWhitelisted(address(newNFT)));
        assertEq(nftChecker.contractTiers(newNFT), TIER_NONE);
    }

    function test_removeWhiteListedContract_Event() public {
        address newNFT = address(new MockERC721("New", "NEW"));

        vm.prank(owner);
        nftChecker.addWhiteListedContract(address(newNFT), TIER_MID);

        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit ContractRemoved(address(newNFT));
        nftChecker.removeWhiteListedContract(address(newNFT));
    }

    function test_removeWhiteListedContract_NotOwner() public {
        vm.prank(owner);
        nftChecker.addWhiteListedContract(address(otherNFT), TIER_MID);

        vm.prank(alice);
        vm.expectRevert();
        nftChecker.removeWhiteListedContract(address(otherNFT));
    }

    function test_removeWhiteListedContract_NotWhitelisted() public {
        vm.prank(owner);
        vm.expectRevert(NFTChecker.NotWhitelisted.selector);
        nftChecker.removeWhiteListedContract(address(otherNFT));
    }

    // ============================================
    // VerifyOwnership Tests
    // ============================================
    function test_verifyOwnership_ReturnsTrueWhenOwner() public view {
        assertTrue(nftChecker.verifyOwnership(alice, address(midNFT), 1));
        assertTrue(nftChecker.verifyOwnership(alice, address(highNFT), 100));
    }

    function test_verifyOwnership_ReturnsFalseWhenNotOwner() public view {
        assertFalse(nftChecker.verifyOwnership(bob, address(midNFT), 1));
        assertFalse(nftChecker.verifyOwnership(bob, address(midNFT), 2));
    }

    function test_verifyOwnership_ReturnsFalseWhenNotWhitelisted() public view {
        assertFalse(nftChecker.verifyOwnership(alice, address(otherNFT), 999));
    }

    // ============================================
    // BindNFT Tests
    // ============================================

    function test_bindNFT_Success() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 101);

        (uint256 tokenId, address nftContract, uint64 bindTime, bool isBound) = nftChecker.userBindings(alice);

        assertEq(tokenId, 101);
        assertEq(nftContract, address(highNFT));
        assertEq(bindTime, uint64(block.timestamp));
        assertTrue(isBound);
        assertEq(nftChecker.nftBoundUser(address(highNFT), 101), alice);
    }

    function test_bindNFT_Event() public {
        vm.prank(alice);
        vm.expectEmit(true, true, false, false);
        emit NFTBound(alice, address(highNFT), 101, TIER_HIGH);
        nftChecker.bindNFT(address(highNFT), 101);
    }

    function test_bindNFT_NotWhitelisted() public {
        vm.prank(alice);
        vm.expectRevert(NFTChecker.NotWhitelisted.selector);
        nftChecker.bindNFT(address(otherNFT), 999);
    }

    function test_bindNFT_PositionLocked() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), 1);

        mockVeLock.setLocked(alice, true);

        vm.prank(alice);
        midNFT.transferFrom(alice, bob, 1);

        vm.prank(alice);
        vm.expectRevert(NFTChecker.PositionLocked.selector);
        nftChecker.bindNFT(address(highNFT), 100);
    }

    function test_bindNFT_NotOwner() public {
        vm.prank(bob);
        vm.expectRevert(NFTChecker.NotOwner.selector);
        nftChecker.bindNFT(address(highNFT), 101);
    }

    // ============================================
    // UnbindNFT Tests
    // ============================================

    function test_unbindNFT_Success() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 101);

        vm.prank(alice);
        nftChecker.unbindNFT();

        (,,, bool isBound) = nftChecker.userBindings(alice);

        assertFalse(isBound);
        assertEq(nftChecker.nftBoundUser(address(highNFT), 101), address(0));
    }

    function test_unbindNFT_Event() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 101);

        vm.prank(alice);
        vm.expectEmit(true, false, false, true);
        emit NFTUnbound(alice, address(highNFT), 101, TIER_HIGH);
        nftChecker.unbindNFT();
    }

    function test_unbindNFT_NotBound() public {
        vm.prank(alice);
        vm.expectRevert(NFTChecker.NotBound.selector);
        nftChecker.unbindNFT();
    }

    function test_unbindNFT_whenLocked() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 101);

        mockVeLock.setLocked(alice, true);

        vm.prank(alice);
        vm.expectRevert(NFTChecker.PositionLocked.selector);
        nftChecker.unbindNFT();
    }

    function test_Unbind_AfterWhitelistRemoved_DoesNotRevert() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), 1);
        assertTrue(nftChecker.isUserBound(alice));

        vm.prank(owner);
        nftChecker.removeWhiteListedContract(address(midNFT));

        assertEq(nftChecker.getUserTier(alice), TIER_NONE);

        vm.prank(alice);
        nftChecker.unbindNFT();

        (,,, bool isBound) = nftChecker.userBindings(alice);
        assertFalse(isBound);
    }

    // ============================================
    // GetNFTTier Tests
    // ============================================
    function test_GetNFTTier_ReturnsTierForWhitelisted() public view {
        assertEq(nftChecker.contractTiers(address(midNFT)), TIER_MID);
        assertEq(nftChecker.contractTiers(address(highNFT)), TIER_HIGH);
    }

    function test_GetNFTTier_ReturnsNoneForNonWhitelisted() public view {
        assertEq(nftChecker.contractTiers(address(otherNFT)), TIER_NONE);
    }

    // ============================================
    // IsWhitelisted Tests
    // ============================================

    function test_IsWhitelisted_ReturnsTrueForWhitelisted() public view {
        assertTrue(nftChecker.isWhitelisted(address(midNFT)));
        assertTrue(nftChecker.isWhitelisted(address(highNFT)));
    }

    function test_IsWhitelisted_ReturnsFalseForNonWhitelisted() public view {
        assertFalse(nftChecker.isWhitelisted(address(otherNFT)));
    }

    // ============================================
    // GetWhitelistedContractsList Tests
    // ============================================

    function test_GetWhitelistedContractsList_ReturnsAllContracts() public view {
        address[] memory list = nftChecker.getWhitelistedContractsList();
        assertEq(list.length, 2);
        assertEq(list[0], address(midNFT));
        assertEq(list[1], address(highNFT));
    }

    // ============================================
    // setVeLock Tests
    // ============================================

    function test_SetVeLock_Success() public {
        vm.prank(owner);
        NFTChecker newNftChecker = new NFTChecker(address(0));

        address newVeLock = makeAddr("newVeLock");

        vm.prank(owner);
        vm.expectEmit(true, true, false, true);
        emit VeLockUpdated(address(0), newVeLock);
        newNftChecker.setVeLock(newVeLock);

        assertEq(address(newNftChecker.veLock()), newVeLock);
    }

    function test_SetVeLock_RevertZeroAddress() public {
        vm.prank(owner);
        NFTChecker newNftChecker = new NFTChecker(address(0));

        vm.prank(owner);
        vm.expectRevert(NFTChecker.ZeroAddress.selector);
        newNftChecker.setVeLock(address(0));
    }

    function test_SetVeLock_RevertSelfAddress() public {
        vm.prank(owner);
        NFTChecker newNftChecker = new NFTChecker(address(0));

        vm.prank(owner);
        vm.expectRevert(NFTChecker.InvalidAddress.selector);
        newNftChecker.setVeLock(address(newNftChecker));
    }

    function test_SetVeLock_RevertAlreadySet() public {
        vm.prank(owner);
        vm.expectRevert(NFTChecker.AlreadySet.selector);
        nftChecker.setVeLock(address(mockVeLock));
    }

    function test_SetVeLock_RevertNotOwner() public {
        vm.prank(owner);
        NFTChecker newNftChecker = new NFTChecker(address(0));

        address newVeLock = makeAddr("newVeLock");

        vm.prank(alice);
        vm.expectRevert();
        newNftChecker.setVeLock(newVeLock);
    }

    // ============================================
    // Pause Tests
    // ============================================

    function test_Pause_Success() public {
        vm.prank(owner);
        nftChecker.pause();

        assertTrue(nftChecker.paused());
    }

    function test_Guardian_CanPauseButCannotUnpause() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        vm.prank(owner);
        nftChecker.setGuardian(alice);

        vm.prank(alice);
        nftChecker.pause();
        assertTrue(nftChecker.paused());

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        nftChecker.unpause();

        vm.prank(owner);
        nftChecker.unpause();
        assertFalse(nftChecker.paused());

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(NFTChecker.Unauthorized.selector));
        nftChecker.pause();

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob));
        nftChecker.unpause();
    }

    function test_Unpause_Success() public {
        vm.prank(owner);
        nftChecker.pause();

        vm.prank(owner);
        nftChecker.unpause();

        assertFalse(nftChecker.paused());
    }

    function test_Pause_NotOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        nftChecker.pause();
    }

    function test_BindNFT_Paused() public {
        vm.prank(owner);
        nftChecker.pause();

        vm.prank(alice);
        vm.expectRevert();
        nftChecker.bindNFT(address(midNFT), 1);
    }

    function test_UnbindNFT_Paused() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), 1);

        vm.prank(owner);
        nftChecker.pause();

        vm.prank(alice);
        nftChecker.unbindNFT();

        (,,, bool isBound) = nftChecker.userBindings(alice);
        assertFalse(isBound);
    }

    // ============================================
    // Edge Case Tests
    // ============================================

    function test_BindAndUnbindMultipleTimes() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), 1);

        vm.prank(alice);
        nftChecker.unbindNFT();

        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), 2);

        (,,, bool isBound) = nftChecker.userBindings(alice);
        assertTrue(isBound);
    }

    function test_DifferentUsersBindDifferentNFTs() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), 1);

        vm.prank(owner);
        highNFT.mint(bob, 200);

        vm.prank(bob);
        nftChecker.bindNFT(address(highNFT), 200);

        (,,, bool isBoundAlice) = nftChecker.userBindings(alice);
        (,,, bool isBoundBob) = nftChecker.userBindings(bob);

        assertTrue(isBoundAlice);
        assertTrue(isBoundBob);
        assertEq(nftChecker.nftBoundUser(address(midNFT), 1), alice);
        assertEq(nftChecker.nftBoundUser(address(highNFT), 200), bob);
    }

    function test_UserCanBindDifferentNFTAfterUnbind() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), 1);

        vm.prank(alice);
        nftChecker.unbindNFT();

        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 100);

        (uint256 tokenId, address nftContract,,) = nftChecker.userBindings(alice);
        assertEq(nftContract, address(highNFT));
        assertEq(tokenId, 100);
    }

    function test_TransferAfterBind_DowngradesTier() public {
        vm.prank(owner);
        highNFT.mint(bob, 1);
        vm.prank(bob);
        nftChecker.bindNFT(address(highNFT), 1);
        assertEq(nftChecker.getUserTier(bob), 2);

        vm.prank(bob);
        highNFT.transferFrom(bob, alice, 1);
        assertEq(nftChecker.getUserTier(bob), 0);
    }

    function test_BuyerCanOverrideBinding_WithoutCorruptingOldUser() public {
        vm.prank(owner);
        highNFT.mint(bob, 1);
        vm.prank(bob);
        nftChecker.bindNFT(address(highNFT), 1);

        vm.prank(bob);
        highNFT.transferFrom(bob, alice, 1);

        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 1);

        assertEq(nftChecker.getUserTier(alice), 2);

        (uint256 tokenId, address nft,, bool isBound) = nftChecker.userBindings(bob);
        assertTrue(isBound);
        assertEq(nft, address(highNFT));

        vm.prank(address(mockVeLock));
        nftChecker.unbindNFTFor(bob);
        assertEq(nftChecker.getUserTier(alice), 2);
    }

    function test_OldUser_CannotRegainTierAfterTransfer() public {
        vm.prank(owner);
        highNFT.mint(alice, 1);
        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 1);
        assertEq(nftChecker.getUserTier(alice), 2);

        vm.prank(alice);
        highNFT.transferFrom(alice, bob, 1);

        vm.prank(bob);
        nftChecker.bindNFT(address(highNFT), 1);

        assertEq(nftChecker.getUserTier(alice), 0);
    }

    function test_OldUser_CanRegainTierWithNewNFT() public {
        vm.prank(owner);
        highNFT.mint(alice, 1);
        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 1);

        vm.prank(alice);
        highNFT.transferFrom(alice, bob, 1);

        assertEq(nftChecker.getUserTier(alice), 0);

        vm.prank(owner);
        highNFT.mint(alice, 2);

        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 2);

        assertEq(nftChecker.getUserTier(alice), 2);
    }

    function test_SelfRebind_AfterSellingOldNFT() public {
        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), 1);
        assertEq(nftChecker.getUserTier(alice), TIER_MID);

        vm.prank(alice);
        midNFT.transferFrom(alice, bob, 1);

        vm.prank(owner);
        highNFT.mint(alice, 2);

        vm.prank(alice);
        nftChecker.bindNFT(address(highNFT), 2);

        assertEq(nftChecker.getUserTier(alice), TIER_HIGH);

        vm.prank(bob);
        nftChecker.bindNFT(address(midNFT), 1);
        assertEq(nftChecker.getUserTier(bob), TIER_MID);
    }

    // ============================================
    // Fuzz Tests
    // ============================================

    function testFuzz_AddWhitelistedContract_AnyTier(uint8 tier) public {
        vm.assume(tier == TIER_MID || tier == TIER_HIGH);

        address newNFT = address(new MockERC721("Fuzz", "FUZZ"));

        vm.prank(owner);
        nftChecker.addWhiteListedContract(newNFT, tier);

        assertTrue(nftChecker.isWhitelisted(newNFT));
        assertEq(nftChecker.contractTiers(newNFT), tier);
    }

    function testFuzz_BindNFT_ValidTokenId(uint256 tokenId) public {
        tokenId = bound(tokenId, 3, 9999);

        vm.prank(owner);
        midNFT.mint(alice, tokenId);

        vm.prank(alice);
        nftChecker.bindNFT(address(midNFT), tokenId);

        (uint256 storedTokenId,,, bool isBound) = nftChecker.userBindings(alice);
        assertTrue(isBound);
        assertEq(storedTokenId, tokenId);
    }

    function testFuzz_BindNFT_FailsForNonExistentToken(uint256 tokenId) public {
        vm.assume(tokenId > 1000);
        vm.assume(tokenId != 1 && tokenId != 2 && tokenId != 100 && tokenId != 101);

        vm.prank(alice);
        vm.expectRevert();
        nftChecker.bindNFT(address(midNFT), tokenId);
    }

    function testFuzz_MultipleNFTsBindAndUnbind(uint8 iterations) public {
        vm.assume(iterations > 0);
        vm.assume(iterations <= 10);

        for (uint8 i = 0; i < iterations; i++) {
            vm.prank(alice);
            nftChecker.bindNFT(address(midNFT), 1);

            vm.prank(alice);
            nftChecker.unbindNFT();
        }

        (,,, bool isBound) = nftChecker.userBindings(alice);
        assertFalse(isBound);
    }
}
