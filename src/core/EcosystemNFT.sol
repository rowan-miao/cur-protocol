// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title EcosystemNFT
 * @notice ERC721 NFT collection for the CUR ecosystem
 * @dev Each deployment represents an independent NFT collection.
 *      Permission tiers (MID/HIGH) are managed by binding the contract address in NFTChecker.
 */
contract EcosystemNFT is ERC721, Ownable{
    /// @notice The next token ID to be minted. Starts from 1 to align with industry standards.
    uint256 private _nextTokenId = 1;

    // ============================================
    // Constructor
    // ============================================

    /**
     * @notice Initializes the NFT collection.
     * @param name_ Name of the NFT collection (e.g., "CUR Contributor")
     * @param symbol_ Symbol of the NFT collection (e.g., "CUR-C")
     */
    constructor(string memory name_, string memory symbol_) ERC721(name_, symbol_) Ownable(msg.sender){}
    
    /**
     * @notice Mints a new NFT to the specified address.
     * @dev Only callable by the contract owner (Timelock/Multisig).
     *      The token ID auto-increments, ensuring uniqueness.
     * @param to Address receiving the NFT
     */
    function mint(address to) external onlyOwner {
        uint256 tokenId = _nextTokenId++;
        _safeMint(to, tokenId);
    }
}    