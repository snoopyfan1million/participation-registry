// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ParticipationRegistry} from "../src/ParticipationRegistry.sol";
import {MockIdentity, MockReputation, MockERC20} from "./mocks/Mocks.sol";

/// @dev Drives the registry through random interleavings of every path,
///      including time jumps, so the escrow invariant is tested, not assumed.
contract Handler is Test {
    ParticipationRegistry internal reg;
    MockERC20 internal usdc;
    uint256 internal constant AGENT_ID = 7;
    address internal agentOwner = address(0xA9E27);
    address internal validator = address(0x7A11);
    address internal validatorB = address(0x7B22);
    address internal validatorC = address(0x7C33);
    address internal funder = address(0xF00D);

    constructor(ParticipationRegistry _reg, MockERC20 _usdc) {
        reg = _reg;
        usdc = _usdc;
        vm.deal(funder, type(uint96).max);
        vm.deal(agentOwner, 1 ether);
        usdc.mint(funder, type(uint96).max);
        vm.prank(funder);
        usdc.approve(address(reg), type(uint256).max);
    }

    function create(uint96 rawAmount, uint32 rawDeadline, uint8 rawPanel, bool erc20) external {
        uint256 amount = bound(uint256(rawAmount), 1, 10 ether);
        uint64 deadline = uint64(block.timestamp + bound(uint256(rawDeadline), 1 hours, 30 days));
        uint8 size = uint8(bound(uint256(rawPanel), 1, 3));

        address[] memory p = new address[](size);
        p[0] = validator;
        if (size > 1) p[1] = validatorB;
        if (size > 2) p[2] = validatorC;

        vm.prank(funder);
        if (erc20) {
            reg.createTaskERC20(keccak256(abi.encode(amount, deadline)), deadline, p, address(usdc), amount);
        } else {
            reg.createTask{value: amount}(keccak256(abi.encode(amount, deadline)), deadline, p);
        }
    }

    function claim(uint256 rawId) external {
        uint256 id = _pick(rawId);
        if (id == 0) return;
        if (reg.getTask(id).status != ParticipationRegistry.Status.Open) return;
        vm.prank(agentOwner);
        reg.claim(id, AGENT_ID);
    }

    function submit(uint256 rawId) external {
        uint256 id = _pick(rawId);
        if (id == 0) return;
        if (reg.getTask(id).status != ParticipationRegistry.Status.Claimed) return;
        vm.prank(agentOwner);
        try reg.submit(id, keccak256("evidence")) {} catch {}
    }

    function attest(uint256 rawId, bool pass, uint8 score, uint8 rawWho) external {
        uint256 id = _pick(rawId);
        if (id == 0) return;
        if (reg.getTask(id).status != ParticipationRegistry.Status.Submitted) return;
        address who = _who(rawWho);
        vm.prank(who);
        try reg.attest(id, pass, score % 101) {} catch {}
    }

    function warp(uint32 secs) external {
        vm.warp(block.timestamp + bound(uint256(secs), 1 hours, 10 days));
    }

    function expire(uint256 rawId) external {
        uint256 id = _pick(rawId);
        if (id == 0) return;
        vm.prank(address(0x57A));
        try reg.expire(id) {} catch {}
    }

    function withdrawRefund(uint256 rawId) external {
        uint256 id = _pick(rawId);
        if (id == 0) return;
        vm.prank(funder);
        try reg.withdrawRefund(id) {} catch {}
    }

    function withdrawEth(address who) external {
        address actor = who == address(0) ? agentOwner : funder;
        vm.prank(actor);
        try reg.withdraw(address(0)) {} catch {}
    }

    function withdrawToken() external {
        vm.prank(agentOwner);
        try reg.withdraw(address(usdc)) {} catch {}
        vm.prank(funder);
        try reg.withdraw(address(usdc)) {} catch {}
    }

    function appeal(uint256 rawId) external {
        uint256 id = _pick(rawId);
        if (id == 0) return;
        vm.prank(agentOwner);
        try reg.appeal(id) {} catch {}
    }

    function _who(uint8 rawWho) private view returns (address) {
        uint8 i = uint8(bound(uint256(rawWho), 0, 2));
        if (i == 0) return validator;
        if (i == 1) return validatorB;
        return validatorC;
    }

    function _pick(uint256 rawId) private view returns (uint256) {
        if (reg.taskCount() == 0) return 0;
        return bound(rawId, 1, reg.taskCount());
    }
}

contract InvariantTest is Test {
    ParticipationRegistry internal reg;
    Handler internal handler;
    MockERC20 internal usdc;

    function setUp() public {
        vm.warp(1_700_000_000);
        MockIdentity identity = new MockIdentity();
        MockReputation reputation = new MockReputation();
        usdc = new MockERC20();
        reg = new ParticipationRegistry(address(identity), address(reputation), address(0), 0, "");
        identity.register(7, address(0xA9E27));
        reg.setValidator(address(0x7A11), true);
        reg.setValidator(address(0x7B22), true);
        reg.setValidator(address(0x7C33), true);

        handler = new Handler(reg, usdc);
        targetContract(address(handler));
    }

    /// @dev The contract holds exactly what it owes, in both assets. No path may leak or
    ///      strand value.
    function invariant_ethSolvency() public view {
        assertEq(address(reg).balance, reg.solvency(address(0)));
    }

    function invariant_tokenSolvency() public view {
        assertEq(usdc.balanceOf(address(reg)), reg.solvency(address(usdc)));
    }
}
