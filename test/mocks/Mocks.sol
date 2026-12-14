// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IAgentIdentity} from "../../src/interfaces/IAgentIdentity.sol";
import {IReputationRegistry} from "../../src/interfaces/IReputationRegistry.sol";

/// @dev Stand-in for the canonical ERC-8004 IdentityRegistry: an ERC-721 whose
///      tokenId is the agentId. Unknown ids revert, as the real one does.
contract MockIdentity {
    mapping(uint256 => address) public ownerOf;
    mapping(uint256 => address) internal _wallet;
    mapping(uint256 => bool) private _minted;

    /// @dev ERC-8004 lets the owner declare a payment wallet; it wins over ownerOf.
    function setAgentWallet(uint256 agentId, address wallet) external {
        _wallet[agentId] = wallet;
    }

    function getAgentWallet(uint256 agentId) external view returns (address) {
        return _wallet[agentId];
    }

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
    string public lastTag1;
    string public lastEndpoint;
    string public lastURI;
    bytes32 public lastHash;

    function setRevert(bool v) external {
        toggleRevert = v;
    }

    function giveFeedback(
        uint256 agentId,
        int128 value,
        uint8,
        string calldata tag1,
        string calldata,
        string calldata endpoint,
        string calldata uri,
        bytes32 proofHash
    ) external {
        require(!toggleRevert, "paused");
        calls++;
        lastAgentId = agentId;
        lastTag1 = tag1;
        lastEndpoint = endpoint;
        lastURI = uri;
        lastHash = proofHash;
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

    /// @dev USDC exposes these two; the EIP-712 domain for EIP-3009 is built from them.
    function version() external pure returns (string memory) {
        return "2";
    }

    // ---------------------------------------------------------------- EIP-3009

    bytes32 private constant _AUTH_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );

    mapping(address => mapping(bytes32 => bool)) public authorizationState;

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes("2")),
                block.chainid,
                address(this)
            )
        );
    }

    /// @notice Gasless transfer: the payer signed offchain, whoever calls pays the gas.
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external {
        require(block.timestamp > validAfter, "auth not yet valid");
        require(block.timestamp < validBefore, "auth expired");
        require(!authorizationState[from][nonce], "auth used");

        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                DOMAIN_SEPARATOR(),
                keccak256(abi.encode(_AUTH_TYPEHASH, from, to, value, validAfter, validBefore, nonce))
            )
        );
        require(_recover(digest, signature) == from, "bad signature");

        authorizationState[from][nonce] = true;
        _move(from, to, value);
    }

    function _recover(bytes32 digest, bytes calldata signature) private pure returns (address) {
        require(signature.length == 65, "bad length");
        bytes32 r = bytes32(signature[0:32]);
        bytes32 s = bytes32(signature[32:64]);
        uint8 v = uint8(signature[64]);
        if (v < 27) v += 27;
        return ecrecover(digest, v, r, s);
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
