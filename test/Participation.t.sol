// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ParticipationRegistry} from "../src/ParticipationRegistry.sol";
import {MockIdentity, MockReputation} from "./mocks/Mocks.sol";

contract ParticipationTest is Test {
    ParticipationRegistry internal reg;
    MockIdentity internal identity;
    MockReputation internal reputation;

    address internal funder = address(0xF00D);
    address internal agentOwner = address(0xA9E27);
    address internal validator = address(0x7A11);
    address internal stranger = address(0x57A);

    uint256 internal constant AGENT_ID = 42;
    uint256 internal constant AMOUNT = 1 ether;
    uint64 internal deadline;

    function setUp() public {
        vm.warp(1_700_000_000);
        deadline = uint64(block.timestamp + 7 days);

        identity = new MockIdentity();
        reputation = new MockReputation();
        reg = new ParticipationRegistry(address(identity), address(reputation));
        identity.register(AGENT_ID, agentOwner);
        reg.setValidator(validator, true);

        vm.deal(funder, 1_000 ether);
        vm.deal(agentOwner, 1 ether);
        vm.deal(stranger, 1 ether);
    }

    // ------------------------------------------------------------- helpers

    function _create() internal returns (uint256) {
        vm.prank(funder);
        return reg.createTask{value: AMOUNT}(keccak256("spec"), deadline);
    }

    function _claimed() internal returns (uint256 taskId) {
        taskId = _create();
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
    }

    function _submitted() internal returns (uint256 taskId) {
        taskId = _claimed();
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));
    }

    // ------------------------------------------------------------- funding

    function test_constructor_revertsOnZeroIdentity() public {
        vm.expectRevert(ParticipationRegistry.ZeroAddress.selector);
        new ParticipationRegistry(address(0), address(reputation));
    }

    function test_createTask_locksFunds() public {
        uint256 taskId = _create();
        ParticipationRegistry.Task memory t = reg.getTask(taskId);
        assertEq(t.funder, funder);
        assertEq(t.amount, AMOUNT);
        assertEq(uint8(t.status), uint8(ParticipationRegistry.Status.Open));
        assertEq(reg.totalLocked(), AMOUNT);
        assertEq(address(reg).balance, AMOUNT);
    }

    function test_createTask_revertsOnZeroValue() public {
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.BadAmount.selector);
        reg.createTask{value: 0}(keccak256("spec"), deadline);
    }

    function test_createTask_revertsOnShortDeadline() public {
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.BadDuration.selector);
        reg.createTask{value: AMOUNT}(keccak256("spec"), uint64(block.timestamp + 10 minutes));
    }

    // ------------------------------------------------------------- claiming

    function test_claim_bindsAgentAndOwner() public {
        uint256 taskId = _claimed();
        ParticipationRegistry.Task memory t = reg.getTask(taskId);
        assertEq(t.agentId, AGENT_ID);
        assertEq(t.agentOwner, agentOwner);
        assertEq(uint8(t.status), uint8(ParticipationRegistry.Status.Claimed));
    }

    function test_claim_onlyAgentOwner() public {
        uint256 taskId = _create();
        vm.prank(stranger);
        vm.expectRevert(ParticipationRegistry.NotAgentOwner.selector);
        reg.claim(taskId, AGENT_ID);
    }

    function test_claim_revertsOnUnregisteredAgent() public {
        uint256 taskId = _create();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ParticipationRegistry.AgentNotRegistered.selector, 999));
        reg.claim(taskId, 999);
    }

    function test_claim_twiceReverts() public {
        uint256 taskId = _create();
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        // second claim on a Claimed task hits the status guard first
        vm.prank(agentOwner);
        vm.expectRevert(
            abi.encodeWithSelector(
                ParticipationRegistry.WrongStatus.selector, taskId, ParticipationRegistry.Status.Open
            )
        );
        reg.claim(taskId, AGENT_ID);
    }

    // ------------------------------------------------------------- evidence

    function test_submit_storesHash() public {
        uint256 taskId = _submitted();
        assertEq(reg.getTask(taskId).evidenceHash, keccak256("evidence"));
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Submitted));
    }

    function test_submit_revertsOnEmptyEvidence() public {
        uint256 taskId = _claimed();
        vm.prank(agentOwner);
        vm.expectRevert(ParticipationRegistry.NoEvidence.selector);
        reg.submit(taskId, bytes32(0));
    }

    function test_submit_revertsAfterDeadline() public {
        uint256 taskId = _claimed();
        vm.warp(deadline + 1);
        vm.prank(agentOwner);
        vm.expectRevert(ParticipationRegistry.BadDeadline.selector);
        reg.submit(taskId, keccak256("late"));
    }

    // ------------------------------------------------------------- attestation

    function test_attest_pass_paysAgentAndMirrorsFeedback() public {
        uint256 taskId = _submitted();
        uint256 before = agentOwner.balance;

        vm.prank(validator);
        reg.attest(taskId, true, 88);

        assertEq(agentOwner.balance, before + AMOUNT);
        assertEq(reg.totalLocked(), 0);
        assertEq(address(reg).balance, 0);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Passed));
        assertEq(reputation.calls(), 1);
        assertEq(reputation.lastAgentId(), AGENT_ID);
        assertEq(reputation.lastValue(), 88);
    }

    function test_attest_pass_survivesBrokenReputationRegistry() public {
        uint256 taskId = _submitted();
        reputation.setRevert(true);
        uint256 before = agentOwner.balance;

        vm.prank(validator);
        reg.attest(taskId, true, 90);

        assertEq(agentOwner.balance, before + AMOUNT, "payout must not depend on reputation");
        assertEq(reputation.calls(), 0);
    }

    function test_attest_fail_holdsFundsForDisputeWindow() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 30);

        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Failed));
        assertEq(address(reg).balance, AMOUNT);
        assertEq(reg.totalLocked(), AMOUNT);
    }

    function test_attest_onlyValidator() public {
        uint256 taskId = _submitted();
        vm.prank(stranger);
        vm.expectRevert(ParticipationRegistry.NotValidator.selector);
        reg.attest(taskId, true, 100);
    }

    function test_attest_revertsOnBadScore() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        vm.expectRevert(ParticipationRegistry.BadScore.selector);
        reg.attest(taskId, true, 101);
    }

    // ------------------------------------------------------------- appeal

    function test_appeal_reopensTaskOnce() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 20);

        vm.prank(agentOwner);
        reg.appeal(taskId);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Submitted));

        vm.prank(validator);
        reg.attest(taskId, false, 10);

        vm.prank(agentOwner);
        vm.expectRevert(abi.encodeWithSelector(ParticipationRegistry.AlreadyAppealed.selector, taskId));
        reg.appeal(taskId);
    }

    function test_appeal_revertsAfterDisputeWindow() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 20);
        vm.warp(block.timestamp + 2 days);

        vm.prank(agentOwner);
        vm.expectRevert(abi.encodeWithSelector(ParticipationRegistry.DisputeWindowOpen.selector, taskId));
        reg.appeal(taskId);
    }

    // ------------------------------------------------------------- refunds

    function test_withdrawRefund_afterWindow() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 20);

        uint256 before = funder.balance;
        vm.warp(block.timestamp + 2 days);
        vm.prank(funder);
        reg.withdrawRefund(taskId);

        assertEq(funder.balance, before + AMOUNT);
        assertEq(reg.totalLocked(), 0);
    }

    function test_withdrawRefund_blockedBeforeWindow() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 20);

        vm.prank(funder);
        vm.expectRevert(abi.encodeWithSelector(ParticipationRegistry.DisputeWindowOpen.selector, taskId));
        reg.withdrawRefund(taskId);
    }

    function test_withdrawRefund_blockedWhileAppealed() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 20);
        vm.prank(agentOwner);
        reg.appeal(taskId);

        vm.warp(block.timestamp + 3 days);
        vm.prank(funder);
        vm.expectRevert(
            abi.encodeWithSelector(
                ParticipationRegistry.WrongStatus.selector, taskId, ParticipationRegistry.Status.Failed
            )
        );
        reg.withdrawRefund(taskId);
    }

    function test_withdrawRefund_onlyFunder() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 20);
        vm.warp(block.timestamp + 2 days);

        vm.prank(stranger);
        vm.expectRevert(ParticipationRegistry.NotOwner.selector);
        reg.withdrawRefund(taskId);
    }

    // ------------------------------------------------------------- expiry

    function test_expire_refundsOpenTaskToFunder() public {
        uint256 taskId = _create();
        vm.warp(deadline + 1);
        uint256 before = funder.balance;

        vm.prank(stranger); // anyone may expire
        reg.expire(taskId);

        assertEq(funder.balance, before + AMOUNT);
        assertEq(reg.totalLocked(), 0);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Expired));
    }

    function test_expire_refundsSubmittedTaskPastDeadline() public {
        uint256 taskId = _submitted();
        vm.warp(deadline + 1);
        reg.expire(taskId);
        assertEq(reg.totalLocked(), 0);
    }

    function test_expire_blockedBeforeDeadline() public {
        uint256 taskId = _create();
        vm.expectRevert(ParticipationRegistry.BadDeadline.selector);
        reg.expire(taskId);
    }

    function test_expire_blockedWhenPassed() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, true, 100);

        vm.warp(deadline + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ParticipationRegistry.WrongStatus.selector, taskId, ParticipationRegistry.Status.Claimed
            )
        );
        reg.expire(taskId);
    }

    // ------------------------------------------------------------- fuzz

    /// @dev Whatever the amount, the payee receives exactly it and nothing stays locked.
    function testFuzz_passPaysExactAmount(uint96 rawAmount) public {
        uint256 amount = bound(uint256(rawAmount), 1, 100 ether);
        vm.deal(funder, amount);

        vm.prank(funder);
        uint256 taskId = reg.createTask{value: amount}(keccak256("spec"), deadline);
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));

        uint256 before = agentOwner.balance;
        vm.prank(validator);
        reg.attest(taskId, true, 100);

        assertEq(agentOwner.balance - before, amount);
        assertEq(reg.totalLocked(), 0);
        assertEq(address(reg).balance, 0);
    }

    function testFuzz_noAttestationWithoutValidatorRole(address caller) public {
        uint256 taskId = _submitted();
        vm.assume(caller != validator && caller != address(0));

        vm.prank(caller);
        vm.expectRevert(ParticipationRegistry.NotValidator.selector);
        reg.attest(taskId, true, 50);
    }
}
