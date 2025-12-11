// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {ERC721EnumerableUpgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC721/extensions/ERC721EnumerableUpgradeable.sol";
import {ERC721Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC721/ERC721Upgradeable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Accountant} from "./libraries/Accountant.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";
import {DecentralPool} from "./DecentralPool.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";

/**
 * @title PoolToken
 * @notice ERC721Enumerable token representing LP positions in various DecentralPools. Stores reward tracking state.
 * @dev Uses AccessControl for both internal pool roles (POOL_ROLE, BURNER_ROLE) and external admin functions.
 */
contract PoolToken is
    Initializable,
    ERC721Upgradeable,
    ERC721EnumerableUpgradeable,
    AccessControlUpgradeable,
    UUPSUpgradeable
{
    using Strings for uint256;

    // --- Structs ---
    struct TokenInfo {
        address pool; // The DecentralPool this token belongs to
        uint256 principalAmount; // Initial principal deposited (in stablecoin base units)
        uint256 principalRedeemed; // Principal already withdrawn
        uint256 rewardDebt; // Accumulated rewards already accounted for (scaled by Accountant.REWARD_PRECISION)
        uint256 createdAt; // Timestamp of minting
        uint256 lastYieldPayoutTime; // Timestamp of last yield withdrawal for frequency check
    }

    // --- State Variables ---
    string private _baseTokenURI; // Base URI for token metadata

    // --- Roles ---
    bytes32 public constant POOL_ROLE = keccak256("POOL_ROLE"); // Role granted to valid DecentralPool contracts to mint/update tokens
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE"); // Can be granted to pools or admin to burn tokens
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE"); // Role for managing base URI and potentially other settings
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE"); // Role for upgrading the contract

    // --- State ---
    uint256 private _nextTokenId;
    mapping(uint256 => TokenInfo) public tokenInfo;

    event TokenMinted(
        address indexed owner,
        address indexed pool,
        uint256 indexed tokenId,
        uint256 principalAmount,
        uint256 initialRewardDebt
    );
    event RewardDebtUpdated(uint256 indexed tokenId, uint256 newRewardDebt);
    event LastYieldPayoutTimeUpdated(
        uint256 indexed tokenId,
        uint256 newTimestamp
    );
    event PrincipalRedemptionRecorded(
        uint256 indexed tokenId,
        uint256 principalRedeemedDelta,
        uint256 newPrincipalRedeemed
    );
    event TokenBurned(uint256 indexed tokenId);
    event BaseURISet(string newBaseURI);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes the PoolToken contract.
     * @param _name The name of the token (e.g., "Decentral Pool Token").
     * @param _symbol The symbol of the token (e.g., "DPT").
     * @param initialBaseURI The initial base URI for token metadata.
     * @param _initialAdmin Address to grant the default admin role (DEFAULT_ADMIN_ROLE) for all AccessControl features.
     */
    function initialize(
        string memory _name,
        string memory _symbol,
        string memory initialBaseURI,
        address _initialAdmin // Combined admin role
    ) public initializer {
        // Call initializers for all parent contracts
        __ERC721_init(_name, _symbol);
        __ERC721Enumerable_init();
        __AccessControl_init(); // Only one AccessControl init needed
        // Remove __AccessManaged_init
        __UUPSUpgradeable_init();

        // Grant all admin roles to the initial admin
        _grantRole(DEFAULT_ADMIN_ROLE, _initialAdmin);
        _grantRole(ADMIN_ROLE, _initialAdmin);
        _grantRole(UPGRADER_ROLE, _initialAdmin);
        _grantRole(BURNER_ROLE, _initialAdmin); // Admin can also burn

        // Set role admins
        _setRoleAdmin(POOL_ROLE, ADMIN_ROLE); // Admin manages pool registration
        _setRoleAdmin(BURNER_ROLE, ADMIN_ROLE); // Admin manages who can burn (besides pools themselves)
        _setRoleAdmin(ADMIN_ROLE, DEFAULT_ADMIN_ROLE); // Default admin manages the admin role
        _setRoleAdmin(UPGRADER_ROLE, ADMIN_ROLE); // Admin manages the upgrader role

        if (bytes(initialBaseURI).length > 0) {
            _baseTokenURI = initialBaseURI;
        }

        _nextTokenId = 1; // Start token IDs from 1
    }

    /**
     * @notice Returns the base URI set for token metadata.
     */
    function _baseURI() internal view override returns (string memory) {
        return _baseTokenURI;
    }

    /**
     * @notice Sets the base URI for constructing token URIs. Requires ADMIN_ROLE.
     * @param baseURI_ The new base URI string (should usually end with '/').
     */
    function setBaseURI(string memory baseURI_) external onlyRole(ADMIN_ROLE) {
        _baseTokenURI = baseURI_;
        emit BaseURISet(baseURI_);
    }

    /**
     * @notice Grants POOL_ROLE and BURNER_ROLE to a pool contract. Requires ADMIN_ROLE.
     */
    function registerPool(address _poolAddress) external onlyRole(ADMIN_ROLE) {
        _grantRole(POOL_ROLE, _poolAddress);
        _grantRole(BURNER_ROLE, _poolAddress); // Pools need burner role to burn their own tokens upon withdrawal
    }

    /**
     * @notice Revokes POOL_ROLE and BURNER_ROLE from a pool contract. Requires ADMIN_ROLE.
     */
    function unregisterPool(
        address _poolAddress
    ) external onlyRole(ADMIN_ROLE) {
        revokeRole(POOL_ROLE, _poolAddress);
        revokeRole(BURNER_ROLE, _poolAddress);
    }

    /**
     * @notice Mints a new token. Only callable by registered pools (POOL_ROLE).
     * @param _to The recipient of the NFT.
     * @param _principalAmount The principal amount deposited.
     * @param _pool The address of the calling pool contract.
     * @param _initialRewardDebt The reward debt calculated at the time of minting.
     * @return The ID of the minted token.
     */
    function mint(
        address _to,
        uint256 _principalAmount,
        address _pool,
        uint256 _initialRewardDebt
    ) external onlyRole(POOL_ROLE) returns (uint256) {
        require(msg.sender == _pool, "PoolToken: Caller must be the pool");

        uint256 tokenId = _nextTokenId;
        _nextTokenId++;

        tokenInfo[tokenId] = TokenInfo({
            pool: _pool,
            principalAmount: _principalAmount,
            principalRedeemed: 0,
            rewardDebt: _initialRewardDebt, // Set initial debt
            createdAt: block.timestamp,
            lastYieldPayoutTime: block.timestamp // Start payout timer from mint
        });

        // Emit event before external call (_safeMint can call onERC721Received)
        emit TokenMinted(
            _to,
            _pool,
            tokenId,
            _principalAmount,
            _initialRewardDebt
        );

        _safeMint(_to, tokenId);
        return tokenId;
    }

    /**
     * @notice Records principal redemption. Only callable by the token's pool (POOL_ROLE).
     * @param _tokenId The ID of the token.
     * @param _principalRedeemedDelta Amount of principal being redeemed now.
     */
    function recordPrincipalRedemption(
        uint256 _tokenId,
        uint256 _principalRedeemedDelta
    ) external onlyRole(POOL_ROLE) {
        TokenInfo storage info = tokenInfo[_tokenId];
        require(
            msg.sender == info.pool,
            "PoolToken: Caller must be the token's pool"
        );
        _requireMinted(_tokenId);

        info.principalRedeemed =
            info.principalRedeemed +
            _principalRedeemedDelta;

        require(
            info.principalRedeemed <= info.principalAmount,
            "PoolToken: Cannot redeem more principal than deposited"
        );

        emit PrincipalRedemptionRecorded(
            _tokenId,
            _principalRedeemedDelta,
            info.principalRedeemed
        );
    }

    /**
     * @notice Updates the reward debt for a token after yield withdrawal. Only callable by the token's pool (POOL_ROLE).
     * @param _tokenId The ID of the token.
     * @param _newRewardDebt The new reward debt value (scaled).
     */
    function updateRewardDebt(
        uint256 _tokenId,
        uint256 _newRewardDebt
    ) external onlyRole(POOL_ROLE) {
        TokenInfo storage info = tokenInfo[_tokenId];
        require(
            msg.sender == info.pool,
            "PoolToken: Caller must be the token's pool"
        );
        _requireMinted(_tokenId);

        info.rewardDebt = _newRewardDebt;
        emit RewardDebtUpdated(_tokenId, _newRewardDebt);
    }

    /**
     * @notice Updates the last yield payout time for a token. Only callable by the token's pool (POOL_ROLE).
     * @param _tokenId The ID of the token.
     * @param _newTimestamp The new timestamp.
     */
    function updateLastYieldPayoutTime(
        uint256 _tokenId,
        uint256 _newTimestamp
    ) external onlyRole(POOL_ROLE) {
        TokenInfo storage info = tokenInfo[_tokenId];
        require(
            msg.sender == info.pool,
            "PoolToken: Caller must be the token's pool"
        );
        _requireMinted(_tokenId);

        info.lastYieldPayoutTime = _newTimestamp;
        emit LastYieldPayoutTimeUpdated(_tokenId, _newTimestamp);
    }

    /**
     * @notice Burns a token. Only callable by addresses with BURNER_ROLE (via AccessControl).
     * Requires the token's principal to be fully redeemed.
     * @param _tokenId The ID of the token to burn.
     */
    function burn(uint256 _tokenId) external onlyRole(BURNER_ROLE) {
        TokenInfo storage info = tokenInfo[_tokenId];
        address owner = ownerOf(_tokenId); // Reverts if not exists, also checks existence

        require(
            info.principalRedeemed == info.principalAmount,
            "PoolToken: Principal not fully redeemed"
        );

        _burn(_tokenId);
        delete tokenInfo[_tokenId];

        emit TokenBurned(_tokenId);
    }

    // --- View Functions ---
    function getTokenInfo(
        uint256 _tokenId
    ) external view returns (TokenInfo memory) {
        _requireMinted(_tokenId); // Reverts if token doesn't exist
        return tokenInfo[_tokenId];
    }

    function isPoolRegistered(
        address _poolAddress
    ) external view returns (bool) {
        return hasRole(POOL_ROLE, _poolAddress);
    }

    /**
     * @notice Returns the URI for a given token ID. Constructs a data URI with JSON metadata.
     * @dev Reverts if the token does not exist. Simplified to avoid stack issues.
     */
    function tokenURI(
        uint256 tokenId
    ) public view override returns (string memory) {
        _requireMinted(tokenId); // Ensure token exists
        string memory base = _baseURI();
        // If base URI is set, concatenate it with the token ID.
        // Otherwise, return an empty string.
        return
            bytes(base).length > 0
                ? string(abi.encodePacked(base, tokenId.toString()))
                : "";
    }

    /**
     * @notice Authorizes an upgrade. Requires UPGRADER_ROLE.
     */
    function _authorizeUpgrade(
        address newImplementation
    ) internal override onlyRole(UPGRADER_ROLE) {}

    // Override to resolve conflict between ERC721EnumerableUpgradeable and ERC721Upgradeable
    function _update(
        address to,
        uint256 tokenId,
        address auth
    )
        internal
        override(ERC721EnumerableUpgradeable, ERC721Upgradeable)
        returns (address)
    {
        return super._update(to, tokenId, auth);
    }

    // Override to resolve conflict between ERC721EnumerableUpgradeable and ERC721Upgradeable
    function _increaseBalance(
        address account,
        uint128 amount
    ) internal override(ERC721EnumerableUpgradeable, ERC721Upgradeable) {
        super._increaseBalance(account, amount);
    }

    // Override required function for OpenZeppelin compatibility
    function supportsInterface(
        bytes4 interfaceId
    )
        public
        view
        override(
            ERC721Upgradeable,
            ERC721EnumerableUpgradeable,
            AccessControlUpgradeable
        )
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }

    // Re-implemented check as OZ doesn't expose _requireMinted directly
    // It relies on _ownerOf reverting for non-existent tokens.
    function _requireMinted(uint256 tokenId) internal view virtual {
        require(
            _ownerOf(tokenId) != address(0),
            "PoolToken: Token does not exist or has been burned"
        );
    }

    /**
     * @notice Used once during migration to back-date `createdAt` and
     *         zero the yield-frequency timer.
     */
    function adminSetTokenTimestamps(
        uint256 tokenId,
        uint256 createdAt,
        uint256 lastPayout
    ) external onlyRole(ADMIN_ROLE) {
        _requireMinted(tokenId);
        TokenInfo storage info = tokenInfo[tokenId];
        info.createdAt = createdAt;
        info.lastYieldPayoutTime = lastPayout;
    }
}
