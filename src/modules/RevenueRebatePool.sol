// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../interfaces/IsCUR.sol";
import "../interfaces/ICURStaking.sol";
import "../interfaces/IIncentiveGauge.sol";

/**
 * @title RevenueRebatePool
 * @author CUR Protocol Team
 * @notice Protocol revenue collection and injection pool
 * @dev Collects protocol revenue and injects CUR into sCUR to increase exchange rate
 *
 * Features:
 * - Collect protocol revenue (fees, ecosystem income)
 * - Inject accumulated revenue into sCUR pool
 * - Automatic injection threshold mechanism
 * - Emergency pause functionality
 */
contract RevenueRebatePool is Pausable, Ownable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    IERC20 public immutable curToken;
    IsCUR public immutable sCURToken;
    ICURStaking public immutable curStaking;
    IIncentiveGauge public gauge;

    address public guardian;

    uint256 public constant MIN_THRESHOLD = 100 * 1e18;
    uint256 public constant MAX_THRESHOLD = 1_000_000 * 1e18;

    uint256 public totalUnallocatedEmission;
    uint256 public threshold = 1000 * 1e18;

    // ============================================
    // Events
    // ============================================

    /// @notice Emitted when revenue is deposited
    event RevenueDeposited(address indexed user, uint256 amount);
    /// @notice Emitted when revenue is injected into sCUR
    event RevenueInjected(uint256 amount);
    /// @notice Emitted when all accumulated revenue is injected
    event RevenueInjectedAll(uint256 amount);
    /// @notice Emitted when injection threshold is updated
    event ThresholdUpdated(uint256 oldThreshold, uint256 newThreshold);
    /// @notice Emitted when unallocated emission is recorded
    event UnallocatedEmissionRecorded(uint256 amount);
    /// @notice Emitted when IncentiveGauge address is updated
    event GaugeUpdated(address indexed oldAddress, address indexed newAddress);
    /// @notice Emitted when the guardian address is updated.
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);

    // ============================================
    // Errors
    // ============================================

    /// @notice Thrown when zero address is provided
    error ZeroAddress();
    /// @notice Thrown when zero amount is provided
    error ZeroAmount();
    /// @notice Thrown when contract has insufficient CUR balance
    error InsufficientBalance();
    /// @notice Thrown when total revenue is below threshold for injectAll
    error BelowThreshold();
    /// @notice Thrown when caller is not authorized
    error Unauthorized();
    /// @notice Thrown when sCUR total supply is zero (cannot inject)
    error NoSCURSupply();
    /// @notice Thrown when a parameter value is outside the allowed threshold range
    error InvalidThreshold();
    /// @notice Thrown when an address parameter is invalid
    error InvalidAddress();
    /// @notice Thrown when attempting to overwrite an already initialized address
    error AlreadySet();

    // ============================================
    // Modifiers
    // ============================================

    /**
     * @notice Restricts function access to the IncentiveGauge contract only
     * @dev Reverts with Unauthorized if caller is not gauge
     */
    modifier onlyGauge() {
        if (msg.sender != address(gauge)) revert Unauthorized();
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
     * @notice Initializes the RevenueRebatePool contract
     * @param _curToken Address of the CUR token
     * @param _sCURToken Address of the sCUR token
     * @param _curStaking Address of the CURStaking contract
     */
    constructor(address _curToken, address _sCURToken, address _curStaking) Ownable(msg.sender) {
        if (_curToken == address(0)) revert ZeroAddress();
        if (_sCURToken == address(0)) revert ZeroAddress();
        if (_curStaking == address(0)) revert ZeroAddress();

        curToken = IERC20(_curToken);
        sCURToken = IsCUR(_sCURToken);
        curStaking = ICURStaking(_curStaking);

        totalUnallocatedEmission = 0;
    }

    // ============================================
    // Revenue Collection
    // ============================================

    /**
     * @notice Deposits protocol revenue into the pool
     * @dev Anyone can deposit, typically called by protocol income sources
     * @param amount Amount of CUR to deposit
     */
    function depositRevenue(uint256 amount) public nonReentrant whenNotPaused {
        if (amount == 0) revert ZeroAmount();
        curToken.safeTransferFrom(msg.sender, address(this), amount);
        emit RevenueDeposited(msg.sender, amount);
    }

    /**
     * @notice Records unallocated emission from IncentiveGauge
     * @dev Only callable by IncentiveGauge when totalWeight == 0 (no stakers).
     *      Increases totalUnallocatedEmission accounting.
     * @param amount Amount of unallocated emission to record
     */
    function recordUnallocatedEmission(uint256 amount) public onlyGauge {
        if (amount == 0) revert ZeroAmount();
        totalUnallocatedEmission += amount;
        emit UnallocatedEmissionRecorded(amount);
    }

    // ============================================
    // Revenue Injection
    // ============================================

    /**
     * @notice Injects CUR into CURStaking to increase the sCUR exchange rate.
     * @dev The limit is based on the actual token balance (balanceOf) rather than
     *      a recorded accounting variable, ensuring that funds from penalties,
     *      confiscated rewards, and idle emissions can always be injected.
     * @param amount Amount of CUR to inject
     */
    function injectToSCUR(uint256 amount) public onlyOwner nonReentrant whenNotPaused {
        _injectToSCUR(amount);
    }

    /**
     * @notice Internal logic to inject revenue into the sCUR pool
     * @dev Must be called within a nonReentrant context
     * @param amount Amount of CUR to inject
     */
    function _injectToSCUR(uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        if (address(curStaking) == address(0)) revert ZeroAddress();
        if (sCURToken.totalSupply() == 0) revert NoSCURSupply();

        uint256 balance = curToken.balanceOf(address(this));
        if (amount > balance) revert InsufficientBalance();

        sCURToken.updateExchangeRate(amount);
        curToken.safeTransfer(address(curStaking), amount);

        emit RevenueInjected(amount);
    }

    /**
     * @notice Injects all accumulated revenue into sCUR pool
     * @dev Only callable by contract owner
     */
    function injectAll() public onlyOwner nonReentrant whenNotPaused {
        uint256 amount = curToken.balanceOf(address(this));
        if (amount < threshold) revert BelowThreshold();

        _injectToSCUR(amount);

        emit RevenueInjectedAll(amount);
    }

    // ============================================
    // Configuration
    // ============================================

    /**
     * @notice Updates the automatic injection threshold
     * @dev Only callable by contract owner
     * @param newthreshold New threshold value (in CUR with 18 decimals)
     */
    function setNewthreshold(uint256 newthreshold) public onlyOwner {
        if (newthreshold < MIN_THRESHOLD || newthreshold > MAX_THRESHOLD) {
            revert InvalidThreshold();
        }
        uint256 oldThreshold = threshold;
        threshold = newthreshold;
        emit ThresholdUpdated(oldThreshold, newthreshold);
    }

    /**
     * @notice Updates the IncentiveGauge contract address
     * @dev Only callable by owner (TimelockController)
     * @param _gauge New IncentiveGauge address
     */
    function setGauge(address _gauge) external onlyOwner {
        if (address(gauge) != address(0)) revert AlreadySet();
        if (_gauge == address(0)) revert ZeroAddress();
        if (_gauge == address(this)) revert InvalidAddress();

        gauge = IIncentiveGauge(_gauge);

        emit GaugeUpdated(address(0), _gauge);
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
    // View Functions
    // ============================================

    /**
     * @notice Gets the current CUR balance of this contract
     * @return Current CUR balance
     */
    function getContractBalance() public view returns (uint256) {
        return curToken.balanceOf(address(this));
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
     * @notice Unpauses the contract
     * @dev Only callable by contract owner
     */
    function unpause() public onlyOwner {
        _unpause();
    }
}
