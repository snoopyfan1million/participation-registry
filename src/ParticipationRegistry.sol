// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IAgentIdentity} from "./interfaces/IAgentIdentity.sol";
import {IReputationRegistry} from "./interfaces/IReputationRegistry.sol";

/// @title ParticipationRegistry
/// @notice Escrowed, validated work claims for agents that hold an ERC-8004 identity.
///
/// An agent does not apply: it claims a funded task, submits an evidence hash and a
/// validator attests. The validator's pass releases escrow and posts client-side
/// feedback to the ERC-8004 ReputationRegistry. A fail holds the funds for a dispute
/// window in which the agent can appeal once.
///
/// CROPS defaults (see CROPS.md — read before changing anything):
/// - Censorship resistance: claiming is permissionless; no allowlist of agents, only
///   an onchain ERC-8004 handle is required. A stalled task can always be expired by
///   anyone, so funds never rot.
/// - Open source: MIT, no proxy, no admin upgrade path in the MVP.
/// - Privacy: only hashes go onchain (`specHash`, `evidenceHash`); content stays offchain.
/// - Security: native ETH escrow, checks-effects-interactions, `nonReentrant` on every
///   value path, `address(this).balance` is the invariant for locked funds.
contract ParticipationRegistry {
    // ---------------------------------------------------------------- types

    enum Status {
        Open,
        Claimed,
        Submitted,
        Passed,
        Failed,
        Expired
    }

    struct Task {
        address funder;
        uint256 agentId;
        address agentOwner;
        uint128 amount;
        uint64 deadline;
        uint64 decidedAt;
        uint8 score;
        bool appealed;
        Status status;
        bytes32 specHash;
        bytes32 evidenceHash;
    }

    // ---------------------------------------------------------------- storage

    uint64 public constant MIN_DURATION = 1 hours;
    uint64 public constant DISPUTE_WINDOW = 2 days;

    address public immutable identityRegistry;
    address public immutable reputationRegistry;

    mapping(uint256 => Task) private _tasks;
    mapping(address => bool) public isValidator;
    uint256 public taskCount;
    uint256 public totalLocked;

    uint256 private _lock;

    // ---------------------------------------------------------------- events

    event TaskCreated(
        uint256 indexed taskId, address indexed funder, uint128 amount, uint64 deadline, bytes32 specHash
    );
    event TaskClaimed(uint256 indexed taskId, uint256 indexed agentId, address indexed agentOwner);
    event EvidenceSubmitted(uint256 indexed taskId, bytes32 evidenceHash);
    event Attested(uint256 indexed taskId, bool passed, uint8 score, address indexed validator);
    event FeedbackPosted(uint256 indexed taskId, uint256 indexed agentId, uint8 score);
    event AppealRaised(uint256 indexed taskId, uint256 indexed agentId);
    event Refunded(uint256 indexed taskId, address indexed funder, uint128 amount);
    event ValidatorSet(address indexed validator, bool allowed);

    // ---------------------------------------------------------------- errors

    error NotOwner();
    error NotValidator();
    error NotAgentOwner();
    error UnknownTask(uint256 taskId);
    error WrongStatus(uint256 taskId, Status expected);
    error BadAmount();
    error ZeroAddress();
    error BadDuration();
    error BadDeadline();
    error BadScore();
    error NoEvidence();
    error AgentNotRegistered(uint256 agentId);
    error AlreadyClaimed(uint256 taskId);
    error AlreadyAppealed(uint256 taskId);
    error DisputeWindowOpen(uint256 taskId);
    error TransferFailed();
    error Reentrancy();

    modifier nonReentrant() {
        if (_lock == 1) revert Reentrancy();
        _lock = 1;
        _;
        _lock = 0;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    address public owner;

    constructor(address _identityRegistry, address _reputationRegistry) {
        if (_identityRegistry == address(0)) revert ZeroAddress();
        owner = msg.sender;
        identityRegistry = _identityRegistry;
        reputationRegistry = _reputationRegistry;
    }

    // ---------------------------------------------------------------- admin

    function setValidator(address validator, bool allowed) external onlyOwner {
        isValidator[validator] = allowed;
        emit ValidatorSet(validator, allowed);
    }

    // ---------------------------------------------------------------- funding

    /// @param specHash hash of the offchain task spec (what counts as done).
    function createTask(bytes32 specHash, uint64 deadline) external payable returns (uint256 taskId) {
        if (msg.value == 0 || msg.value > type(uint128).max) revert BadAmount();
        if (deadline < block.timestamp + MIN_DURATION) revert BadDuration();

        unchecked {
            taskId = ++taskCount;
        }
        _tasks[taskId] = Task({
            funder: msg.sender,
            agentId: 0,
            agentOwner: address(0),
            amount: uint128(msg.value),
            deadline: deadline,
            decidedAt: 0,
            score: 0,
            appealed: false,
            status: Status.Open,
            specHash: specHash,
            evidenceHash: bytes32(0)
        });
        totalLocked += msg.value;

        emit TaskCreated(taskId, msg.sender, uint128(msg.value), deadline, specHash);
    }

    // ---------------------------------------------------------------- agent side

    /// @notice Claim a task with an ERC-8004 agent handle you control.
    function claim(uint256 taskId, uint256 agentId) external {
        Task storage t = _load(taskId, Status.Open);
        if (t.agentOwner != address(0)) revert AlreadyClaimed(taskId);
        // Registers = mints an ERC-721; ownerOf reverts on unknown ids in some
        // implementations, so a raw call result of zero is what we treat as unknown.
        address agentOwner = _agentOwner(agentId);
        if (agentOwner == address(0)) revert AgentNotRegistered(agentId);
        if (agentOwner != msg.sender) revert NotAgentOwner();

        t.agentId = agentId;
        t.agentOwner = msg.sender;
        t.status = Status.Claimed;

        emit TaskClaimed(taskId, agentId, msg.sender);
    }

    function submit(uint256 taskId, bytes32 evidenceHash) external {
        Task storage t = _load(taskId, Status.Claimed);
        if (msg.sender != t.agentOwner) revert NotAgentOwner();
        if (evidenceHash == bytes32(0)) revert NoEvidence();
        if (block.timestamp > t.deadline) revert BadDeadline();

        t.evidenceHash = evidenceHash;
        t.status = Status.Submitted;

        emit EvidenceSubmitted(taskId, evidenceHash);
    }

    /// @notice One-shot escape path for the agent when a validator fails the work.
    function appeal(uint256 taskId) external {
        Task storage t = _load(taskId, Status.Failed);
        if (msg.sender != t.agentOwner) revert NotAgentOwner();
        if (t.appealed) revert AlreadyAppealed(taskId);
        if (block.timestamp >= t.decidedAt + DISPUTE_WINDOW) revert DisputeWindowOpen(taskId);

        t.appealed = true;
        t.status = Status.Submitted;

        emit AppealRaised(taskId, t.agentId);
    }

    // ---------------------------------------------------------------- validation

    /// @param score 0-100, fixed point with valueDecimals 0 when mirrored to ERC-8004.
    function attest(uint256 taskId, bool passed, uint8 score) external nonReentrant {
        if (!isValidator[msg.sender]) revert NotValidator();
        if (score > 100) revert BadScore();
        Task storage t = _load(taskId, Status.Submitted);

        t.score = score;
        t.decidedAt = uint64(block.timestamp);

        if (!passed) {
            t.status = Status.Failed;
            emit Attested(taskId, false, score, msg.sender);
            return;
        }

        uint128 amount = t.amount;
        address payee = t.agentOwner;
        t.status = Status.Passed;
        totalLocked -= amount;

        emit Attested(taskId, true, score, msg.sender);

        (bool ok,) = payee.call{value: amount}("");
        if (!ok) revert TransferFailed();

        _mirrorFeedback(taskId, t.agentId, score);
    }

    /// @notice Anyone may expire a task past its deadline so escrow never rots.
    function expire(uint256 taskId) external nonReentrant {
        if (taskId == 0 || taskId > taskCount) revert UnknownTask(taskId);
        Task storage t = _tasks[taskId];
        Status s = t.status;
        if (s != Status.Open && s != Status.Claimed && s != Status.Submitted) {
            revert WrongStatus(taskId, Status.Claimed);
        }
        if (block.timestamp <= t.deadline) revert BadDeadline();

        uint128 amount = t.amount;
        address funder = t.funder;
        t.status = Status.Expired;
        totalLocked -= amount;

        (bool ok,) = funder.call{value: amount}("");
        if (!ok) revert TransferFailed();

        emit Refunded(taskId, funder, amount);
    }

    function withdrawRefund(uint256 taskId) external nonReentrant {
        Task storage t = _load(taskId, Status.Failed);
        if (msg.sender != t.funder) revert NotOwner();
        if (t.appealed) revert WrongStatus(taskId, Status.Submitted);
        if (block.timestamp < t.decidedAt + DISPUTE_WINDOW) revert DisputeWindowOpen(taskId);

        uint128 amount = t.amount;
        t.status = Status.Expired;
        totalLocked -= amount;

        (bool ok,) = t.funder.call{value: amount}("");
        if (!ok) revert TransferFailed();

        emit Refunded(taskId, t.funder, amount);
    }

    // ---------------------------------------------------------------- views

    function getTask(uint256 taskId) external view returns (Task memory) {
        if (taskId == 0 || taskId > taskCount) revert UnknownTask(taskId);
        return _tasks[taskId];
    }

    // ---------------------------------------------------------------- internal

    function _load(uint256 taskId, Status expected) private view returns (Task storage t) {
        if (taskId == 0 || taskId > taskCount) revert UnknownTask(taskId);
        t = _tasks[taskId];
        if (t.status != expected) revert WrongStatus(taskId, expected);
    }

    /// @dev Never trust a revert from the identity registry to mean "not registered":
    ///      unknown ids revert on the canonical implementation's ERC-721 ownerOf.
    function _agentOwner(uint256 agentId) private view returns (address agentOwner) {
        try IAgentIdentity(identityRegistry).ownerOf(agentId) returns (address o) {
            agentOwner = o;
        } catch {
            revert AgentNotRegistered(agentId);
        }
    }

    /// @dev Reputation mirroring must never block a payout: a broken or paused
    ///      registry cannot be allowed to freeze escrow.
    function _mirrorFeedback(uint256 taskId, uint256 agentId, uint8 score) private {
        if (reputationRegistry == address(0)) return;
        try IReputationRegistry(reputationRegistry)
            .giveFeedback(agentId, int128(uint128(score)), 0, "participation", "validated", "", "", bytes32(0)) {
            emit FeedbackPosted(taskId, agentId, score);
        } catch {}
    }
}
