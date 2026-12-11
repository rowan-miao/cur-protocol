// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

/**
 * @title Airdrop
 * @author CUR Protocol Team
 * @notice Community airdrop contract for early supporters
 * @dev Manages whitelist and distributes CUR tokens to eligible users
 *
 * Features:
 * - Whitelist management (add/remove users)
 * - Batch whitelist addition
 * - Claim functionality for whitelisted users
 * - Each user can claim only once
 * - Owner can withdraw unclaimed remaining tokens to prevent dead funds
 * - Pausable for emergency situations
 */
contract Airdrop is Ownable, Pausable {
    using SafeERC20 for IERC20;
    IERC20 public immutable curToken;

    uint256 public constant AIRDROP_AMOUNT = 1000 * 1e18;

    uint256 public totalClaimed;
    uint256 public totalRecipients;

    mapping(address => bool) public hasClaimed;
    mapping(address => bool) public isWhitelisted;

    // ============================================
    // Events
    // ============================================

    /// @notice Emitted when a user successfully claims their airdrop
    event Claimed(address indexed user, uint256 amount);
    /// @notice Emitted when a single user is added to whitelist
    event AddToWhitelist(address indexed user);
    /// @notice Emitted when a user is removed from whitelist
    event RemoveFromWhitelist(address indexed user);
    /// @notice Emitted when CUR tokens are deposited into the contract
    event Deposited(uint256 amount);
    /// @notice Emitted when the owner withdraws the remaining unclaimed tokens.
    event RemainingWithdrawn(address indexed to, uint256 amount);

    // ============================================
    // Errors
    // ============================================

    /// @notice Thrown when zero address is provided
    error ZeroAddress();
    /// @notice Thrown when caller is not whitelisted
    error NotWhitelisted();
    /// @notice Thrown when user has already claimed
    error AlreadyClaimed();
    /// @notice Thrown when contract has insufficient CUR balance
    error InsufficientBalance();
    /// @notice Thrown when trying to add an empty array to whitelist
    error EmptyArray();
    /// @notice Thrown when user is already whitelisted
    error AlreadyWhitelisted();
    /// @notice Thrown when zero amount is provided
    error ZeroAmount();

    // ============================================
    // Constructor
    // ============================================

    /**
     * @notice Initializes the Airdrop contract
     * @dev Sets the CUR token address
     * @param _curtoken Address of the CUR token
     */
    constructor(address _curtoken) Ownable(msg.sender) {
        if (_curtoken == address(0)) revert ZeroAddress();
        curToken = IERC20(_curtoken);
    }

    // ============================================
    // Whitelist Management
    // ============================================

    /**
     * @notice Adds a single user to the whitelist
     * @dev Only callable by contract owner
     * @param user Address to add to whitelist
     */
    function addToWhitelist(address user) public onlyOwner {
        if (user == address(0)) revert ZeroAddress();
        if (isWhitelisted[user]) revert AlreadyWhitelisted();
        isWhitelisted[user] = true;

        emit AddToWhitelist(user);
    }

    /**
     * @notice Adds multiple users to the whitelist
     * @dev Only callable by contract owner. Gas efficient for large batches.
     * @param users Array of addresses to add to whitelist
     */
    function addWhitelist(address[] calldata users) public onlyOwner {
        if (users.length == 0) revert EmptyArray();
        for (uint256 i = 0; i < users.length; i++) {
            addToWhitelist(users[i]);
        }
    }

    /**
     * @notice Removes a user from the whitelist
     * @dev Only callable by contract owner
     * @param user Address to remove from whitelist
     */
    function removeFromWhitelist(address user) public onlyOwner {
        if (!isWhitelisted[user]) revert NotWhitelisted();
        isWhitelisted[user] = false;

        emit RemoveFromWhitelist(user);
    }

    // ============================================
    // Claim Functions
    // ============================================

    /**
     * @notice Claims the airdrop for the caller
     * @dev User must be whitelisted and not have claimed before
     */
    function claim() public whenNotPaused {
        if (!isWhitelisted[msg.sender]) revert NotWhitelisted();
        if (hasClaimed[msg.sender]) revert AlreadyClaimed();

        uint256 balance = curToken.balanceOf(address(this));
        if (balance < AIRDROP_AMOUNT) revert InsufficientBalance();

        hasClaimed[msg.sender] = true;
        totalClaimed += AIRDROP_AMOUNT;
        totalRecipients++;

        curToken.safeTransfer(msg.sender, AIRDROP_AMOUNT);

        emit Claimed(msg.sender, AIRDROP_AMOUNT);
    }

    // ============================================
    // Deposit Functions
    // ============================================

    /**
     * @notice Deposits CUR tokens into the contract for distribution
     * @dev Only callable by contract owner
     * @param amount Amount of CUR to deposit
     */
    function deposit(uint256 amount) public onlyOwner {
        if (amount == 0) revert ZeroAmount();
        curToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Deposited(amount);
    }

    /**
     * @notice Withdraws any remaining unclaimed tokens from the Airdrop contract.
     * @dev Only callable by the Owner (Timelock). This prevents tokens from being
     *      permanently locked in the contract if the whitelist size is smaller
     *      than expected, or if users are removed from the whitelist before claiming.
     * @param to The destination address to receive the remaining tokens (e.g., Treasury).
     */
    function withdrawRemaining(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        uint256 balance = curToken.balanceOf(address(this));
        if (balance == 0) revert InsufficientBalance();

        curToken.safeTransfer(to, balance);
        emit RemainingWithdrawn(to, balance);
    }

    // ============================================
    // View Functions
    // ============================================

    /**
     * @notice Gets the remaining CUR balance in the contract
     * @return Remaining CUR amount
     */
    function getRemainingTokens() public view returns (uint256) {
        return curToken.balanceOf(address(this));
    }

    /**
     * @notice Gets the total amount of CUR claimed so far
     * @return Total claimed amount
     */
    function getTotalClaimed() public view returns (uint256) {
        return totalClaimed;
    }

    // ============================================
    // Pause Functions
    // ============================================

    /**
     * @notice Pauses the claim functionality
     * @dev Only callable by contract owner
     */
    function pause() public onlyOwner {
        _pause();
    }

    /**
     * @notice Unpauses the claim functionality
     * @dev Only callable by contract owner
     */
    function unpause() public onlyOwner {
        _unpause();
    }
}
