// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {ParticipationRegistry} from "../src/ParticipationRegistry.sol";

/// @notice Deploys the registry against the canonical ERC-8004 registries of the target
///         chain. Testnets use a different pair from mainnet — pass them in, never guess.
///
///   ERC8004_IDENTITY=0x8004A818BFB912233c491871b3d84c89A494BD9e \
///   ERC8004_REPUTATION=0x8004B663056A597Dffe9eCcC1965A193B7388713 \
///   forge script script/Deploy.s.sol --rpc-url $BASE_SEPOLIA_RPC --private-key $X402_DEPLOYER_KEY --broadcast
contract Deploy is Script {
    function run() external returns (ParticipationRegistry registry) {
        address identity = vm.envAddress("ERC8004_IDENTITY");
        address reputation = vm.envAddress("ERC8004_REPUTATION");
        address reviewer = vm.envOr("REVIEWER", msg.sender);
        // 100 USDC (6 decimals) by default; 0 disables the human gate
        uint128 reviewAbove = uint128(vm.envOr("REVIEW_ABOVE", uint256(100e6)));
        string memory feedbackBaseURI = vm.envOr("FEEDBACK_BASE_URI", string(""));

        vm.startBroadcast();
        registry = new ParticipationRegistry(identity, reputation, reviewer, reviewAbove, feedbackBaseURI);
        vm.stopBroadcast();
    }
}
