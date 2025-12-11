// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {DecentralPool} from "./DecentralPool.sol";
import {PoolToken} from "./PoolToken.sol";

/**
 * @title DecentralFactory
 * @notice Factory for deploying and managing DecentralPool instances using AccessControl. Stores PoolToken address.
 */
contract DecentralFactory is
    Initializable,
    AccessControlUpgradeable,
    UUPSUpgradeable
{
    address public poolToken; // Address of the single PoolToken contract
    address public poolImplementation; // Logic contract for DecentralPool clones
    address[] public pools; // Keep track of deployed pool proxy addresses

    event PoolCreated(
        address indexed poolAddress,
        address indexed creator,
        address implementationAddress,
        address poolTokenAddress,
        address stablecoin,
        uint256 fixedAPYBasisPoints,
        uint256 paymentFrequencyDays,
        uint256 minimumInvestmentPeriodDays,
        uint256 principalWithdrawalDelayHours,
        uint256 minimumInvestmentAmount,
        uint256 maximumInvestmentAmount
    );
    event PoolImplementationSet(address indexed newImplementation);
    event PoolTokenSet(address indexed poolTokenAddress);

    // --- Roles ---
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE"); // General admin for settings
    bytes32 public constant POOL_CREATOR_ROLE = keccak256("POOL_CREATOR_ROLE"); // Can create new pools
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE"); // Can upgrade the contract

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes the factory using AccessControl.
     * @param _poolTokenAddress Address of the PoolToken contract.
     * @param _poolImplementationAddress Address of the initial DecentralPool logic contract.
     * @param _initialAdmin Address to grant the default admin role (ADMIN_ROLE and DEFAULT_ADMIN_ROLE).
     */
    function initialize(
        address _poolTokenAddress,
        address _poolImplementationAddress,
        address _initialAdmin
    ) public initializer {
        __AccessControl_init();
        __UUPSUpgradeable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, _initialAdmin);
        _grantRole(ADMIN_ROLE, _initialAdmin);
        _grantRole(POOL_CREATOR_ROLE, _initialAdmin); // Grant initial admin creator role by default
        _grantRole(UPGRADER_ROLE, _initialAdmin); // Grant initial admin upgrader role by default

        _setRoleAdmin(ADMIN_ROLE, DEFAULT_ADMIN_ROLE);
        _setRoleAdmin(POOL_CREATOR_ROLE, ADMIN_ROLE); // Admin can grant/revoke creator
        _setRoleAdmin(UPGRADER_ROLE, ADMIN_ROLE); // Admin can grant/revoke upgrader

        _setPoolToken(_poolTokenAddress);
        _setPoolImplementation(_poolImplementationAddress);

        // IMPORTANT: For the current design where the factory grants roles,
        // the deployer MUST grant DEFAULT_ADMIN_ROLE (or a specific role granter role)
        // for POOL_ROLE and BURNER_ROLE on PoolToken contract to THIS factory address
        // *after* deployment. This is handled in the test setup.
    }

    /**
     * @notice Sets the pool implementation address. Restricted function.
     */
    function setPoolImplementation(
        address _newImplementationAddress
    ) external onlyRole(ADMIN_ROLE) {
        _setPoolImplementation(_newImplementationAddress);
    }

    /**
     * @notice Sets the pool token address. Restricted function.
     */
    function setPoolToken(
        address _poolTokenAddress
    ) external onlyRole(ADMIN_ROLE) {
        _setPoolToken(_poolTokenAddress);
    }

    function _setPoolToken(address _poolTokenAddress) internal {
        require(
            _poolTokenAddress != address(0),
            "Factory: Invalid PoolToken address"
        );
        require(
            _poolTokenAddress.code.length > 0,
            "Factory: PoolToken is not a contract"
        );
        poolToken = _poolTokenAddress;
        emit PoolTokenSet(_poolTokenAddress);
    }

    function _setPoolImplementation(
        address _newImplementationAddress
    ) internal {
        require(
            _newImplementationAddress != address(0),
            "Factory: Invalid implementation"
        );
        require(
            _newImplementationAddress.code.length > 0,
            "Factory: Implementation is not a contract"
        );
        poolImplementation = _newImplementationAddress;
        emit PoolImplementationSet(_newImplementationAddress);
    }

    /**
     * @notice Deploys a new DecentralPool instance (as a UUPS proxy) specifying the stablecoin. Requires POOL_CREATOR_ROLE.
     * The initial admin for the pool will be the address with ADMIN_ROLE in this factory.
     * @param _stablecoinAddress The address of the stablecoin to use for this pool.
     * @param _fixedAPYBasisPoints The fixed APY in basis points (e.g., 1800 for 18%).
     * @param _paymentFrequencyDays How often yield payments occur (minimum days between yield withdrawals).
     * @param _minimumInvestmentPeriodDays Minimum time (days) investors must stay in the pool before principal withdrawal request.
     * @param _principalWithdrawalDelayHours Delay (hours) for principal withdrawals after request.
     * @param _minimumInvestmentAmount Minimum amount that can be deposited (in stablecoin base units).
     * @param _maximumInvestmentAmount Maximum amount that can be deposited (in stablecoin base units).
     * @return The address of the newly created pool proxy.
     */
    function createPool(
        address _stablecoinAddress,
        uint256 _fixedAPYBasisPoints,
        uint256 _paymentFrequencyDays,
        uint256 _minimumInvestmentPeriodDays,
        uint256 _principalWithdrawalDelayHours,
        uint256 _minimumInvestmentAmount,
        uint256 _maximumInvestmentAmount
    ) external onlyRole(POOL_CREATOR_ROLE) returns (address) {
        require(
            _stablecoinAddress != address(0),
            "Factory: Stablecoin address cannot be zero"
        );

        // Deploy the pool
        return
            _internalCreatePool(
                _stablecoinAddress,
                _fixedAPYBasisPoints,
                _paymentFrequencyDays,
                _minimumInvestmentPeriodDays,
                _principalWithdrawalDelayHours,
                _minimumInvestmentAmount,
                _maximumInvestmentAmount
            );
    }

    /**
     * @notice Internal logic for creating a pool instance.
     * @dev Does NOT grant roles in PoolToken anymore. This must be done externally.
     */
    function _internalCreatePool(
        address _stablecoinAddress,
        uint256 _fixedAPYBasisPoints,
        uint256 _paymentFrequencyDays,
        uint256 _minimumInvestmentPeriodDays,
        uint256 _principalWithdrawalDelayHours,
        uint256 _minimumInvestmentAmount,
        uint256 _maximumInvestmentAmount
    ) internal returns (address poolProxyAddress) {
        require(
            poolImplementation != address(0),
            "Factory: Pool implementation not set"
        );
        require(poolToken != address(0), "Factory: PoolToken address not set");

        // Encode initialization data for the DecentralPool proxy
        // Pass factory address and pool token address to the pool initializer
        bytes memory initData = abi.encodeWithSelector(
            DecentralPool.initialize.selector,
            address(this), // Pass factory address
            poolToken, // Pass pool token address
            _stablecoinAddress,
            _fixedAPYBasisPoints,
            _paymentFrequencyDays,
            _minimumInvestmentPeriodDays,
            _principalWithdrawalDelayHours,
            _minimumInvestmentAmount,
            _maximumInvestmentAmount,
            _msgSender() // Pass the initial admin for the pool (creator or factory admin)
        );

        // Deploy the ERC1967Proxy (used by UUPS)
        ERC1967Proxy proxy = new ERC1967Proxy(poolImplementation, initData);
        poolProxyAddress = address(proxy);

        // Register the pool with the PoolToken
        PoolToken(poolToken).registerPool(poolProxyAddress);

        // Store pool address and emit event
        pools.push(poolProxyAddress);

        emit PoolCreated(
            poolProxyAddress,
            msg.sender, // Creator is the caller with POOL_CREATOR_ROLE
            poolImplementation,
            poolToken, // Include PoolToken address in event
            _stablecoinAddress,
            _fixedAPYBasisPoints,
            _paymentFrequencyDays,
            _minimumInvestmentPeriodDays,
            _principalWithdrawalDelayHours,
            _minimumInvestmentAmount,
            _maximumInvestmentAmount
        );

        return poolProxyAddress;
    }

    function getPools() external view returns (address[] memory) {
        return pools;
    }

    function poolCount() external view returns (uint256) {
        return pools.length;
    }

    function getPoolTokenAddress() external view returns (address) {
        return poolToken;
    }

    /**
     * @notice Authorizes an upgrade. Requires UPGRADER_ROLE.
     */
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
}
