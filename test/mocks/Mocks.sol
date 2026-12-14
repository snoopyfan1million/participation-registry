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

/// @dev USDC-like faucet token: 6 decimals, optional no-return-bool (USDT style),
///      optional blacklist (USDC really has one) and optional transfer fee.
contract MockERC20 {
    string public name = "USD Coin";
    string public symbol = "USDC";
    uint8 public constant decimals = 6;

    bool public noReturn;
    uint256 public feeBps;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public blacklisted;

    event Transfer(address indexed from, address indexed to, uint256 value);

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function setNoReturn(bool v) external {
        noReturn = v;
    }

    function setFeeBps(uint256 v) external {
        feeBps = v;
    }

    function setBlacklisted(address who, bool v) external {
        blacklisted[who] = v;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        _ret();
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        _ret();
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        require(!blacklisted[from] && !blacklisted[to], "blacklisted");
        balanceOf[from] -= amount;
        balanceOf[to] += (amount * (10_000 - feeBps)) / 10_000;
        emit Transfer(from, to, amount);
    }

    /// @dev Return no data at all, the way USDT does.
    function _ret() private view {
        if (noReturn) {
            assembly {
                return(0, 0)
            }
        }
    }
}
