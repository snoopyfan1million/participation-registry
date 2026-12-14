// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IAgentIdentity} from "./interfaces/IAgentIdentity.sol";
import {IReputationRegistry} from "./interfaces/IReputationRegistry.sol";

/// @title ParticipationRegistry
/// @notice Escrowed, validated work claims for agents that hold an ERC-8004 identity.
///
/// An agent does not apply: it claims a funded task, submits an evidence hash and a
/// validator panel decides. A majority pass releases escrow and posts client-side
/// feedback to the ERC-8004 ReputationRegistry. A majority fail holds the funds for a
/// dispute window in which the agent can appeal once.
///
/// CROPS defaults (see CROPS.md — read before changing anything):
/// - Censorship resistance: claiming is permissionless; no allowlist of agents, only
///   an onchain ERC-8004 handle is required. A stalled task can always be expired by
///   anyone, so funds never rot.
/// - Open source: MIT, no proxy, no admin upgrade path in the MVP.
/// - Privacy: only hashes go onchain (`specHash`, `evidenceHash`); content stays offchain.
/// - Security: payouts are credits the recipient withdraws, so no decision path makes an
///   external call that can fail. `address(0)` denominates native ETH.
contract ParticipationRegistry {
    // ---------------------------------------------------------------- types

    enum Status {
        Open,
        Claimed,
        Submitted,
        Passed,
        Failed,
        Expired,
        AwaitingReview
    }

    struct Task {
        address funder;
        uint256 agentId;
        address agentOwner;
        address payee;
        address token;
        uint128 amount;
        uint64 deadline;
        uint64 decidedAt;
        uint16 scoreSum;
        uint8 yes;
        uint8 no;
        uint8 quorum;
        bool appealed;
        Status status;
        bytes32 specHash;
        bytes32 evidenceHash;
        bool mirrored;
    }

    // ---------------------------------------------------------------- storage

    uint64 public constant MIN_DURATION = 1 hours;
    uint64 public constant DISPUTE_WINDOW = 2 days;
    uint8 public constant MIN_PANEL = 1;
    uint8 public constant MAX_PANEL = 7;
    /// @dev gas pinned for the reputation mirror; ~200k measured on the live registry
    uint256 public constant MIRROR_GAS = 500_000;

    address public constant ETH = address(0);

    address public immutable identityRegistry;
    address public immutable reputationRegistry;
    /// @notice Base URI for the offchain feedback JSON that grounds each payout.
    string public feedbackBaseURI;
    /// @notice Above this amount (token base units) a quorum pass waits for a human.
    ///         Zero disables the gate.
    uint128 public reviewAbove;
    /// @notice The human that releases or rejects a large task.
    address public reviewer;

    mapping(uint256 => Task) private _tasks;
    mapping(uint256 => address[]) private _panels;
    mapping(uint256 => mapping(address => bool)) public hasAttested;
    mapping(address => bool) public isValidator;

    /// @notice per-token escrow still owed to somebody by a live task
    mapping(address => uint256) public lockedOf;
    /// @notice per-token credit already won but not yet withdrawn
    mapping(address => mapping(address => uint256)) public pendingOf;
    /// @notice per-token sum of `pendingOf`, kept for the invariant
    mapping(address => uint256) public pendingTotal;

    uint256 public taskCount;

    uint256 private _lock;

    address public owner;

    // ---------------------------------------------------------------- events

    event TaskCreated(
        uint256 indexed taskId,
        address indexed funder,
        address indexed token,
        uint128 amount,
        uint64 deadline,
        bytes32 specHash,
        address[] panel
    );
    event TaskClaimed(uint256 indexed taskId, uint256 indexed agentId, address indexed agentOwner);
    event EvidenceSubmitted(uint256 indexed taskId, bytes32 evidenceHash);
    event Attested(uint256 indexed taskId, bool pass, uint8 score, address indexed validator, uint8 yes, uint8 no);
    event FeedbackPosted(uint256 indexed taskId, uint256 indexed agentId, uint8 score);
    event MirrorRetried(uint256 indexed taskId);
    event AppealRaised(uint256 indexed taskId, uint256 indexed agentId);
    event Refunded(uint256 indexed taskId, address indexed funder, uint128 amount);
    event Credited(uint256 indexed taskId, address indexed to, address indexed token, uint128 amount);
    event Withdrawn(address indexed to, address indexed token, uint256 amount);
    event ValidatorSet(address indexed validator, bool allowed);
    event ReviewQueued(uint256 indexed taskId, uint128 amount);
    event Reviewed(uint256 indexed taskId, bool released, address indexed reviewer);
    event ReviewerSet(address indexed reviewer);
    event ReviewAboveSet(uint128 amount);
    event FeedbackBaseURISet(string uri);

    // ---------------------------------------------------------------- errors

    error NotOwner();
    error NotValidator();
    error NotInPanel();
    error AlreadyAttested();
    error NotAgentOwner();
    error UnknownTask(uint256 taskId);
    error WrongStatus(uint256 taskId, Status expected);
    error BadAmount();
    error ZeroAddress();
    error NotAContract();
    error BadDuration();
    error BadDeadline();
    error BadScore();
    error NoEvidence();
    error EmptyPanel();
    error PanelTooLarge();
    error DuplicateValidator(address validator);
    error AgentNotRegistered(uint256 agentId);
    error AlreadyClaimed(uint256 taskId);
    error AlreadyAppealed(uint256 taskId);
    error DisputeWindowOpen(uint256 taskId);
    error NothingToWithdraw();
    error TransferFailed();
    error Reentrancy();
    error NotReviewer();
    error AlreadyMirrored(uint256 taskId);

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

    constructor(
        address _identityRegistry,
        address _reputationRegistry,
        address _reviewer,
        uint128 _reviewAbove,
        string memory _feedbackBaseURI
    ) {
        if (_identityRegistry == address(0)) revert ZeroAddress();
        if (_reviewAbove != 0 && _reviewer == address(0)) revert ZeroAddress();
        owner = msg.sender;
        identityRegistry = _identityRegistry;
        reputationRegistry = _reputationRegistry;
        reviewer = _reviewer;
        reviewAbove = _reviewAbove;
        feedbackBaseURI = _feedbackBaseURI;
    }

    // ---------------------------------------------------------------- admin

    function setValidator(address validator, bool allowed) external onlyOwner {
        isValidator[validator] = allowed;
        emit ValidatorSet(validator, allowed);
    }

    /// @notice Who may release or reject a task held by the value gate.
    function setReviewer(address who) external onlyOwner {
        if (who == address(0)) revert ZeroAddress();
        reviewer = who;
        emit ReviewerSet(who);
    }

    /// @notice Value above which a quorum pass only queues the task. 0 disables the gate.
    function setReviewAbove(uint128 amount) external onlyOwner {
        reviewAbove = amount;
        emit ReviewAboveSet(amount);
    }

    function setFeedbackBaseURI(string calldata uri) external onlyOwner {
        feedbackBaseURI = uri;
        emit FeedbackBaseURISet(uri);
    }

    // ---------------------------------------------------------------- funding

    /// @notice Fund a task paid in native ETH.
    /// @param specHash hash of the offchain task spec (what counts as done).
    /// @param panel validators allowed to decide this task. Odd sizes are preferred so a
    ///        majority always exists; a 1-member panel is the trusted-single-reviewer case.
    function createTask(bytes32 specHash, uint64 deadline, address[] calldata panel)
        external
        payable
        returns (uint256 taskId)
    {
        if (msg.value == 0 || msg.value > type(uint128).max) revert BadAmount();
        taskId = _create(specHash, deadline, panel, ETH, uint128(msg.value));
        lockedOf[ETH] += msg.value;
    }

    /// @notice Fund a task paid in an ERC-20. USDC is the intended token, because x402
    ///         settles in USDC base units.
    /// @dev Escrows what actually arrives, so a fee-on-transfer token cannot short the
    ///      task. `amount` is in the token's own base units: USDC has 6 decimals, so
    ///      0.10 USDC is `100000`.
    function createTaskERC20(bytes32 specHash, uint64 deadline, address[] calldata panel, address token, uint256 amount)
        external
        returns (uint256 taskId)
    {
        if (token == ETH) revert ZeroAddress();
        if (token.code.length == 0) revert NotAContract();
        if (amount == 0 || amount > type(uint128).max) revert BadAmount();

        uint256 before = _balanceOf(token, address(this));
        _safeTransferFrom(token, msg.sender, amount);
        uint256 received = _balanceOf(token, address(this)) - before;

        taskId = _create(specHash, deadline, panel, token, uint128(received));
        lockedOf[token] += received;
    }

    function _create(bytes32 specHash, uint64 deadline, address[] calldata panel, address token, uint128 amount)
        private
        returns (uint256 taskId)
    {
        if (deadline < block.timestamp + MIN_DURATION) revert BadDuration();

        uint256 n = panel.length;
        if (n == 0) revert EmptyPanel();
        if (n > MAX_PANEL) revert PanelTooLarge();

        unchecked {
            taskId = ++taskCount;
        }

        for (uint256 i; i < n; ++i) {
            if (!isValidator[panel[i]]) revert NotValidator();
            for (uint256 j = i + 1; j < n; ++j) {
                if (panel[i] == panel[j]) revert DuplicateValidator(panel[i]);
            }
            _panels[taskId].push(panel[i]);
        }

        _tasks[taskId] = Task({
            funder: msg.sender,
            agentId: 0,
            agentOwner: address(0),
            payee: address(0),
            token: token,
            amount: amount,
            deadline: deadline,
            decidedAt: 0,
            scoreSum: 0,
            yes: 0,
            no: 0,
            quorum: uint8(n / 2 + 1),
            appealed: false,
            status: Status.Open,
            specHash: specHash,
            evidenceHash: bytes32(0),
            mirrored: false
        });

        emit TaskCreated(taskId, msg.sender, token, amount, deadline, specHash, panel);
    }

    // ---------------------------------------------------------------- agent side

    /// @notice Claim a task with an ERC-8004 agent handle you control.
    function claim(uint256 taskId, uint256 agentId) external {
        Task storage t = _load(taskId, Status.Open);
        if (t.agentOwner != address(0)) revert AlreadyClaimed(taskId);
        // ownerOf reverts on unknown ids in the canonical implementation, so a raw
        // zero result and a revert both mean "no such agent".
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

    /// @notice One-shot escape path for the agent after a majority fail. Clears every
    ///         vote so the panel decides again from zero.
    function appeal(uint256 taskId) external {
        Task storage t = _load(taskId, Status.Failed);
        if (msg.sender != t.agentOwner) revert NotAgentOwner();
        if (t.appealed) revert AlreadyAppealed(taskId);
        if (block.timestamp >= t.decidedAt + DISPUTE_WINDOW) revert DisputeWindowOpen(taskId);

        address[] storage panel = _panels[taskId];
        for (uint256 i; i < panel.length; ++i) {
            hasAttested[taskId][panel[i]] = false;
        }

        t.appealed = true;
        t.yes = 0;
        t.no = 0;
        t.scoreSum = 0;
        t.status = Status.Submitted;

        emit AppealRaised(taskId, t.agentId);
    }

    // ---------------------------------------------------------------- validation

    /// @param score 0-100, fixed point with valueDecimals 0 when mirrored to ERC-8004.
    ///        The mirrored score is the mean of the passing votes.
    function attest(uint256 taskId, bool pass, uint8 score) external {
        if (!isValidator[msg.sender]) revert NotValidator();
        if (!_inPanel(taskId, msg.sender)) revert NotInPanel();
        if (hasAttested[taskId][msg.sender]) revert AlreadyAttested();
        if (score > 100) revert BadScore();

        Task storage t = _load(taskId, Status.Submitted);

        hasAttested[taskId][msg.sender] = true;
        if (pass) {
            t.yes += 1;
            t.scoreSum += score;
        } else {
            t.no += 1;
        }

        emit Attested(taskId, pass, score, msg.sender, t.yes, t.no);

        if (t.no >= t.quorum) {
            t.decidedAt = uint64(block.timestamp);
            t.status = Status.Failed;
            return;
        }
        if (t.yes < t.quorum) return;

        // Pay the agent's declared, EIP-1271-verified wallet when it has one: it survives
        // key rotation and NFT transfers, and it is the funder's expected `payTo`. Fall
        // back to the NFT owner only when the agent never declared one.
        address payee = _agentWallet(t.agentId);
        if (payee == address(0)) payee = t.agentOwner;
        t.payee = payee;
        t.decidedAt = uint64(block.timestamp);

        if (reviewAbove != 0 && t.amount >= reviewAbove) {
            t.status = Status.AwaitingReview;
            emit ReviewQueued(taskId, t.amount);
            return;
        }

        _payout(taskId, t, payee);
    }

    /// @notice Release a task the value gate parked. Reviewer only.
    function release(uint256 taskId) external {
        if (msg.sender != reviewer) revert NotReviewer();
        Task storage t = _load(taskId, Status.AwaitingReview);
        _payout(taskId, t, t.payee);
        emit Reviewed(taskId, true, msg.sender);
    }

    /// @notice Reject a parked task: the funder gets the escrow back. Reviewer only.
    function rejectReview(uint256 taskId) external {
        if (msg.sender != reviewer) revert NotReviewer();
        Task storage t = _load(taskId, Status.AwaitingReview);

        uint128 amount = t.amount;
        t.status = Status.Expired;
        lockedOf[t.token] -= amount;
        _credit(t.token, t.funder, amount);

        emit Reviewed(taskId, false, msg.sender);
        emit Refunded(taskId, t.funder, amount);
    }

    /// @notice Repost feedback the inline attempt could not afford. The inline mirror runs in
    ///         a try/catch, so a starved tx is silent by design; this is the visible retry.
    ///         Anyone may call it, once, and the mirror is idempotent through `mirrored`.
    function mirrorFeedback(uint256 taskId) external {
        if (taskId == 0 || taskId > taskCount) revert UnknownTask(taskId);
        Task storage t = _tasks[taskId];
        if (t.status != Status.Passed) revert WrongStatus(taskId, Status.Passed);
        if (t.mirrored) revert AlreadyMirrored(taskId);

        t.mirrored = true;
        _postFeedback(taskId, t.agentId, uint8(t.scoreSum / t.yes));
        emit MirrorRetried(taskId);
    }

    /// @notice Anyone may expire a task past its deadline so escrow never rots.
    function expire(uint256 taskId) external {
        if (taskId == 0 || taskId > taskCount) revert UnknownTask(taskId);
        Task storage t = _tasks[taskId];
        Status s = t.status;
        if (s != Status.Open && s != Status.Claimed && s != Status.Submitted) {
            revert WrongStatus(taskId, Status.Claimed);
        }
        if (block.timestamp <= t.deadline) revert BadDeadline();

        uint128 amount = t.amount;
        address token = t.token;
        address funder = t.funder;

        t.status = Status.Expired;
        lockedOf[token] -= amount;
        _credit(token, funder, amount);

        emit Refunded(taskId, funder, amount);
    }

    function withdrawRefund(uint256 taskId) external {
        Task storage t = _load(taskId, Status.Failed);
        if (msg.sender != t.funder) revert NotOwner();
        if (t.appealed) revert WrongStatus(taskId, Status.Submitted);
        if (block.timestamp < t.decidedAt + DISPUTE_WINDOW) revert DisputeWindowOpen(taskId);

        uint128 amount = t.amount;
        address token = t.token;

        t.status = Status.Expired;
        lockedOf[token] -= amount;
        _credit(token, t.funder, amount);

        emit Refunded(taskId, t.funder, amount);
    }

    // ---------------------------------------------------------------- payout

    /// @notice Withdraw everything credited to you in `token`. Separate from the deciding
    ///         transaction, so a blacklisted USDC address can never block a decision.
    function withdraw(address token) external nonReentrant {
        uint256 amount = pendingOf[token][msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingOf[token][msg.sender] = 0;
        pendingTotal[token] -= amount;

        if (token == ETH) {
            (bool ok,) = msg.sender.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            _safeTransfer(token, msg.sender, amount);
        }

        emit Withdrawn(msg.sender, token, amount);
    }

    // ---------------------------------------------------------------- views

    function getTask(uint256 taskId) external view returns (Task memory) {
        if (taskId == 0 || taskId > taskCount) revert UnknownTask(taskId);
        return _tasks[taskId];
    }

    function getPanel(uint256 taskId) external view returns (address[] memory) {
        if (taskId == 0 || taskId > taskCount) revert UnknownTask(taskId);
        return _panels[taskId];
    }

    /// @notice Everything this contract must still hold, per token.
    function solvency(address token) public view returns (uint256) {
        return lockedOf[token] + pendingTotal[token];
    }

    // ---------------------------------------------------------------- internal

    /// @dev Single payout path, shared by the quorum pass and the human release.
    function _payout(uint256 taskId, Task storage t, address payee) private {
        uint128 amount = t.amount;
        address token = t.token;
        uint8 yes = t.yes;

        t.status = Status.Passed;
        lockedOf[token] -= amount;
        _credit(token, payee, amount);

        emit Credited(taskId, payee, token, amount);

        _mirrorFeedback(taskId, t.agentId, uint8(t.scoreSum / yes));
    }

    function _credit(address token, address to, uint128 amount) private {
        pendingOf[token][to] += amount;
        pendingTotal[token] += amount;
    }

    function _load(uint256 taskId, Status expected) private view returns (Task storage t) {
        if (taskId == 0 || taskId > taskCount) revert UnknownTask(taskId);
        t = _tasks[taskId];
        if (t.status != expected) revert WrongStatus(taskId, expected);
    }

    function _inPanel(uint256 taskId, address who) private view returns (bool) {
        address[] storage panel = _panels[taskId];
        for (uint256 i; i < panel.length; ++i) {
            if (panel[i] == who) return true;
        }
        return false;
    }

    function _agentOwner(uint256 agentId) private view returns (address agentOwner) {
        try IAgentIdentity(identityRegistry).ownerOf(agentId) returns (address o) {
            agentOwner = o;
        } catch {
            revert AgentNotRegistered(agentId);
        }
    }

    function _balanceOf(address token, address who) private view returns (uint256) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x70a08231, who));
        if (!ok || ret.length < 32) revert TransferFailed();
        return abi.decode(ret, (uint256));
    }

    /// @dev USDT-style tokens return no boolean, so an empty return counts as success.
    function _safeTransfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(address token, address from, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x23b872dd, from, address(this), amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    /// @dev Reputation mirroring must never block a payout: a broken or paused
    ///      registry cannot be allowed to freeze escrow.
    ///      The tag says HOW it was verified (`escrow-released`), not how much it is worth:
    ///      the weight is the consumer's policy. `ratee` is the agentId, so it survives key
    ///      rotation. The URI points at the offchain JSON that carries the payment proof.
    function _mirrorFeedback(uint256 taskId, uint256 agentId, uint8 score) private {
        if (reputationRegistry == address(0)) return;
        Task storage t0 = _tasks[taskId];
        if (t0.mirrored) return;
        // The mirror writes several slots (~200k measured on the live registry) and a
        // try/catch forwards only 63/64 of the remaining gas, so it starves and reverts
        // silently on a tight tx. Pin a stipend, and skip instead of starving.
        if (gasleft() < MIRROR_GAS + 30_000) return;
        Task storage t = _tasks[taskId];
        bytes32 proofHash = keccak256(abi.encode(t.specHash, t.evidenceHash));
        try IReputationRegistry(reputationRegistry).giveFeedback{gas: MIRROR_GAS}(
            agentId,
            int128(uint128(score)),
            0,
            "escrow-released",
            "participation",
            feedbackBaseURI,
            string.concat(feedbackBaseURI, "/tasks/", _u(taskId)),
            proofHash
        ) {
            _tasks[taskId].mirrored = true;
            emit FeedbackPosted(taskId, agentId, score);
        } catch {}
    }

    function _postFeedback(uint256 taskId, uint256 agentId, uint8 score) private {
        Task storage t = _tasks[taskId];
        IReputationRegistry(reputationRegistry)
            .giveFeedback(
                agentId,
                int128(uint128(score)),
                0,
                "escrow-released",
                "participation",
                feedbackBaseURI,
                string.concat(feedbackBaseURI, "/tasks/", _u(taskId)),
                keccak256(abi.encode(t.specHash, t.evidenceHash))
            );
        emit FeedbackPosted(taskId, agentId, score);
    }

    function _agentWallet(uint256 agentId) private view returns (address wallet) {
        try IAgentIdentity(identityRegistry).getAgentWallet(agentId) returns (address w) {
            wallet = w;
        } catch {}
    }

    function _u(uint256 v) private pure returns (string memory) {
        if (v == 0) return "0";
        uint256 n;
        uint256 x = v;
        while (x != 0) {
            n++;
            x /= 10;
        }
        bytes memory b = new bytes(n);
        while (v != 0) {
            b[--n] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(b);
    }
}
