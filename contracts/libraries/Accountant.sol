// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import "solmate/src/utils/FixedPointMathLib.sol";

/**
 * @title Accountant Library
 * @notice Handles yield calculations for Decentral pools using Solmate FixedPointMathLib.
 */
library Accountant {
    using FixedPointMathLib for uint256;

    // --- Constants ---
    uint256 public constant WAD = 1e18; // Standard 18 decimals for fixed-point math

    // Using a higher precision factor for reward calculations to minimize rounding errors over time.
    // Rewards Per Share can grow large, so precision helps. 1e27 is often used.
    uint256 public constant REWARD_PRECISION = 1e27;

    uint256 private constant DAYS_PER_YEAR = 365;
    uint256 private constant SECONDS_PER_DAY = 86400;
    uint256 private constant SECONDS_PER_YEAR = DAYS_PER_YEAR * SECONDS_PER_DAY; // 31,536,000

    /**
     * @notice Calculates the fixed daily rate from an annual rate (APY).
     * @param _apyWad The annual percentage yield (scaled by WAD, e.g., 18% = 0.18e18).
     * @return The daily rate (scaled by WAD).
     */
    function calculateDailyRateWad(uint256 _apyWad) internal pure returns (uint256) {
        // dailyRate = apy / 365
        // Using mulDivDown for precision: (_apyWad * 1 WAD) / (365 * WAD) effectively cancels WAD
        return FixedPointMathLib.mulDivDown(_apyWad, 1, DAYS_PER_YEAR);
    }

    /**
     * @notice Calculates yield for a given principal over a specific time period using fixed APY.
     * @param _principal The principal amount (in base units, e.g., USDT wei with 6 decimals).
     * @param _apyWad The annual percentage yield (scaled by WAD).
     * @param _startTime The start timestamp of the period.
     * @param _endTime The end timestamp of the period.
     * @return yieldEarned The calculated yield for the period (in base units).
     */
    function calculateYield(uint256 _principal, uint256 _apyWad, uint256 _startTime, uint256 _endTime)
        internal
        pure
        returns (uint256 yieldEarned)
    {
        if (_endTime <= _startTime || _principal == 0 || _apyWad == 0) {
            return 0;
        }

        uint256 timeDifferenceSeconds = _endTime - _startTime;

        // Calculate TimeFraction = TimeDiff / SecondsPerYear (scaled by WAD)
        uint256 timeFractionWad = timeDifferenceSeconds.mulDivDown(WAD, SECONDS_PER_YEAR);

        // yield = principal * apyWad * timeFractionWad / WAD / WAD
        // Use mulWadDown which divides by WAD automatically
        yieldEarned = _principal.mulWadDown(_apyWad).mulWadDown(timeFractionWad);

        return yieldEarned;
    }

    /**
     * @notice Calculates the increase in reward per share based on accrued rewards.
     * @param _rewardAccrued Total reward accrued during the period (in stablecoin base units).
     * @param _totalPrincipalShares Total principal backing the shares (in stablecoin base units).
     * @return The increase in reward per share (scaled by REWARD_PRECISION).
     */
    function calculateRewardPerShareIncrease(uint256 _rewardAccrued, uint256 _totalPrincipalShares)
        internal
        pure
        returns (uint256)
    {
        if (_totalPrincipalShares == 0) {
            return 0;
        }
        // Increase = RewardAccrued * REWARD_PRECISION / TotalPrincipal
        // Use Solmate's mulDivDown for this calculation.
        return _rewardAccrued.mulDivDown(REWARD_PRECISION, _totalPrincipalShares);
    }
}
