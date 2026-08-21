// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IYieldSplitter
/// @notice Minimal hook interface the YieldToken uses to checkpoint holders
///         before any balance change, so accrued yield can never be
///         double-claimed or transferred away.
interface IYieldSplitter {
    /// @notice Checkpoint a YT holder's accrued yield. Callable only by the YT.
    /// @param user The holder whose yield accounting must be settled to date.
    function checkpointYield(address user) external;
}
