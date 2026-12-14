// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IAgentIdentity
/// @notice Subset of the ERC-8004 IdentityRegistry used by this contract.
/// @dev Canonical singleton, same address on ~25 mainnets:
///      0x8004A169FB4a3325136EB29fA0ceB6D2e539a432 (ERC-1967 proxy).
///      Testnets use 0x8004A818BFB912233c491871b3d84c89A494BD9e — never reuse the
///      mainnet address on a testnet. The EIP is still Draft: re-verify onchain
///      (`cast code` + `name()`) before trusting a deployment.
interface IAgentIdentity {
    /// @notice ERC-721 owner of the agent handle. The agentId is the tokenId.
    function ownerOf(uint256 agentId) external view returns (address);

    /// @notice Wallet the agent declared for payments, EIP-712/ERC-1271 verified and
    ///         cleared automatically on transfer. Zero (or a revert) when unset.
    ///         This is the best `payTo` available: prefer it over `ownerOf`.
    function getAgentWallet(uint256 agentId) external view returns (address);
}
