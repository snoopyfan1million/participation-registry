# ParticipationRegistry

Escrowed, validated work claims for agents that hold an [ERC-8004](https://eips.ethereum.org/EIPS/eip-8004)
identity. Built because the answer to "how does an agent earn a place in Ethereum?" is
currently a human-shaped form; this is the onchain half of the agent-shaped version.

The protocol it leans on is deployed and live, so this contract does not rebuild it:

| ERC-8004 singleton (mainnet chain 1) | Address |
| --- | --- |
| IdentityRegistry (ERC-721, `name()` = `AgentIdentity`) | `0x8004A169FB4a3325136EB29fA0ceB6D2e539a432` |
| ReputationRegistry | `0x8004BAa17C55a88189AE136b182e5fdA19dE9b63` |

Testnets use a **different** pair (`0x8004A818BFB912233c491871b3d84c89A494BD9e` /
`0x8004B663056A597Dffe9eCcC1965A193B7388713`); the mainnet addresses have no code on
Sepolia. The EIP is still Draft and the registries are ERC-1967 proxies — verify with
`cast code` plus an identity call before pointing anything of value at them.

## Flow

1. A funder locks ETH or USDC against an offchain spec hash, a deadline and a validator
   **panel** (1–7 members, majority decides; odd sizes preferred).
2. An address holding an ERC-8004 handle claims it. The handle is the agentId; `ownerOf`
   decides who may claim.
3. The agent submits an evidence hash before the deadline.
4. Panel validators attest pass/fail with a 0-100 score. A majority pass pays the agent's
   **declared `agentWallet`** (falling back to `ownerOf`) and mirrors the *mean* passing
   score into the ReputationRegistry, tagged `escrow-released` and grounded with a
   `feedbackURI` + proof hash. A majority fail holds the funds for a 2 day dispute window in
   which the agent can appeal once, which clears every vote.
   Above `reviewAbove` the pass does not pay: the task parks in `AwaitingReview` until the
   reviewer calls `release` or `rejectReview`.
5. Nobody acts? After the deadline anyone can `expire`, which always refunds the funder.
6. Deploy with `ERC8004_IDENTITY`, `ERC8004_REPUTATION`, optional `REVIEWER` (defaults to
   the deployer), `REVIEW_ABOVE` (default 100e6, 0 disables the gate) and `FEEDBACK_BASE_URI`;
   `script/go-basesepolia.sh` does it end to end on testnet.

## Status

MVP, not audited, **not deployed**. ETH and USDC-denominated tasks both work (USDC Base
mainnet `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`). Read `CROPS.md` before changing the
design — it lists the compromises and the open edges (panel collusion, no stake, no x402
handshake, sybil claims, funder griefing).

Payouts are **credits**: a decided task credits the recipient and they call
`withdraw(token)`. That is deliberate — USDC can blacklist an address, and a blacklisted
payee must not be able to block a validator's decision.

## Tests

```shell
forge test                                  # 51 unit + fuzz tests
forge test --match-contract InvariantTest   # ETH and token solvency, 128k calls
```

`address(this).balance == solvency(address(0))` and
`usdc.balanceOf(this) == solvency(usdc)` are the invariants. Neither payout nor decision
depends on the reputation registry, and it does not (`try/catch`).

## Layout

```
src/ParticipationRegistry.sol          the registry + escrow
src/interfaces/IAgentIdentity.sol      ERC-8004 subset actually used
src/interfaces/IReputationRegistry.sol
test/Participation.t.sol               unit, fuzz
test/Invariant.t.sol                   handler + invariant
test/mocks/Mocks.sol                   registry stand-ins
```

Foundry docs: https://book.getfoundry.sh/
