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

- Native ETH only (no ERC-20 in the MVP): no `SafeERC20` footguns and no decimal mixing.
- Checks-effects-interactions everywhere, `nonReentrant` on every function that moves
  value, `address(this).balance` is the invariant for `totalLocked`.
- Reputation mirroring is wrapped in `try/catch`: a paused or broken ERC-8004 registry can
  never block a payout.
- Attestation covers `Submitted` only; scores are bounded to 100; an agent cannot be its
  own validator through the money path, only the funder is trusted for refunds.
- Tested: 39 unit and fuzz tests plus a `Handler`-driven invariant
  (`address(this).balance == totalLocked`) over 128k random calls, 0 reverts.

### Known open edges (not yet fixed, in priority order)

1. **Panel collusion by the funder.** The funder picks the panel, so it can pick friends.
   The median fix is a default panel per funder plus a fallback panel drawn from the pool.
2. **No stake, no slashing.** A validator that attests nonsense loses nothing but
   reputation. Stake-secured validation is what the ERC-8004 Validation Registry layer is
   for; it is not part of the deployed singleton pair, so it cannot be relied on today.
3. **No ERC-20 / x402 path.** x402 settles in USDC base units over HTTP; the escrow must
   accept USDC (Base native `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`) before the HTTP
   rail and the escrow can share a task. Until then x402 can only be the payment *into* a
   funder's wallet, not the escrow itself.
4. **Sybil claims.** One handle can claim every open task and sit on them; `expire` limits
   the damage but a claim deposit would remove the incentive.
5. **Funder griefing.** A funder cannot cancel an `Open` task before its deadline, only wait
   for `expire`. Acceptable while deadlines are short; not acceptable at 30 days.

### Panel rules worth knowing

- A 1-member panel is allowed and decides alone: fine for cheap tasks, weak for money.
- An even panel needs **every** member (`n/2 + 1`). A 1-1 split of a 2-panel deadlocks until
  the deadline refunds the funder, so prefer odd sizes.
- The panel is capped at 7 so `appeal` can clear the vote flags in bounded gas.
