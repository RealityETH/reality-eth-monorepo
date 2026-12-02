// SPDX-License-Identifier: GPL-3.0-only

pragma solidity ^0.8.4;

interface IArbitratorErrors {
    /// @notice The arbitrator must have set a non-zero fee for the question
    error TheArbitratorMustHaveSetANonZeroFeeForTheQuestion();
    /// @notice The arbitration fee must be paid in full in a single call
    error ArbitrationFeeMustBePaidInFull();
    /// @notice An ERC20 token transfer returned false
    error TokenTransferFailed();
    /// @notice The recipient address must not be the zero address
    error RecipientMustNotBeZero();
    /// @notice The native-value transfer in withdraw() failed
    error WithdrawFailed();
}
