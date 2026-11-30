// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @title CURToken
 * @notice Governance and reward token for the CUR Staking Protocol
 * @dev Implements a fixed-supply ERC20 token.
 *      Total supply is fixed at 100,000,000 CUR with 18 decimals
 */
contract CURToken is ERC20 {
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
     */
    constructor() ERC20("CURToken", "CUR") {
        _mint(msg.sender, TOTAL_SUPPLY);
    }

}
