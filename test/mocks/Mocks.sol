// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IAgentIdentity} from "../../src/interfaces/IAgentIdentity.sol";
import {IReputationRegistry} from "../../src/interfaces/IReputationRegistry.sol";

/// @dev Stand-in for the canonical ERC-8004 IdentityRegistry: an ERC-721 whose
///      tokenId is the agentId. Unknown ids revert, as the real one does.
contract MockIdentity {
    mapping(uint256 => address) public ownerOf;
    mapping(uint256 => bool) private _minted;

    function register(uint256 agentId, address to) external {
        require(!_minted[agentId], "minted");
        _minted[agentId] = true;
        ownerOf[agentId] = to;
    }

    function ownerOfReverting(uint256 agentId) external view returns (address) {
        return ownerOf[agentId];
    }
}

/// @dev Records giveFeedback calls. `toggleRevert` simulates a paused registry.
contract MockReputation {
    bool public toggleRevert;
    uint256 public calls;
    uint256 public lastAgentId;
    int128 public lastValue;

    function setRevert(bool v) external {
        toggleRevert = v;
    }

    function giveFeedback(
        uint256 agentId,
        int128 value,
        uint8,
        string calldata,
        string calldata,
        string calldata,
        string calldata,
        bytes32
    ) external {
        require(!toggleRevert, "paused");
        calls++;
        lastAgentId = agentId;
        lastValue = value;
    }
}
