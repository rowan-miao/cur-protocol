// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title CURToken
 * @notice Governance and reward token for the CUR Staking Protocol
 * @dev Implements ERC20 with pausable and ownable extensions
 * @dev Total supply is fixed at 100,000,000 CUR with 18 decimals
 */
contract CURToken is ERC20, Pausable, Ownable {
    // ============================================
    // Constants
    // ============================================

    /// @notice Total supply of CUR tokens
    uint256 public constant TOTAL_SUPPLY = 100_000_000 * 1e18;

    // ============================================
    // Constructor
    // ============================================

    /**
     * @notice Initializes the CURToken contract
     * @dev Sets token name to "CURToken" and symbol to "CUR"
     * @dev Mints the total supply to the contract deployer
     * @dev The deployer becomes the owner (can mint additional tokens and pause the contract)
     */
    constructor() ERC20("CURToken", "CUR") Ownable(msg.sender) {
        _mint(msg.sender, TOTAL_SUPPLY);
    }

    // ============================================
    // Admin Functions
    // ============================================

    /**
     * @notice Pauses token minting and burning
     * @dev Only callable by the contract owner
     * @dev  When paused: Minting and burning are blocked, but transfers remain active for emergency withdrawals.
     */
    function pause() public onlyOwner {
        _pause();
    }

    /**
     * @notice Unpauses token transfers, restoring normal functionality
     * @dev Only callable by the contract owner
     * @dev After unpausing, all token transfers work normally
     */
    function unpause() public onlyOwner {
        _unpause();
    }

    /**
     * @notice Hook executed before token transfers, minting, or burning
     * @dev Overrides ERC20's `_update` to implement fine-grained pause logic.
     *      When paused:
     *      - Minting (from == address(0)) is BLOCKED.
     *      - Burning (to == address(0)) is BLOCKED.
     *      - Transfers (from != 0 && to != 0) are ALLOWED to enable emergency withdrawals.
     * @param from Source address (address(0) for minting)
     * @param to Destination address (address(0) for burning)
     * @param value Amount of tokens being transferred, minted, or burned
     */
    function _update(address from, address to, uint256 value) internal override {
        if (paused()) {
            if (from == address(0)) revert EnforcedPause();
            if (to == address(0)) revert EnforcedPause();
        }
        super._update(from, to, value);
    }
}
