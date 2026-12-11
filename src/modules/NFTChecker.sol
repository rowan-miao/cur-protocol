// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "../interfaces/IveCURLock.sol";

/**
 * @title NFTChecker
 * @author CUR Protocol Team
 * @notice NFT permission validator for lock duration tiers.
 * @dev Manages NFT whitelist and validates user NFT holdings for lock permissions.
 *
 * Key Features:
 * - Whitelist management for NFT contracts (owner only).
 * - Dynamic NFT binding with anti-abuse mechanism:
 *   - One active NFT per account (user can only bind one NFT at a time).
 *   - One active binding per NFT (an NFT can only have one active binding at a time).
 *   - Transfer-Aware & Takeover: If a user transfers the bound NFT to another address,
 *     the original user immediately loses their tier privileges. The new holder can
 *     seamlessly take over the binding via `bindNFT`.
 * - Dynamic ownership validation:
 *   - The protocol actively verifies the current `ownerOf` the NFT during tier checks
 *     to prevent privilege abuse after off-market transfers.
 * - Permission tier validation:
 *   - TIER_NONE (0): No NFT, max lock 180 days.
 *   - TIER_MID (1): Mid-tier NFT, max lock 365 days.
 *   - TIER_HIGH (2): High-tier NFT, max lock 730 days.
 * - Lock-aware unbinding: Cannot unbind while locked in veCURLock.
 * - Snapshot protection: Tier downgrade upon transfer only affects *future* lock actions.
 *   Existing locked positions retain their historical weight snapshots until expiry.
 */
contract NFTChecker is Pausable, Ownable {
    IveCURLock public veLock;

    address public guardian;

    // ============================================
    // Constants
    // ============================================

    uint8 public constant TIER_NONE = 0;
    uint8 public constant TIER_MID = 1;
    uint8 public constant TIER_HIGH = 2;

    // ============================================
    // Structs
    // ============================================

    /**
     * @title UserBinding
     * @notice User NFT binding information
     */
    struct UserBinding {
        uint256 tokenId;
        address nftContract;
        uint64 bindTime;
        bool isBound;
    }

    // ============================================
    // State Variables
    // ============================================

    /// @notice Maps a user address to their active NFT binding information.
    mapping(address => UserBinding) public userBindings;
    /// @notice Maps an NFT contract and token ID to the address of the user who currently has it bound.
    /// @dev `address(0)` means unbound. A non-zero address is the single source of truth.
    ///      Enables seamless takeover: a new NFT owner can overwrite the previous binding.
    mapping(address => mapping(uint256 => address)) public nftBoundUser;
    /// @notice Maps a whitelisted NFT contract address to its allowed tier level.
    mapping(address => uint8) public contractTiers;

    /// @notice An array containing all currently whitelisted NFT contract addresses.
    /// @dev Elements are swapped and popped on removal; array order is NOT guaranteed.
    address[] public whitelistedContractsList;
    /// @notice Maps a whitelisted NFT contract address to its index in the `whitelistedContractsList` array.
    /// @dev Stores `index + 1` so that `0` means "not in the list", enabling O(1) removal.
    mapping(address => uint256) private _whitelistIndex;

    // ============================================
    // Events
    // ============================================

    /// @notice Emitted when an NFT contract is added to whitelist
    event ContractWhiteListed(address indexed nftContract, uint8 tier);
    /// @notice Emitted when an NFT contract is removed from whitelist
    event ContractRemoved(address indexed nftContract);
    /// @notice Emitted when a user binds an NFT to their account
    event NFTBound(address indexed user, address indexed nftContract, uint256 tokenId, uint8 tier);
    /// @notice Emitted when a user unbinds an NFT
    event NFTUnbound(address indexed user, address indexed nftContract, uint256 tokenId, uint8 tier);
    /// @notice Emitted when veCURLock contract address is updated
    event VeLockUpdated(address indexed oldAddress, address indexed newAddress);
    /// @notice Emitted when the guardian address is updated.
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);

    // ============================================
    // Errors
    // ============================================

    /// @notice Thrown when zero address is provided
    error ZeroAddress();
    /// @notice Thrown when tier value is invalid
    error InvalidTier();
    /// @notice Thrown when NFT contract is not whitelisted
    error NotWhitelisted();
    /// @notice Thrown when a user attempts to bind an NFT while already holding an active binding.
    error UserAlreadyBound();
    /// @notice Thrown when caller is not the NFT owner
    error NotOwner();
    /// @notice Thrown when user has no bound NFT to unbind
    error NotBound();
    /// @notice Thrown when user is locked in veCURLock and cannot unbind
    error PositionLocked();
    /// @notice Thrown when the caller is not authorized
    error Unauthorized();
    /// @notice Thrown when an address parameter is invalid
    error InvalidAddress();
    /// @notice Thrown when attempting to overwrite an already initialized address
    error AlreadySet();

    // ============================================
    // modifier
    // ============================================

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
     * @notice Initializes the NFTChecker contract
     * @param _veLock Address of the veCURLock contract
     */
    constructor(address _veLock) Ownable(msg.sender) {
        if (_veLock != address(0)) veLock = IveCURLock(_veLock);
    }

    // ============================================
    // Admin Functions
    // ============================================

    /**
     * @notice Adds an NFT contract to the whitelist
     * @dev Only callable by contract owner
     * @param nftContract NFT contract address
     * @param tier Tier level (1 = MID, 2 = HIGH)
     */
    function addWhiteListedContract(address nftContract, uint8 tier) public onlyOwner {
        if (nftContract == address(0)) revert ZeroAddress();
        if (tier != TIER_MID && tier != TIER_HIGH) revert InvalidTier();

        if (contractTiers[nftContract] == TIER_NONE) {
            whitelistedContractsList.push(nftContract);
            _whitelistIndex[nftContract] = whitelistedContractsList.length;
        }

        contractTiers[nftContract] = tier;

        emit ContractWhiteListed(nftContract, tier);
    }

    /**
     * @notice Removes an NFT contract from the whitelist
     * @dev Only callable by contract owner
     * @param nftContract NFT contract address
     */
    function removeWhiteListedContract(address nftContract) public onlyOwner {
        if (contractTiers[nftContract] == TIER_NONE) revert NotWhitelisted();
        uint256 indexPlusOne = _whitelistIndex[nftContract];

        if (indexPlusOne == 0) revert NotWhitelisted();

        uint256 index = indexPlusOne - 1;
        uint256 lastIndex = whitelistedContractsList.length - 1;

        if (index != lastIndex) {
            address lastContract = whitelistedContractsList[lastIndex];
            whitelistedContractsList[index] = lastContract;

            _whitelistIndex[lastContract] = index + 1;
        }

        whitelistedContractsList.pop();

        delete _whitelistIndex[nftContract];
        delete contractTiers[nftContract];

        emit ContractRemoved(nftContract);
    }

    // ============================================
    // User Functions
    // ============================================

    /**
     * @notice Binds an NFT to the caller's account
     * @dev Implements a "first-come, first-served with takeover" mechanism:
     *      - If the NFT is unbound, the current owner can bind it.
     *      - If the NFT was previously bound by someone who has since transferred it,
     *        the new owner can bind it, effectively stripping the previous user's binding.
     *      - A user cannot overwrite their own active binding (must unbind first or use another NFT).
     *      - Checks `verifyOwnership` to ensure the caller is the real owner.
     * @param nftContract The address of the whitelisted NFT contract.
     * @param tokenId The ID of the NFT to bind.
     */
    function bindNFT(address nftContract, uint256 tokenId) public whenNotPaused {
        if (contractTiers[nftContract] == TIER_NONE) revert NotWhitelisted();
        if (!verifyOwnership(msg.sender, nftContract, tokenId)) revert NotOwner();

        if (userBindings[msg.sender].isBound) {
            if (address(veLock) != address(0) && veLock.isLocked(msg.sender)) revert PositionLocked();

            _clearBindingRecord(msg.sender);
        }

        nftBoundUser[nftContract][tokenId] = msg.sender;

        userBindings[msg.sender] = UserBinding({
            tokenId: tokenId, nftContract: nftContract, bindTime: uint64(block.timestamp), isBound: true
        });

        emit NFTBound(msg.sender, nftContract, tokenId, contractTiers[nftContract]);
    }

    /**
     * @notice Clears a user's binding record and safely updates global state.
     * @dev This function implements a safety check before clearing the global pointer:
     *      Only delete `_nftBoundUser` if the global registry still points to this user.
     *      If the NFT has been transferred and taken over by a new owner (e.g., a buyer),
     *      the global pointer already points to the new owner. In that case, we only
     *      delete the old user's local binding record to prevent corrupting the new owner's state.
     * @param user The address whose binding record is being cleared.
     */
    function _clearBindingRecord(address user) internal {
        UserBinding memory binding = userBindings[user];

        if (!binding.isBound) return;

        address nftContract = binding.nftContract;
        uint256 tokenId = binding.tokenId;

        if (nftBoundUser[nftContract][tokenId] == user) {
            delete nftBoundUser[nftContract][tokenId];
        }

        delete userBindings[user];
        emit NFTUnbound(user, nftContract, tokenId, contractTiers[nftContract]);
    }

    /**
     * @notice Allows a user to unbind their own NFT
     * @dev Caller is msg.sender; subject to lock check
     */
    function unbindNFT() public {
        _unbind(msg.sender);
    }

    /**
     * @notice Internal unbind logic (shared by user self-unbind and veCURLock proxy-unbind)
     * @param user Address of the user to unbind NFT for
     */
    function _unbind(address user) internal {
        if (address(veLock) != address(0) && veLock.isLocked(user)) revert PositionLocked();
        UserBinding memory binding = userBindings[user];
        if (!binding.isBound) revert NotBound();

        _clearBindingRecord(user);
    }

    /**
     * @notice Proxy unbind called by veCURLock
     * @param user Address of the user to unbind NFT for
     */
    function unbindNFTFor(address user) external onlyVeLock {
        if (address(veLock) != address(0) && veLock.isLocked(user)) revert PositionLocked();
        UserBinding memory binding = userBindings[user];
        if (!binding.isBound) return;

        _clearBindingRecord(user);
    }

    // ============================================
    // View Functions
    // ============================================

    /**
     * @notice Verifies if a user is the actual current owner of a specific NFT.
     * @dev Returns false if NFT contract is not whitelisted
     * @param user User address to check
     * @param nftContract NFT contract address
     * @param tokenId NFT token ID
     * @return True if user owns the NFT and contract is whitelisted
     */
    function verifyOwnership(address user, address nftContract, uint256 tokenId) public view returns (bool) {
        if (contractTiers[nftContract] == TIER_NONE) return false;

        try IERC721(nftContract).ownerOf(tokenId) returns (address owner) {
            return owner == user;
        } catch {
            return false;
        }
    }

    /**
     * @notice Checks if an NFT contract is whitelisted
     * @param nftContract NFT contract address
     * @return True if contract is in whitelist
     */
    function isWhitelisted(address nftContract) public view returns (bool) {
        return contractTiers[nftContract] != TIER_NONE;
    }

    /**
     * @notice Gets the complete list of whitelisted NFT contracts
     * @return Array of whitelisted contract addresses
     */
    function getWhitelistedContractsList() public view returns (address[] memory) {
        return whitelistedContractsList;
    }

    /**
     * @notice Gets the user's bound NFT tier
     * @param user User address
     * @return tier NFT tier (0 if not bound)
     */
    function getUserTier(address user) public view returns (uint8) {
        UserBinding memory binding = userBindings[user];
        if (!binding.isBound) return TIER_NONE;
        if (nftBoundUser[binding.nftContract][binding.tokenId] != user) return TIER_NONE;
        if (!verifyOwnership(user, binding.nftContract, binding.tokenId)) return TIER_NONE;
        return contractTiers[binding.nftContract];
    }

    /**
     * @notice Checks if a user has a bound NFT
     * @param user User address to check
     * @return True if user has a bound NFT, false otherwise
     */
    function isUserBound(address user) public view returns (bool) {
        return getUserTier(user) != TIER_NONE;
    }

    // ============================================
    // Configuration
    // ============================================

    /**
     * @notice Updates the veCURLock contract address
     * @dev Only callable by the owner to update the protocol dependency
     * @param _veLock New veCURLock contract address
     */
    function setVeLock(address _veLock) external onlyOwner {
        if (_veLock == address(this)) revert InvalidAddress();
        if (_veLock == address(0)) revert ZeroAddress();
        if (address(veLock) != address(0)) revert AlreadySet();

        veLock = IveCURLock(_veLock);

        emit VeLockUpdated(address(0), _veLock);
    }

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
    // Pause Functions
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
     * @notice Unpauses NFT binding/unbinding operations
     * @dev Only callable by contract owner
     */
    function unpause() public onlyOwner {
        _unpause();
    }
}
