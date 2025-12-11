// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title IERC20Decimals
 * @dev Interface that extends IERC20 with the decimals function.
 */
interface IERC20Decimals is IERC20 {
    /**
     * @dev Returns the number of decimals used by the token
     */
    function decimals() external view returns (uint8);
}
