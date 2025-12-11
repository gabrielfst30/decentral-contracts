// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {IERC20Decimals} from "./interfaces/IERC20Decimals.sol";
import {DecentralFactory} from "./DecentralFactory.sol";
import {PoolToken} from "./PoolToken.sol";
import {Accountant} from "./libraries/Accountant.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";

/**
 * @title DecentralPool
 * @notice Represents a single investment pool using time-weighted reward accrual per share based on a fixed APY.
 * @dev This contract manages user deposits, reward calculations, yield withdrawals, and principal withdrawals.
 * It relies on an external source (managed via `addLiquidity` or the borrower via `repay`) to provide the necessary
 * stablecoin liquidity to cover the promised fixed APY rewards and principal redemptions.
 * Administrative functions (pausing, approvals, setting limits, upgrades) are restricted via AccessControl.
 */
contract DecentralPool is
    Initializable,
    AccessControlUpgradeable,
    UUPSUpgradeable,
    PausableUpgradeable,
    ReentrancyGuardUpgradeable
{
    using SafeERC20 for IERC20;
    using FixedPointMathLib for uint256;
    using Accountant for uint256;

    // --- Structs ---
    struct PrincipalWithdrawalRequest {
        uint256 amount; // Principal amount requested
        uint256 requestTimestamp;
        uint256 availableTimestamp;
        bool exists;
        bool approved;
    }

    struct YieldWithdrawalRequest {
        uint256 amount; // Yield amount requested
        uint256 requestTimestamp;
        bool exists;
        bool approved;
    }

    // --- Constants ---
    uint256 private constant SECONDS_PER_DAY = 86400;
    uint256 private constant BASIS_POINTS_DENOMINATOR = 10000;
    uint256 private constant WAD = Accountant.WAD; // 1e18
    uint256 private constant REWARD_PRECISION = Accountant.REWARD_PRECISION; // 1e27

    // --- State Variables ---
    address public factoryAddress;
    PoolToken public poolToken;
    IERC20Decimals public stablecoin;
    address public stablecoinAddress;
    uint8 private stablecoinDecimals;

    uint256 public fixedAPYWad;
    uint256 public fixedDailyRateWad;
    uint256 public paymentFrequencySeconds;
    uint256 public minimumInvestmentPeriodSeconds;
    uint256 public principalWithdrawalDelaySeconds;
    uint256 public minimumInvestmentAmount;
    uint256 public maximumInvestmentAmount;

    // Reward Accrual State
    uint256 public cumulativeRewardPerShare; // Scaled by REWARD_PRECISION
    uint256 public lastUpdateTime; // Timestamp of last reward accrual update
    uint256 public totalPrincipalShares; // Total principal currently earning rewards

    // Pool state
    bool public isShutdown;

    // Mappings for withdrawal requests
    mapping(uint256 => PrincipalWithdrawalRequest)
        public principalWithdrawalRequests;
    mapping(uint256 => YieldWithdrawalRequest) public yieldWithdrawalRequests;

    // --- Roles ---
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE"); // Can pause, set limits, shutdown
    bytes32 public constant APPROVER_ROLE = keccak256("APPROVER_ROLE"); // Can approve withdrawals
    bytes32 public constant LIQUIDITY_PROVIDER_ROLE =
        keccak256("LIQUIDITY_PROVIDER_ROLE"); // Can add liquidity
    bytes32 public constant BORROWER_ROLE = keccak256("BORROWER_ROLE"); // Can borrow funds
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE"); // Can upgrade the contract

    // --- Events ---
    event Deposited(
        address indexed investor,
        uint256 indexed tokenId,
        uint256 principalAmount
    );
    event LiquidityAdded(address indexed provider, uint256 amount);
    event RewardAccrued(
        uint256 timestamp,
        uint256 timeElapsed,
        uint256 rewardAccrued,
        uint256 newCumulativeRewardPerShare
    );
    event YieldWithdrawalRequested(
        address indexed investor,
        uint256 indexed tokenId,
        uint256 amount
    );
    event YieldWithdrawalApproved(
        address indexed approver,
        uint256 indexed tokenId,
        uint256 amount
    );
    event YieldWithdrawn(
        address indexed investor,
        uint256 indexed tokenId,
        uint256 amount
    );
    event PrincipalWithdrawalRequested(
        address indexed investor,
        uint256 indexed tokenId,
        uint256 amount,
        uint256 availableTimestamp
    );
    event PrincipalWithdrawalApproved(
        address indexed approver,
        uint256 indexed tokenId,
        uint256 amount
    );
    event PrincipalWithdrawn(
        address indexed investor,
        uint256 indexed tokenId,
        uint256 amount
    );
    event TokenBurned(address indexed investor, uint256 indexed tokenId);
    event PoolShutdown(address indexed caller, uint256 timestamp);
    event InvestmentLimitsSet(uint256 minimumAmount, uint256 maximumAmount);
    event Borrowed(address indexed borrower, uint256 amount);
    event Repaid(address indexed repayer, uint256 amount); // Event for repayments

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes the DecentralPool contract.
     * @param _factoryAddress Address of the DecentralFactory contract.
     * @param _poolTokenAddress Address of the PoolToken contract.
     * @param _stablecoinAddress Address of the stablecoin used by this pool.
     * @param _fixedAPYBasisPoints The fixed APY for this pool in basis points (e.g., 1800 for 18%).
     * @param _paymentFrequencyDays Minimum time (in days) between yield withdrawals for a position.
     * @param _minimumInvestmentPeriodDays Minimum time (in days) an investment must stay before principal withdrawal request.
     * @param _principalWithdrawalDelayHours Delay (in hours) between principal withdrawal request and execution.
     * @param _minimumInvestmentAmount Minimum amount that can be deposited (in stablecoin base units).
     * @param _maximumInvestmentAmount Maximum amount that can be deposited (in stablecoin base units).
     * @param _initialAdmin The address to grant initial admin roles (ADMIN_ROLE, APPROVER_ROLE, etc.).
     */
    function initialize(
        address _factoryAddress,
        address _poolTokenAddress,
        address _stablecoinAddress,
        uint256 _fixedAPYBasisPoints,
        uint256 _paymentFrequencyDays,
        uint256 _minimumInvestmentPeriodDays,
        uint256 _principalWithdrawalDelayHours,
        uint256 _minimumInvestmentAmount,
        uint256 _maximumInvestmentAmount,
        address _initialAdmin
    ) public initializer {
        __AccessControl_init();
        __UUPSUpgradeable_init();
        __Pausable_init();
        __ReentrancyGuard_init();

        // Grant initial roles
        _grantRole(DEFAULT_ADMIN_ROLE, _initialAdmin);
        _grantRole(ADMIN_ROLE, _initialAdmin);
        _grantRole(APPROVER_ROLE, _initialAdmin);
        _grantRole(LIQUIDITY_PROVIDER_ROLE, _initialAdmin);
        _grantRole(BORROWER_ROLE, _initialAdmin);
        _grantRole(UPGRADER_ROLE, _initialAdmin);

        // Set role admins (optional, but good practice)
        _setRoleAdmin(ADMIN_ROLE, DEFAULT_ADMIN_ROLE);
        _setRoleAdmin(APPROVER_ROLE, ADMIN_ROLE);
        _setRoleAdmin(LIQUIDITY_PROVIDER_ROLE, ADMIN_ROLE);
        _setRoleAdmin(BORROWER_ROLE, ADMIN_ROLE);
        _setRoleAdmin(UPGRADER_ROLE, ADMIN_ROLE);

        isShutdown = false;

        require(_factoryAddress != address(0), "Pool: Invalid factory address");
        factoryAddress = _factoryAddress;

        require(
            _poolTokenAddress != address(0),
            "Pool: Invalid PoolToken address"
        );
        poolToken = PoolToken(_poolTokenAddress);

        require(
            _stablecoinAddress != address(0),
            "Pool: Invalid stablecoin address"
        );
        stablecoinAddress = _stablecoinAddress;
        stablecoin = IERC20Decimals(_stablecoinAddress);
        try stablecoin.decimals() returns (uint8 decimals) {
            stablecoinDecimals = decimals;
        } catch {
            revert("Pool: Could not get stablecoin decimals");
        }

        require(
            _fixedAPYBasisPoints > 0 && _fixedAPYBasisPoints <= 10000,
            "Pool: Invalid APY (1-10000 bps)"
        );
        fixedAPYWad = _fixedAPYBasisPoints.mulDivDown(
            WAD,
            BASIS_POINTS_DENOMINATOR
        );
        fixedDailyRateWad = Accountant.calculateDailyRateWad(fixedAPYWad);

        require(
            _paymentFrequencyDays > 0,
            "Pool: Payment frequency must be positive"
        );
        paymentFrequencySeconds = _paymentFrequencyDays * SECONDS_PER_DAY;
        minimumInvestmentPeriodSeconds =
            _minimumInvestmentPeriodDays *
            SECONDS_PER_DAY;
        principalWithdrawalDelaySeconds = _principalWithdrawalDelayHours * 3600;

        require(
            _minimumInvestmentAmount > 0,
            "Pool: Minimum investment must be positive"
        );
        require(
            _maximumInvestmentAmount >= _minimumInvestmentAmount,
            "Pool: Maximum investment must be >= minimum"
        );
        minimumInvestmentAmount = _minimumInvestmentAmount;
        maximumInvestmentAmount = _maximumInvestmentAmount;
        emit InvestmentLimitsSet(
            _minimumInvestmentAmount,
            _maximumInvestmentAmount
        );

        cumulativeRewardPerShare = 0;
        lastUpdateTime = block.timestamp;
        totalPrincipalShares = 0;
    }

    // --- Modifiers ---
    modifier whenNotShutdown() {
        require(!isShutdown, "Pool: Shutdown");
        _;
    }

    /**
     * @notice Updates the cumulative reward per share based on time elapsed and current principal.
     * MUST be called before any action that modifies totalPrincipalShares or queries rewards.
     * @return rewardAccrued The total rewards (in stablecoin base units) accrued during this update interval.
     */
    function _updateRewardAccrual() internal returns (uint256 rewardAccrued) {
        uint256 _lastUpdateTime = lastUpdateTime;
        uint256 _totalPrincipalShares = totalPrincipalShares;

        if (_totalPrincipalShares == 0 || block.timestamp <= _lastUpdateTime) {
            lastUpdateTime = block.timestamp;
            return 0;
        }

        uint256 timeElapsed = block.timestamp - _lastUpdateTime;
        rewardAccrued = Accountant.calculateYield(
            _totalPrincipalShares,
            fixedAPYWad,
            _lastUpdateTime,
            block.timestamp
        );

        if (rewardAccrued > 0) {
            uint256 rewardIncreasePerShare = Accountant
                .calculateRewardPerShareIncrease(
                    rewardAccrued,
                    _totalPrincipalShares
                );
            cumulativeRewardPerShare =
                cumulativeRewardPerShare +
                rewardIncreasePerShare;
            emit RewardAccrued(
                block.timestamp,
                timeElapsed,
                rewardAccrued,
                cumulativeRewardPerShare
            );
        }

        lastUpdateTime = block.timestamp;
        return rewardAccrued;
    }

    /**
     * @notice Calculates the pending rewards for a specific token ID.
     * Performs a read-only simulation of _updateRewardAccrual to get the latest state.
     * @param _tokenId The token ID.
     * @return pendingRewards The amount of rewards claimable in stablecoin base units.
     */
    function pendingRewards(uint256 _tokenId) public view returns (uint256) {
        PoolToken.TokenInfo memory token = poolToken.getTokenInfo(_tokenId); // Reverts if token doesn't exist
        require(
            token.pool == address(this),
            "Pool: Token belongs to another pool"
        );

        uint256 _totalPrincipalShares = totalPrincipalShares;
        uint256 _cumulativeRewardPerShare = cumulativeRewardPerShare;
        uint256 _lastUpdateTime = lastUpdateTime;

        if (_totalPrincipalShares > 0 && block.timestamp > _lastUpdateTime) {
            uint256 rewardAccrued = Accountant.calculateYield(
                _totalPrincipalShares,
                fixedAPYWad,
                _lastUpdateTime,
                block.timestamp
            );
            if (rewardAccrued > 0) {
                uint256 rewardIncreasePerShare = Accountant
                    .calculateRewardPerShareIncrease(
                        rewardAccrued,
                        _totalPrincipalShares
                    );
                _cumulativeRewardPerShare =
                    _cumulativeRewardPerShare +
                    rewardIncreasePerShare;
            }
        }

        uint256 totalEarnedScaled = FixedPointMathLib.mulDivDown(
            token.principalAmount,
            _cumulativeRewardPerShare,
            1
        );

        if (totalEarnedScaled <= token.rewardDebt) {
            return 0;
        }
        uint256 pendingRewardsScaled = totalEarnedScaled - token.rewardDebt;
        return pendingRewardsScaled / REWARD_PRECISION;
    }

    /**
     * @dev Internal implementation shared by both deposit paths.
     */
    function _deposit(
        uint256 _amount,
        address _investor
    )
        internal
        whenNotPaused
        whenNotShutdown
        nonReentrant
        returns (uint256 tokenId)
    {
        require(_amount > 0, "Pool: Deposit amount must be positive");
        require(
            _amount >= minimumInvestmentAmount,
            "Pool: Deposit below minimum investment"
        );
        require(
            _amount <= maximumInvestmentAmount,
            "Pool: Deposit above maximum investment"
        );

        _updateRewardAccrual();

        uint256 _cumulativeRewardPerShare = cumulativeRewardPerShare;
        uint256 debt = FixedPointMathLib.mulDivDown(
            _amount,
            _cumulativeRewardPerShare,
            1
        );

        totalPrincipalShares += _amount;

        SafeERC20.safeTransferFrom(
            IERC20(stablecoin),
            _investor,
            address(this),
            _amount
        );
        tokenId = poolToken.mint(_investor, _amount, address(this), debt);

        emit Deposited(_investor, tokenId, _amount);
    }

    /**
     * @notice Deposits stablecoin into the pool and mints a PoolToken NFT.
     * @param _amount The amount of stablecoin to deposit (in base units).
     */
    function deposit(uint256 _amount) external returns (uint256 tokenId) {
        tokenId = _deposit(_amount, msg.sender);
    }

    /**
     * @notice Deposit stable-coins using an EIP-2612 permit instead of a prior approve.
     * @param value      Amount to deposit (token base units)
     * @param deadline   Expiry for the permit signature
     * @param v,r,s      Signature params from the wallet
     * @return tokenId   The newly minted PoolToken id
     *
     * Requirements:
     *  – Caller must be the owner whose funds are transferred (no “meta-deposit” for third parties).
     *  – `stablecoin` **must** implement EIP-2612, otherwise this reverts.
     */
    function depositWithPermit(
        uint256 value,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external returns (uint256 tokenId) {
        IERC20Permit(address(stablecoin)).permit(
            msg.sender,
            address(this),
            value,
            deadline,
            v,
            r,
            s
        );
        tokenId = _deposit(value, msg.sender);
    }

    /**
     * @notice Requests withdrawal of accrued yield for a specific PoolToken NFT.
     * Subject to the pool's payment frequency period and admin approval.
     * @param _tokenId The ID of the PoolToken NFT.
     */
    function requestYieldWithdrawal(
        uint256 _tokenId
    ) external whenNotPaused whenNotShutdown nonReentrant {
        address investor = msg.sender;
        require(
            poolToken.ownerOf(_tokenId) == investor,
            "Pool: Caller does not own token"
        );

        YieldWithdrawalRequest storage request = yieldWithdrawalRequests[
            _tokenId
        ];
        require(
            !request.exists,
            "Pool: Yield withdrawal request already pending"
        );

        PoolToken.TokenInfo memory token = poolToken.getTokenInfo(_tokenId);
        require(
            token.pool == address(this),
            "Pool: Token belongs to another pool"
        );

        require(
            block.timestamp >=
                token.lastYieldPayoutTime + paymentFrequencySeconds,
            "Pool: Yield payout frequency not met"
        );

        _updateRewardAccrual();
        uint256 _cumulativeRewardPerShare = cumulativeRewardPerShare;

        uint256 totalEarnedScaled = FixedPointMathLib.mulDivDown(
            token.principalAmount,
            _cumulativeRewardPerShare,
            1
        );

        uint256 yieldToWithdrawScaled = 0;
        if (totalEarnedScaled > token.rewardDebt) {
            yieldToWithdrawScaled = totalEarnedScaled - token.rewardDebt;
        } else {
            revert("Pool: No withdrawable yield");
        }

        uint256 yieldToWithdraw = yieldToWithdrawScaled / REWARD_PRECISION;
        require(
            yieldToWithdraw > 0,
            "Pool: No withdrawable yield (zero amount)"
        );

        // Create the request
        request.amount = yieldToWithdraw;
        request.requestTimestamp = block.timestamp;
        request.exists = true;
        request.approved = false; // Requires admin approval

        emit YieldWithdrawalRequested(investor, _tokenId, yieldToWithdraw);
    }

    /**
     * @notice Executes an approved yield withdrawal request.
     * @param _tokenId The ID of the PoolToken NFT associated with the request.
     * @dev Relies on sufficient liquidity being present.
     */
    function executeYieldWithdrawal(
        uint256 _tokenId
    ) external whenNotPaused whenNotShutdown nonReentrant {
        address investor = msg.sender;
        require(
            poolToken.ownerOf(_tokenId) == investor,
            "Pool: Caller does not own token"
        );

        YieldWithdrawalRequest storage request = yieldWithdrawalRequests[
            _tokenId
        ];
        require(request.exists, "Pool: No yield withdrawal request found");
        require(
            request.approved,
            "Pool: Yield withdrawal not approved by admin"
        );

        uint256 yieldToWithdraw = request.amount;

        // Get potentially updated token info / cumulative reward
        _updateRewardAccrual(); // Ensure latest rewards are calculated before updating debt
        uint256 _cumulativeRewardPerShare = cumulativeRewardPerShare;
        PoolToken.TokenInfo memory token = poolToken.getTokenInfo(_tokenId);

        // Sanity check: Recalculate earned based on current state to avoid withdrawing more than currently available
        uint256 currentTotalEarnedScaled = FixedPointMathLib.mulDivDown(
            token.principalAmount,
            _cumulativeRewardPerShare,
            1
        );
        uint256 currentPendingYieldScaled = 0;
        if (currentTotalEarnedScaled > token.rewardDebt) {
            currentPendingYieldScaled =
                currentTotalEarnedScaled -
                token.rewardDebt;
        }
        require(
            yieldToWithdraw <=
                (currentPendingYieldScaled / REWARD_PRECISION) + 1,
            "Pool: Requested amount exceeds current yield"
        ); // Add tolerance for precision loss

        require(
            stablecoin.balanceOf(address(this)) >= yieldToWithdraw,
            "Pool: Insufficient liquidity for yield payout"
        );

        // Effects should precede interactions
        // Delete the request state *before* external calls
        delete yieldWithdrawalRequests[_tokenId];

        // Update reward debt in PoolToken
        // New debt = Old Debt + Yield Withdrawn (Scaled)
        uint256 newRewardDebt = token.rewardDebt +
            (yieldToWithdraw * REWARD_PRECISION);
        poolToken.updateRewardDebt(_tokenId, newRewardDebt);

        // Update last payout time in PoolToken
        poolToken.updateLastYieldPayoutTime(_tokenId, block.timestamp);

        // Transfer yield
        SafeERC20.safeTransfer(IERC20(stablecoin), investor, yieldToWithdraw);

        emit YieldWithdrawn(investor, _tokenId, yieldToWithdraw);
    }

    /**
     * @notice Requests withdrawal of the principal associated with a PoolToken NFT.
     * Subject to minimum investment period. Initiates the withdrawal delay and requires admin approval.
     * @param _tokenId The ID of the PoolToken NFT.
     * @dev The principal continues to accrue yield until `executePrincipalWithdrawal`
     *      is called. Accrual stops only once the request is executed and the
     *      principal shares are actually removed.
     */
    function requestPrincipalWithdrawal(
        uint256 _tokenId
    ) external whenNotPaused whenNotShutdown nonReentrant {
        address investor = msg.sender;
        require(
            poolToken.ownerOf(_tokenId) == investor,
            "Pool: Caller does not own token"
        );

        PrincipalWithdrawalRequest
            storage request = principalWithdrawalRequests[_tokenId];
        require(
            !request.exists,
            "Pool: Principal withdrawal request already pending"
        );

        PoolToken.TokenInfo memory token = poolToken.getTokenInfo(_tokenId);
        require(
            token.pool == address(this),
            "Pool: Token belongs to another pool"
        );
        require(
            block.timestamp >= token.createdAt + minimumInvestmentPeriodSeconds,
            "Pool: Minimum investment period not met"
        );

        uint256 principalToRequest = token.principalAmount -
            token.principalRedeemed;
        require(
            principalToRequest > 0,
            "Pool: No principal remaining to withdraw"
        );

        _updateRewardAccrual();

        // Principal remains in totalPrincipalShares until execution to continue accruing yield.
        uint256 availableTs = block.timestamp + principalWithdrawalDelaySeconds;
        request.amount = principalToRequest;
        request.requestTimestamp = block.timestamp;
        request.availableTimestamp = availableTs;
        request.exists = true;
        request.approved = false;

        emit PrincipalWithdrawalRequested(
            investor,
            _tokenId,
            principalToRequest,
            availableTs
        );
    }

    /**
     * @notice Executes an approved principal withdrawal request after the delay period.
     * @param _tokenId The ID of the PoolToken NFT associated with the request.
     * @dev Relies on sufficient liquidity. Burns the NFT if fully redeemed.
     */
    function executePrincipalWithdrawal(
        uint256 _tokenId
    ) external whenNotPaused whenNotShutdown nonReentrant {
        address investor = msg.sender;
        require(
            poolToken.ownerOf(_tokenId) == investor,
            "Pool: Caller does not own token"
        );

        PrincipalWithdrawalRequest
            storage request = principalWithdrawalRequests[_tokenId];
        require(request.exists, "Pool: No principal withdrawal request found");
        require(
            block.timestamp >= request.availableTimestamp,
            "Pool: Withdrawal delay period not met"
        );
        require(
            request.approved,
            "Pool: Principal withdrawal not approved by admin"
        );

        // Finalise reward accrual before we mutate totalPrincipalShares
        _updateRewardAccrual();

        uint256 amountToWithdraw = request.amount;
        require(
            stablecoin.balanceOf(address(this)) >= amountToWithdraw,
            "Pool: Insufficient liquidity for principal withdrawal"
        );

        // Update pool accounting *before* the external transfer.
        totalPrincipalShares -= amountToWithdraw;

        // Clean request state and update NFT.
        delete principalWithdrawalRequests[_tokenId];
        poolToken.recordPrincipalRedemption(_tokenId, amountToWithdraw);

        // Transfer funds
        SafeERC20.safeTransfer(IERC20(stablecoin), investor, amountToWithdraw);
        emit PrincipalWithdrawn(investor, _tokenId, amountToWithdraw);

        PoolToken.TokenInfo memory token = poolToken.getTokenInfo(_tokenId);
        if (token.principalRedeemed == token.principalAmount) {
            poolToken.burn(_tokenId);
            emit TokenBurned(investor, _tokenId);
        }
    }

    /**
     * @notice Allows the designated borrower to withdraw stablecoins from the pool.
     * @param _amount The amount of stablecoin to borrow.
     * @dev Requires BORROWER_ROLE.
     */
    function borrow(
        uint256 _amount
    )
        external
        onlyRole(BORROWER_ROLE)
        whenNotPaused
        whenNotShutdown
        nonReentrant
    {
        require(_amount > 0, "Pool: Borrow amount must be positive");
        require(
            stablecoin.balanceOf(address(this)) >= _amount,
            "Pool: Insufficient balance to borrow"
        );

        SafeERC20.safeTransfer(IERC20(stablecoin), msg.sender, _amount);
        emit Borrowed(msg.sender, _amount);
    }

    /**
     * @notice Allows anyone (typically the borrower or admin) to repay borrowed funds.
     * @param _amount The amount of stablecoin to repay.
     * @dev Non-reentrant.
     */
    function repay(uint256 _amount) external nonReentrant {
        require(_amount > 0, "Pool: Repay amount must be positive");
        SafeERC20.safeTransferFrom(
            IERC20(stablecoin),
            msg.sender,
            address(this),
            _amount
        );
        emit Repaid(msg.sender, _amount);
    }

    // --- Admin & Approver Functions ---

    /**
     * @notice Adds stablecoin liquidity to the pool contract. Requires LIQUIDITY_PROVIDER_ROLE.
     * @param _amount The amount of stablecoin to add.
     */
    function addLiquidity(
        uint256 _amount
    ) external onlyRole(LIQUIDITY_PROVIDER_ROLE) nonReentrant {
        require(_amount > 0, "Pool: Amount must be positive");
        SafeERC20.safeTransferFrom(
            IERC20(stablecoin),
            msg.sender,
            address(this),
            _amount
        );
        emit LiquidityAdded(msg.sender, _amount);
    }

    /**
     * @notice Approves a pending principal withdrawal request. Requires APPROVER_ROLE.
     * @param _tokenId The token ID of the withdrawal request to approve.
     */
    function approvePrincipalWithdrawal(
        uint256 _tokenId
    ) external onlyRole(APPROVER_ROLE) nonReentrant {
        PrincipalWithdrawalRequest
            storage request = principalWithdrawalRequests[_tokenId];
        require(request.exists, "Pool: No principal withdrawal request found");
        require(
            !request.approved,
            "Pool: Principal withdrawal already approved"
        );

        request.approved = true;
        emit PrincipalWithdrawalApproved(msg.sender, _tokenId, request.amount);
    }

    /**
     * @notice Approves multiple pending principal withdrawal requests at once. Requires APPROVER_ROLE.
     * @param _tokenIds Array of token IDs to approve.
     */
    function batchApprovePrincipalWithdrawals(
        uint256[] calldata _tokenIds
    ) external onlyRole(APPROVER_ROLE) nonReentrant {
        for (uint256 i = 0; i < _tokenIds.length; i++) {
            uint256 tokenId = _tokenIds[i];
            PrincipalWithdrawalRequest
                storage request = principalWithdrawalRequests[tokenId];
            if (request.exists && !request.approved) {
                request.approved = true;
                emit PrincipalWithdrawalApproved(
                    msg.sender,
                    tokenId,
                    request.amount
                );
            }
        }
    }

    /**
     * @notice Approves a pending yield withdrawal request. Requires APPROVER_ROLE.
     * @param _tokenId The token ID of the yield withdrawal request to approve.
     */
    function approveYieldWithdrawal(
        uint256 _tokenId
    ) external onlyRole(APPROVER_ROLE) nonReentrant {
        YieldWithdrawalRequest storage request = yieldWithdrawalRequests[
            _tokenId
        ];
        require(request.exists, "Pool: No yield withdrawal request found");
        require(!request.approved, "Pool: Yield withdrawal already approved");

        request.approved = true;
        emit YieldWithdrawalApproved(msg.sender, _tokenId, request.amount);
    }

    /**
     * @notice Approves multiple pending yield withdrawal requests at once. Requires APPROVER_ROLE.
     * @param _tokenIds Array of token IDs to approve.
     */
    function batchApproveYieldWithdrawals(
        uint256[] calldata _tokenIds
    ) external onlyRole(APPROVER_ROLE) nonReentrant {
        for (uint256 i = 0; i < _tokenIds.length; i++) {
            uint256 tokenId = _tokenIds[i];
            YieldWithdrawalRequest storage request = yieldWithdrawalRequests[
                tokenId
            ];
            if (request.exists && !request.approved) {
                request.approved = true;
                emit YieldWithdrawalApproved(
                    msg.sender,
                    tokenId,
                    request.amount
                );
            }
        }
    }

    /**
     * @notice Sets the minimum and maximum investment amounts. Requires ADMIN_ROLE.
     * @param _minimumInvestmentAmount New minimum investment amount.
     * @param _maximumInvestmentAmount New maximum investment amount.
     */
    function setInvestmentLimits(
        uint256 _minimumInvestmentAmount,
        uint256 _maximumInvestmentAmount
    ) external onlyRole(ADMIN_ROLE) {
        require(
            _minimumInvestmentAmount > 0,
            "Pool: Minimum investment must be positive"
        );
        require(
            _maximumInvestmentAmount >= _minimumInvestmentAmount,
            "Pool: Maximum must be >= minimum"
        );

        minimumInvestmentAmount = _minimumInvestmentAmount;
        maximumInvestmentAmount = _maximumInvestmentAmount;

        emit InvestmentLimitsSet(
            _minimumInvestmentAmount,
            _maximumInvestmentAmount
        );
    }

    /**
     * @notice Pauses the pool. Requires ADMIN_ROLE.
     */
    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
    }

    /**
     * @notice Unpauses the pool. Requires ADMIN_ROLE.
     */
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice Shuts down the pool permanently. Requires ADMIN_ROLE.
     */
    function shutdownPool() external onlyRole(ADMIN_ROLE) whenNotShutdown {
        isShutdown = true;
        emit PoolShutdown(msg.sender, block.timestamp);
    }

    /**
     * @notice Returns current pool configuration and state.
     * @dev `_cumulativeRewardPerShare` is scaled by `REWARD_PRECISION` (1e27).
     */
    function getPoolInfo()
        external
        view
        returns (
            uint256 _totalPrincipalShares,
            uint256 _fixedAPYWad,
            uint256 _paymentFrequencySeconds,
            uint256 _minimumInvestmentPeriodSeconds,
            uint256 _principalWithdrawalDelaySeconds,
            uint256 _minimumInvestmentAmount,
            uint256 _maximumInvestmentAmount,
            uint256 _lastUpdateTime,
            uint256 _cumulativeRewardPerShare,
            address _stablecoinAddress,
            uint8 _stablecoinDecimals,
            address _poolTokenAddress,
            bool _isShutdown,
            address _factoryAddress
        )
    {
        return (
            totalPrincipalShares,
            fixedAPYWad,
            paymentFrequencySeconds,
            minimumInvestmentPeriodSeconds,
            principalWithdrawalDelaySeconds,
            minimumInvestmentAmount,
            maximumInvestmentAmount,
            lastUpdateTime,
            cumulativeRewardPerShare,
            stablecoinAddress,
            stablecoinDecimals,
            address(poolToken),
            isShutdown,
            factoryAddress
        );
    }

    /**
     * @notice Returns details of a pending principal withdrawal request.
     */
    function getPrincipalWithdrawalRequest(
        uint256 _tokenId
    )
        external
        view
        returns (
            uint256 amount,
            uint256 requestTimestamp,
            uint256 availableTimestamp,
            bool exists,
            bool approved
        )
    {
        PrincipalWithdrawalRequest
            storage request = principalWithdrawalRequests[_tokenId];
        return (
            request.amount,
            request.requestTimestamp,
            request.availableTimestamp,
            request.exists,
            request.approved
        );
    }

    /**
     * @notice Returns details of a pending yield withdrawal request.
     */
    function getYieldWithdrawalRequest(
        uint256 _tokenId
    )
        external
        view
        returns (
            uint256 amount,
            uint256 requestTimestamp,
            bool exists,
            bool approved
        )
    {
        YieldWithdrawalRequest storage request = yieldWithdrawalRequests[
            _tokenId
        ];
        return (
            request.amount,
            request.requestTimestamp,
            request.exists,
            request.approved
        );
    }

    function _authorizeUpgrade(
        address newImplementation
    ) internal override onlyRole(UPGRADER_ROLE) {}

    function supportsInterface(
        bytes4 interfaceId
    )
        public
        view
        override(
            AccessControlUpgradeable // ERC165Upgradeable is inherited via AccessControlUpgradeable
        )
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }

    function _adminMintMigratedPositionInternal(
        address investor,
        uint256 principalAmount,
        uint256 createdAt
    ) internal returns (uint256 tokenId) {
        require(principalAmount > 0, "zero principal");

        uint256 debt = FixedPointMathLib.mulDivDown(
            principalAmount,
            cumulativeRewardPerShare,
            1
        );
        totalPrincipalShares += principalAmount;
        tokenId = poolToken.mint(
            investor,
            principalAmount,
            address(this),
            debt
        );

        uint256 ts = createdAt == 0 ? block.timestamp : createdAt;
        poolToken.adminSetTokenTimestamps(tokenId, ts, block.timestamp);
    }

    /**
     * @notice Mints multiple positions that already earned yield off-chain. Starts with zero pending rewards.
     * @param investors            Wallets that will receive the NFTs.
     * @param principals           The principals that were in the old pool.
     * @param createdAt            Original deposit date (0 = now). Used only for the min-period check.
     */
    function adminMintMigratedPositionsBatch(
        address[] calldata investors,
        uint256[] calldata principals,
        uint256 createdAt // same date for all positions
    ) external onlyRole(ADMIN_ROLE) whenNotPaused {
        require(investors.length == principals.length, "len mismatch");
        _updateRewardAccrual();

        for (uint256 i; i < investors.length; ++i) {
            _adminMintMigratedPositionInternal(
                investors[i],
                principals[i],
                createdAt
            );
        }
    }
}
