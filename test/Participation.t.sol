// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ParticipationRegistry} from "../src/ParticipationRegistry.sol";
import {MockIdentity, MockReputation, MockERC20} from "./mocks/Mocks.sol";

contract ParticipationTest is Test {
    ParticipationRegistry internal reg;
    MockIdentity internal identity;
    MockReputation internal reputation;
    MockERC20 internal usdc;

    address internal funder = address(0xF00D);
    address internal agentOwner = address(0xA9E27);
    address internal validator = address(0x7A11);
    address internal validatorB = address(0x7B22);
    address internal validatorC = address(0x7C33);
    address internal validatorD = address(0x7D44);
    address internal stranger = address(0x57A);
    address internal reviewer = address(0x9E47);
    address internal agentWallet = address(0x77A11);

    uint256 internal constant AGENT_ID = 42;
    uint256 internal constant AMOUNT = 1 ether;
    uint64 internal deadline;

    function setUp() public virtual {
        vm.warp(1_700_000_000);
        deadline = uint64(block.timestamp + 7 days);

        identity = new MockIdentity();
        reputation = new MockReputation();
        usdc = new MockERC20();
        reg = new ParticipationRegistry(
            address(identity), address(reputation), reviewer, 0, "https://example.test/feedback"
        );
        identity.register(AGENT_ID, agentOwner);
        reg.setValidator(validator, true);
        reg.setValidator(validatorB, true);
        reg.setValidator(validatorC, true);
        reg.setValidator(validatorD, true);

        vm.deal(funder, 1_000 ether);
        vm.deal(agentOwner, 1 ether);
        vm.deal(stranger, 1 ether);

        usdc.mint(funder, 1_000e6);
        vm.prank(funder);
        usdc.approve(address(reg), type(uint256).max);
    }

    function _withdraw(address who, address token) internal {
        vm.prank(who);
        reg.withdraw(token);
    }

    // ------------------------------------------------------------- helpers

    function _panel1() internal view returns (address[] memory p) {
        p = new address[](1);
        p[0] = validator;
    }

    function _panel3() internal view returns (address[] memory p) {
        p = new address[](3);
        p[0] = validator;
        p[1] = validatorB;
        p[2] = validatorC;
    }

    function _create() internal returns (uint256) {
        vm.prank(funder);
        return reg.createTask{value: AMOUNT}(keccak256("spec"), deadline, _panel1());
    }

    function _createWithPanel(address[] memory panel) internal returns (uint256) {
        vm.prank(funder);
        return reg.createTask{value: AMOUNT}(keccak256("spec"), deadline, panel);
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
        new ParticipationRegistry(address(0), address(reputation), reviewer, 0, "");
    }

    function test_createTask_locksFunds() public {
        uint256 taskId = _create();
        ParticipationRegistry.Task memory t = reg.getTask(taskId);
        assertEq(t.funder, funder);
        assertEq(t.amount, AMOUNT);
        assertEq(uint8(t.status), uint8(ParticipationRegistry.Status.Open));
        assertEq(reg.lockedOf(reg.ETH()), AMOUNT);
        assertEq(address(reg).balance, AMOUNT);
    }

    function test_createTask_revertsOnZeroValue() public {
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.BadAmount.selector);
        reg.createTask{value: 0}(keccak256("spec"), deadline, _panel1());
    }

    function test_createTask_revertsOnShortDeadline() public {
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.BadDuration.selector);
        reg.createTask{value: AMOUNT}(keccak256("spec"), uint64(block.timestamp + 10 minutes), _panel1());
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

        // deciding credits, it does not push
        assertEq(agentOwner.balance, before);
        assertEq(reg.pendingOf(reg.ETH(), agentOwner), AMOUNT);
        assertEq(reg.lockedOf(reg.ETH()), 0);
        assertEq(reg.solvency(reg.ETH()), AMOUNT);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Passed));
        assertEq(reputation.calls(), 1);
        assertEq(reputation.lastAgentId(), AGENT_ID);
        assertEq(reputation.lastValue(), 88);

        _withdraw(agentOwner, reg.ETH());
        assertEq(agentOwner.balance, before + AMOUNT);
        assertEq(address(reg).balance, 0);
        assertEq(reg.pendingOf(reg.ETH(), agentOwner), 0);
    }

    function test_attest_pass_survivesBrokenReputationRegistry() public {
        uint256 taskId = _submitted();
        reputation.setRevert(true);
        uint256 before = agentOwner.balance;

        vm.prank(validator);
        reg.attest(taskId, true, 90);

        assertEq(reg.pendingOf(reg.ETH(), agentOwner), AMOUNT, "payout must not depend on reputation");
        _withdraw(agentOwner, reg.ETH());
        assertEq(agentOwner.balance, before + AMOUNT);
        assertEq(reputation.calls(), 0);
    }

    function test_attest_fail_holdsFundsForDisputeWindow() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 30);

        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Failed));
        assertEq(address(reg).balance, AMOUNT);
        assertEq(reg.lockedOf(reg.ETH()), AMOUNT);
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

        assertEq(funder.balance, before, "credits, does not push");
        _withdraw(funder, reg.ETH());
        assertEq(funder.balance, before + AMOUNT);
        assertEq(reg.lockedOf(reg.ETH()), 0);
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

        assertEq(funder.balance, before, "credits, does not push");
        _withdraw(funder, reg.ETH());
        assertEq(funder.balance, before + AMOUNT);
        assertEq(reg.lockedOf(reg.ETH()), 0);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Expired));
    }

    function test_expire_refundsSubmittedTaskPastDeadline() public {
        uint256 taskId = _submitted();
        vm.warp(deadline + 1);
        reg.expire(taskId);
        assertEq(reg.lockedOf(reg.ETH()), 0);
        assertEq(reg.pendingOf(reg.ETH(), funder), AMOUNT);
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

    // ------------------------------------------------------------- quorum

    function test_quorum_singleYesDoesNotPay() public {
        uint256 taskId = _createWithPanel(_panel3());
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));

        uint256 before = agentOwner.balance;
        vm.prank(validator);
        reg.attest(taskId, true, 90);

        assertEq(agentOwner.balance, before, "one vote of three is not a pass");
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Submitted));
        assertEq(address(reg).balance, AMOUNT);
    }

    function test_quorum_majorityPassPaysMeanScore() public {
        uint256 taskId = _createWithPanel(_panel3());
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));

        vm.prank(validator);
        reg.attest(taskId, true, 80);
        vm.prank(validatorB);
        reg.attest(taskId, true, 90);

        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Passed));
        assertEq(reg.lockedOf(reg.ETH()), 0);
        assertEq(reputation.calls(), 1);
        assertEq(reputation.lastValue(), 85, "mirrored score is the mean of passing votes");
    }

    function test_quorum_majorityFailHoldsFunds() public {
        uint256 taskId = _createWithPanel(_panel3());
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));

        vm.prank(validator);
        reg.attest(taskId, false, 10);
        vm.prank(validatorB);
        reg.attest(taskId, false, 20);

        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Failed));
        assertEq(address(reg).balance, AMOUNT);
        assertEq(reputation.calls(), 0);
    }

    /// @dev An even panel needs every member: 1-1 is a deadlock that the deadline resolves.
    function test_quorum_evenPanelNeedsBoth() public {
        address[] memory p = new address[](2);
        p[0] = validator;
        p[1] = validatorB;
        uint256 taskId = _createWithPanel(p);

        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));

        vm.prank(validator);
        reg.attest(taskId, true, 70);
        vm.prank(validatorB);
        reg.attest(taskId, false, 20);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Submitted));

        vm.warp(deadline + 1);
        reg.expire(taskId);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Expired));
        assertEq(reg.lockedOf(reg.ETH()), 0);
    }

    function test_attest_revertsOutsidePanel() public {
        uint256 taskId = _createWithPanel(_panel1()); // panel is only `validator`
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));

        vm.prank(validatorD); // allowed validator, not on this panel
        vm.expectRevert(ParticipationRegistry.NotInPanel.selector);
        reg.attest(taskId, true, 100);
    }

    function test_attest_twiceReverts() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 40);

        vm.prank(validator);
        vm.expectRevert(ParticipationRegistry.AlreadyAttested.selector);
        reg.attest(taskId, true, 90);
    }

    function test_appeal_clearsVotes() public {
        uint256 taskId = _createWithPanel(_panel3());
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));

        vm.prank(validator);
        reg.attest(taskId, false, 20);
        vm.prank(validatorB);
        reg.attest(taskId, false, 20);

        vm.prank(agentOwner);
        reg.appeal(taskId);

        ParticipationRegistry.Task memory t = reg.getTask(taskId);
        assertEq(t.yes, 0);
        assertEq(t.no, 0);
        assertEq(t.scoreSum, 0);
        assertFalse(reg.hasAttested(taskId, validator));

        // the same validator may vote again after the appeal
        vm.prank(validator);
        reg.attest(taskId, true, 95);
        assertEq(reg.getTask(taskId).yes, 1);
    }

    // ------------------------------------------------------------- panel construction

    function test_createTask_rejectsEmptyPanel() public {
        address[] memory p = new address[](0);
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.EmptyPanel.selector);
        reg.createTask{value: AMOUNT}(keccak256("spec"), deadline, p);
    }

    function test_createTask_rejectsOversizedPanel() public {
        address[] memory p = new address[](8);
        for (uint256 i; i < 8; ++i) {
            p[i] = address(uint160(0x1000 + i));
        }
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.PanelTooLarge.selector);
        reg.createTask{value: AMOUNT}(keccak256("spec"), deadline, p);
    }

    function test_createTask_rejectsDuplicateValidator() public {
        address[] memory p = new address[](2);
        p[0] = validator;
        p[1] = validator;
        vm.prank(funder);
        vm.expectRevert(abi.encodeWithSelector(ParticipationRegistry.DuplicateValidator.selector, validator));
        reg.createTask{value: AMOUNT}(keccak256("spec"), deadline, p);
    }

    function test_createTask_rejectsUnknownValidator() public {
        address[] memory p = new address[](1);
        p[0] = stranger;
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.NotValidator.selector);
        reg.createTask{value: AMOUNT}(keccak256("spec"), deadline, p);
    }

    // ------------------------------------------------------------- ERC-20 (USDC)

    function _createERC20(uint256 amount) internal returns (uint256) {
        vm.prank(funder);
        return reg.createTaskERC20(keccak256("spec"), deadline, _panel1(), address(usdc), amount);
    }

    function _submittedERC20(uint256 amount) internal returns (uint256 taskId) {
        taskId = _createERC20(amount);
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));
    }

    function test_erc20_escrowsAndPaysInBaseUnits() public {
        uint256 amount = 5e6; // 5 USDC, six decimals
        uint256 taskId = _submittedERC20(amount);

        assertEq(usdc.balanceOf(address(reg)), amount);
        assertEq(reg.lockedOf(address(usdc)), amount);

        vm.prank(validator);
        reg.attest(taskId, true, 100);

        assertEq(reg.pendingOf(address(usdc), agentOwner), amount);
        _withdraw(agentOwner, address(usdc));

        assertEq(usdc.balanceOf(agentOwner), amount);
        assertEq(usdc.balanceOf(address(reg)), 0);
        assertEq(reg.solvency(address(usdc)), 0);
    }

    function test_erc20_refundsOnExpire() public {
        uint256 taskId = _createERC20(7e6);
        uint256 before = usdc.balanceOf(funder);

        vm.warp(deadline + 1);
        reg.expire(taskId);
        _withdraw(funder, address(usdc));

        assertEq(usdc.balanceOf(funder), before + 7e6);
        assertEq(usdc.balanceOf(address(reg)), 0);
    }

    function test_erc20_toleratesMissingReturnValue() public {
        usdc.setNoReturn(true);
        uint256 taskId = _submittedERC20(3e6);

        vm.prank(validator);
        reg.attest(taskId, true, 90);
        _withdraw(agentOwner, address(usdc));

        assertEq(usdc.balanceOf(agentOwner), 3e6);
    }

    function test_erc20_feeOnTransferEscrowsWhatArrived() public {
        usdc.setFeeBps(100); // 1% burned on transfer
        uint256 taskId = _createERC20(10e6);

        assertEq(reg.getTask(taskId).amount, 9.9e6, "only what arrived is owed");
        assertEq(reg.lockedOf(address(usdc)), 9.9e6);
        assertEq(usdc.balanceOf(address(reg)), 9.9e6);
    }

    /// @dev USDC can blacklist an address. Deciding must still work; only the withdrawal
    ///      of the blacklisted party is delayed.
    function test_erc20_blacklistedPayeeDoesNotBlockDecision() public {
        uint256 taskId = _submittedERC20(4e6);
        usdc.setBlacklisted(agentOwner, true);

        vm.prank(validator);
        reg.attest(taskId, true, 95);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Passed));
        assertEq(reg.pendingOf(address(usdc), agentOwner), 4e6);

        vm.prank(agentOwner);
        vm.expectRevert(ParticipationRegistry.TransferFailed.selector);
        reg.withdraw(address(usdc));

        usdc.setBlacklisted(agentOwner, false);
        _withdraw(agentOwner, address(usdc));
        assertEq(usdc.balanceOf(agentOwner), 4e6);
    }

    function test_erc20_andEthAccountingAreIsolated() public {
        uint256 ethTask = _submitted();
        uint256 usdcTask = _submittedERC20(2e6);

        vm.prank(validator);
        reg.attest(ethTask, true, 100);

        assertEq(reg.lockedOf(reg.ETH()), 0);
        assertEq(reg.lockedOf(address(usdc)), 2e6);
        assertEq(usdc.balanceOf(address(reg)), 2e6);

        vm.prank(validator);
        reg.attest(usdcTask, true, 100);
        assertEq(reg.solvency(address(usdc)), 2e6);
        assertEq(reg.solvency(reg.ETH()), AMOUNT);
    }

    function test_erc20_rejectsEthSentinelAsToken() public {
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.ZeroAddress.selector);
        reg.createTaskERC20(keccak256("spec"), deadline, _panel1(), address(0), 1e6);
    }

    function test_erc20_rejectsAddressWithoutCode() public {
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.NotAContract.selector);
        reg.createTaskERC20(keccak256("spec"), deadline, _panel1(), stranger, 1e6);
    }

    function test_erc20_rejectsZeroAmount() public {
        vm.prank(funder);
        vm.expectRevert(ParticipationRegistry.BadAmount.selector);
        reg.createTaskERC20(keccak256("spec"), deadline, _panel1(), address(usdc), 0);
    }

    // ------------------------------------------------------------- withdraw

    function test_withdraw_revertsWhenNothingPending() public {
        address nobody = address(0xBEEF);
        vm.deal(nobody, 1 ether);
        vm.expectRevert(ParticipationRegistry.NothingToWithdraw.selector);
        vm.prank(nobody);
        reg.withdraw(address(0));
    }

    // ------------------------------------------------------------- fuzz

    /// @dev Whatever the amount, the payee receives exactly it and nothing stays locked.
    function testFuzz_passPaysExactAmount(uint96 rawAmount) public {
        uint256 amount = bound(uint256(rawAmount), 1, 100 ether);
        vm.deal(funder, amount);

        vm.prank(funder);
        uint256 taskId = reg.createTask{value: amount}(keccak256("spec"), deadline, _panel1());
        vm.prank(agentOwner);
        reg.claim(taskId, AGENT_ID);
        vm.prank(agentOwner);
        reg.submit(taskId, keccak256("evidence"));

        uint256 before = agentOwner.balance;
        vm.prank(validator);
        reg.attest(taskId, true, 100);

        assertEq(reg.pendingOf(reg.ETH(), agentOwner), amount);
        _withdraw(agentOwner, reg.ETH());
        assertEq(agentOwner.balance - before, amount);
        assertEq(reg.lockedOf(reg.ETH()), 0);
        assertEq(address(reg).balance, 0);
    }

    /// @dev Same guarantee in USDC: exact base units, nothing stranded.
    function testFuzz_erc20PaysExactAmount(uint96 rawAmount) public {
        uint256 amount = bound(uint256(rawAmount), 1, 1_000e6);
        usdc.mint(funder, amount);

        uint256 taskId = _submittedERC20(amount);
        vm.prank(validator);
        reg.attest(taskId, true, 100);

        assertEq(reg.pendingOf(address(usdc), agentOwner), amount);
        _withdraw(agentOwner, address(usdc));

        assertEq(usdc.balanceOf(agentOwner), amount);
        assertEq(usdc.balanceOf(address(reg)), 0);
        assertEq(reg.solvency(address(usdc)), 0);
    }

    function testFuzz_noAttestationWithoutValidatorRole(address caller) public {
        uint256 taskId = _submitted();
        vm.assume(
            caller != validator && caller != validatorB && caller != validatorC && caller != validatorD
                && caller != address(0)
        );

        vm.prank(caller);
        vm.expectRevert(ParticipationRegistry.NotValidator.selector);
        reg.attest(taskId, true, 50);
    }
}

// ---------------------------------------------------------------- payee resolution

contract PayeeTest is ParticipationTest {
    function test_payee_prefersAgentWalletOverOwner() public {
        identity.setAgentWallet(AGENT_ID, agentWallet);
        uint256 taskId = _submitted();

        vm.prank(validator);
        reg.attest(taskId, true, 90);

        assertEq(reg.getTask(taskId).payee, agentWallet, "declared wallet wins");
        assertEq(reg.pendingOf(address(0), agentWallet), AMOUNT, "credit goes to the wallet");
        assertEq(reg.pendingOf(address(0), agentOwner), 0, "owner gets nothing extra");
    }

    function test_payee_fallsBackToOwnerWhenUnset() public {
        uint256 taskId = _submitted();

        vm.prank(validator);
        reg.attest(taskId, true, 90);

        assertEq(reg.getTask(taskId).payee, agentOwner, "no wallet declared, owner is the payee");
        assertEq(reg.pendingOf(address(0), agentOwner), AMOUNT);
    }

    function test_payee_survivesTransferAfterDecision() public {
        identity.setAgentWallet(AGENT_ID, agentWallet);
        uint256 taskId = _submitted();

        vm.prank(validator);
        reg.attest(taskId, true, 100);

        // the NFT moves and the new owner would be a different address
        identity.register(AGENT_ID + 1, stranger);
        assertEq(reg.getTask(taskId).payee, agentWallet, "payee is snapshotted");
    }
}

// ---------------------------------------------------------------- value gate

contract ReviewGateTest is ParticipationTest {
    /// @dev The gate is switched on per test so the inherited cases still pay directly.
    function _gate() internal {
        reg.setReviewAbove(uint128(AMOUNT));
    }

    function test_gate_queuesInsteadOfPaying() public {
        _gate();
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, true, 95);

        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.AwaitingReview));
        assertEq(reg.pendingOf(address(0), agentOwner), 0, "nothing credited yet");
        // neither paid nor failed, so the funder cannot pull the escrow back yet
        vm.expectRevert(
            abi.encodeWithSelector(
                ParticipationRegistry.WrongStatus.selector, taskId, ParticipationRegistry.Status.Failed
            )
        );
        vm.prank(funder);
        reg.withdrawRefund(taskId);
    }

    function test_gate_releasePaysAndMirrorsFeedback() public {
        _gate();
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, true, 80);

        vm.prank(reviewer);
        reg.release(taskId);

        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Passed));
        assertEq(reg.pendingOf(address(0), agentOwner), AMOUNT);
        assertEq(reputation.calls(), 1, "feedback posted on release");
        assertEq(reputation.lastTag1(), "escrow-released");
        assertEq(reputation.lastEndpoint(), "https://example.test/feedback");
        assertEq(reputation.lastURI(), "https://example.test/feedback/tasks/1");
        assertEq(reputation.lastHash(), keccak256(abi.encode(keccak256("spec"), keccak256("evidence"))));
    }

    function test_gate_rejectRefundsFunder() public {
        _gate();
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, true, 70);

        vm.prank(reviewer);
        reg.rejectReview(taskId);

        assertEq(reg.pendingOf(address(0), funder), AMOUNT, "funder made whole");
        assertEq(reg.pendingOf(address(0), agentOwner), 0);
        _withdraw(funder, address(0));
    }

    function test_gate_onlyReviewer() public {
        _gate();
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, true, 70);

        vm.prank(stranger);
        vm.expectRevert(ParticipationRegistry.NotReviewer.selector);
        reg.release(taskId);
    }

    function test_gate_belowThresholdPaysImmediately() public {
        reg.setReviewAbove(uint128(AMOUNT * 2));
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, true, 70);

        assertEq(reg.pendingOf(address(0), agentOwner), AMOUNT, "under the gate it pays directly");
    }

    function test_gate_failStillHolds() public {
        _gate();
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, false, 10);
        assertEq(uint8(reg.getTask(taskId).status), uint8(ParticipationRegistry.Status.Failed));
    }

    function test_gate_cannotExpireAQueuedTask() public {
        _gate();
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, true, 70);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                ParticipationRegistry.WrongStatus.selector, taskId, ParticipationRegistry.Status.Claimed
            )
        );
        reg.expire(taskId);
    }

    function test_constructor_requiresReviewerWhenGated() public {
        vm.expectRevert(ParticipationRegistry.ZeroAddress.selector);
        new ParticipationRegistry(address(identity), address(reputation), address(0), 1e6, "");
    }
}

// ---------------------------------------------------------------- feedback retry

contract MirrorRetryTest is ParticipationTest {
    function test_retry_postsAfterASwallowedFailure() public {
        uint256 taskId = _submitted();
        reputation.setRevert(true); // the inline mirror is swallowed
        vm.prank(validator);
        reg.attest(taskId, true, 90);
        assertEq(reputation.calls(), 0, "inline mirror failed silently");
        assertTrue(reg.getTask(taskId).mirrored == false);

        reputation.setRevert(false);
        reg.mirrorFeedback(taskId); // anyone may retry

        assertEq(reputation.calls(), 1, "retry posts it");
        assertEq(reputation.lastTag1(), "escrow-released");
        assertTrue(reg.getTask(taskId).mirrored);
    }

    function test_retry_twiceReverts() public {
        uint256 taskId = _submitted();
        vm.prank(validator);
        reg.attest(taskId, true, 90);

        vm.expectRevert(abi.encodeWithSelector(ParticipationRegistry.AlreadyMirrored.selector, taskId));
        reg.mirrorFeedback(taskId);
    }

    function test_retry_needsAPassedTask() public {
        uint256 taskId = _claimed();
        vm.expectRevert(
            abi.encodeWithSelector(
                ParticipationRegistry.WrongStatus.selector, taskId, ParticipationRegistry.Status.Passed
            )
        );
        reg.mirrorFeedback(taskId);
    }
}
