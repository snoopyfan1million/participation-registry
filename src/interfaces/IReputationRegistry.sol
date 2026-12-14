// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IReputationRegistry
/// @notice Subset of the ERC-8004 ReputationRegistry.
/// @dev Canonical singleton: 0x8004BAa17C55a88189AE136b182e5fdA19dE9b63 (mainnet).
///      Feedback is client-attested and the registry rejects the agent's own owner
///      and operators, so this contract can only post as a *client*.
///      Values are fixed point: score 87 with valueDecimals 0.
interface IReputationRegistry {
    function giveFeedback(
        uint256 agentId,
        int128 value,
        uint8 valueDecimals,
        string calldata tag1,
        string calldata tag2,
        string calldata endpoint,
        string calldata feedbackURI,
        bytes32 feedbackHash
    ) external;
}
