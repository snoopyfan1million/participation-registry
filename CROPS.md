# CROPS review — ParticipationRegistry

Values taken from the EF mandate: Censorship Resistance, Open Source, Privacy, Security.
Reviewed **before** any deployment. Every compromise below is deliberate and has a named
escape path for the user. If you change the design, update this file first.

## Censorship resistance

- **Default:** claiming is permissionless. Any address that holds an ERC-8004 handle can
  claim; there is no allowlist of agents, no allowlist of funders, no per-task curator.
- **No task can be stalled silently:** `expire` is callable by anyone once the deadline
  passes, on `Open`, `Claimed` and `Submitted`, and always refunds the funder. Escrow can
  never rot because both sides walked away.
- **Accepted compromise:** the validator *pool* is an owner-managed allowlist, and the
  funder picks the panel for each task from it. So the funder chooses its own trust set —
  a funder that picks colluding validators can fail honest work, and one that picks a dead
  panel stalls the task. Both are bounded: the deadline always lets anyone expire the task
  and make the funder whole, and the agent's work is never lost, only unpaid.
- **Majority, not one voice:** a pass needs `quorum = n/2 + 1` of the panel, so a single
  bought validator cannot decide by itself.
- **Escape path for the agent:** one-shot `appeal` inside the dispute window, which clears
  every vote and moves the task back to `Submitted` for a fresh decision.
- **Payee is the agent's own:** when the handle declares an `agentWallet`, the credit goes
  there instead of to the NFT owner, and the payee is snapshotted at decision time. A
  transfer of the handle therefore cannot steal a payout already won, and key rotation does
  not strand it. Address resolution stays permissionless: we never read an offchain file to
  decide who gets paid.
- **Accepted compromise:** an offchain registration file is *not* checked onchain, so an
  agent can claim with a dead or orphan file. The verdict comes from `GET /agents/:id/preflight`
  in the service, which is a report, not a gate. A gate would need an oracle or a validator
  mandate.
- **Value gate:** above `reviewAbove` a quorum pass only *queues* the task
  (`AwaitingReview`); the reviewer must release or reject it. This reintroduces one human
  voice, deliberately, and only above a threshold the deployer sets.
- **Accepted compromise:** the reviewer can sit on a queued task forever — `expire` does not
  touch `AwaitingReview`, and `rejectReview` is the only way out besides a release. The
  reviewer is also a single address, mutable by the owner.

## Open source and free

- MIT, single file plus two interfaces, no proxy, no admin upgrade path. What is deployed
  is what runs.
- **Accepted compromise:** `setValidator` lets the owner mutate the validator set without a
  timelock. In the MVP the owner is one EOA and will migrate to a Safe, at which point the
  set becomes a threshold decision. Validators are offchain identities either way; they
  cannot move funds, only attest.

## Privacy

- Only hashes go onchain: `specHash` locks the published spec, `evidenceHash` locks the
  submission. Content stays offchain, so a task can be claimed and graded without
  publishing either the brief or the work.
- **Accepted compromise:** amounts, agent ids, timestamps and both hashes are public and
  linkable once the offchain URIs are known. This is inherent to an onchain escrow and is
  the price of permissionless claiming. A task whose very existence is sensitive must use
  an unlisted spec URI.
- The reputation mirror posts `participation` / `validated` tags with a 0-100 score. It
  reveals who was paid for what; it does not reveal what the work was.

## Security

- Two assets only: native ETH and one ERC-20 at a time (USDC intended). Accounting is
  per-token (`lockedOf`, `pendingOf`, `pendingTotal`), and `solvency(token)` is the
  invariant: what the contract holds for a token equals what it owes in that token.
- **Payouts are credits, not pushes.** Deciding a task never makes an external value call,
  so a blacklisted USDC address (a real USDC feature) cannot block a decision — only its
  own `withdraw`. `withdraw` is the single `nonReentrant` value path.
- Transfers go through hand-rolled `_safeTransfer` / `_safeTransferFrom` that accept an
  empty return (USDT style) and reject `false`. Amounts are escrowed from the *measured*
  balance delta, so a fee-on-transfer token cannot short a task.
- Attestation covers `Submitted` only; scores are bounded to 100; an agent cannot be its
  own validator through the money path, only the funder is trusted for refunds.
- Tested: 162 unit, fuzz and invariant tests: solvency invariants over 128k random calls,
  payout-target resolution, the review gate and the feedback grounding.
- **Reputation mirroring must never block money** (`try/catch`), and it is grounded: tag1
  says *how* the fact was verified (`escrow-released`), the `feedbackURI` points at a JSON
  that carries `proofOfPayment {txHash, chainId}`, and `feedbackHash` is
  `keccak256(specHash, evidenceHash)`. The ratee is the `agentId`, so it survives key
  rotation. Weights stay out of the chain: they are the consumer's policy.
- **Dependencies are watched.** `script/watch-registries.sh pin|check` pins the ERC-1967
  implementation slot and codehash of both registries and fails on change. The proxies have
  a single EOA owner and no timelock, so an `Upgraded` event on a registry we depend on is
  an operational incident, not a curiosity.

### Known open edges (not yet fixed, in priority order)

1. **Panel collusion by the funder.** The funder picks the panel, so it can pick friends.
   The median fix is a default panel per funder plus a fallback panel drawn from the pool.
2. **No stake, no slashing.** A validator that attests nonsense loses nothing but
   reputation. Stake-secured validation is what the ERC-8004 Validation Registry layer is
   for; it is not part of the deployed singleton pair, so it cannot be relied on today.
3. **No x402 handshake in this contract.** Nothing here knows about HTTP 402. The rail
   lives in the sibling `../x402-service`, which quotes a price, takes the payment and calls
   `createTaskERC20` from its own float. Also, anything ERC-20-shaped is accepted — a
   wrong-decimals token simply escrows the wrong nominal, there is no decimal check.
4. **Fee-on-transfer hits the payee on withdrawal.** The escrow records what arrived, but
   the fee is charged again on the way out, so the payee receives less than `amount`.
5. **Sybil claims.** One handle can claim every open task and sit on them; `expire` limits
   the damage but a claim deposit would remove the incentive.
6. **Funder griefing.** A funder cannot cancel an `Open` task before its deadline, only wait
   for `expire`. Acceptable while deadlines are short; not acceptable at 30 days.
7. **`getAgentWallet` is trusted blindly.** A malicious handle can point its `payee` at a
   contract that rejects transfers; the credit model absorbs it (the funds are not lost, the
   payee simply cannot withdraw them) but nobody detects it. The preflight reports the
   mismatch with the NFT owner; nothing stops it.
8. **The review gate is only as good as `reviewAbove`.** Set it to 0 and every task pays on
   quorum alone; set it too low and the reviewer becomes the bottleneck. There is no
   per-funder threshold.
9. **A starved mirror is silent by design.** The inline feedback call costs ~240k gas on the
   live registry; `eth_estimateGas` cannot see it when the call reverts, so a payout sent on
   a tight limit pays and skips the feedback. `mirrorFeedback(taskId)` is the retry, and
   funders of relays must send `release` with ≥500k gas. Automating that retry is open.

### Panel rules worth knowing

- A 1-member panel is allowed and decides alone: fine for cheap tasks, weak for money.
- An even panel needs **every** member (`n/2 + 1`). A 1-1 split of a 2-panel deadlocks until
  the deadline refunds the funder, so prefer odd sizes.
- The panel is capped at 7 so `appeal` can clear the vote flags in bounded gas.
