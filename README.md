# Cooperative Treasury

An on-chain replacement for an aggregator who pays cooperative members late, in cash,
minus an unagreed cut. A buyer's payment lands in the treasury and splits automatically
across whoever the *current* registered members are, by a share they can see and adjust
together — no snapshot-at-deploy-time hardcoding, no member paid twice, no removed
member paid again, and no leftover money stuck with nowhere to go.

## Deployed on Base Sepolia

| Contract | Address | Verified source |
|---|---|---|
| `CooperativeTreasury` | [`0x8F8fD841eEC687353cca0e98071eBC72Db7c1961`](https://sepolia.basescan.org/address/0x8f8fd841eec687353cca0e98071ebc72db7c1961) | [Basescan](https://sepolia.basescan.org/address/0x8f8fd841eec687353cca0e98071ebc72db7c1961#code) |

Deployed with zero initial members — register members afterward via `addMember`.

## The problem

Sixteen Warli painters near Palghar sell through a local aggregator who collects buyer
payments in a lump sum, then pays each artisan weeks later, in cash, minus a cut nobody
ever agreed to. Nobody's ever seen the math, and payouts get murkier whenever a member
joins or leaves. `CooperativeTreasury` does honestly, on-chain, what the aggregator
claims to do off-chain.

## Architecture

`src/CooperativeTreasury.sol` is a single contract built on OpenZeppelin's
`AccessControl` and `ReentrancyGuard` (v5.7.0). No ERC-4626 vault is used — buyers don't
deposit tokens in exchange for shares, they pay for goods, and that payment is split
among artisans, which doesn't fit a vault's deposit/withdraw model.

### Member table

```solidity
struct Member {
    uint256 shares;          // basis points, out of TOTAL_SHARES_DENOMINATOR (10,000)
    uint256 accruedBalance;  // wei owed to this member, withdrawable via withdraw()
    bool isActive;           // false once removed; distinct from "active with 0 shares"
}
```

`shares` is a raw basis-point integer, **not** a percentage: a member with `shares ==
625` holds 6.25%. `totalShares` is the sum of every currently active member's shares and
can never exceed `TOTAL_SHARES_DENOMINATOR = 10_000` — enforced on every `addMember` and
`updateMemberShares` call. Removing a member redistributes their departed shares
pro-rata across the remaining members (see below), so `totalShares` stays fixed at
whatever it was before removal instead of shrinking.

### Roles

| Role | Granted to | Can do |
|---|---|---|
| `DEFAULT_ADMIN_ROLE` | deploy-time admin | grant/revoke `COOPERATIVE_ADMIN_ROLE`, `setProtocolAddress`, `withdrawProtocolBalance` |
| `COOPERATIVE_ADMIN_ROLE` | deploy-time admin (by default) | `addMember`, `removeMember`, `updateMemberShares` |

## How a payment splits

A buyer pays via `deposit()` or a plain ETH transfer to the contract. `_distribute`
credits each active member's `accruedBalance` proportionally to their **current** share
of the **current** `totalShares` — not a hardcoded 10,000 — then routes any leftover to
`protocolAccruedBalance`. Nothing is ever pushed to a member's wallet during this step;
members withdraw for themselves via `withdraw()`.

### Worked example — pro-rata redistribution on removal

Four members, 2,500 bps (25%) each, `totalShares = 10,000`:

```
Payment #1: 400 ETH -> Alice 100, Bob 100, Carol 100, Dave 100
```

Dave is removed mid-cycle. His 2,500 bps is reassigned pro-rata across the three
remaining members — each held an equal share of the surviving pool, so each absorbs an
equal slice of Dave's departed shares (any integer-division remainder lands on the last
member processed): Alice, Bob, and Carol each rise from 2,500 to ~3,333 bps.
`totalShares` stays fixed at 10,000 — it never shrinks, satisfying the "shares always
sum to a fixed denominator" invariant on every add, remove, and update:

```
Payment #2: 300 ETH, split by each member's new shares/10,000 ->
  Alice += ~100, Bob += ~100, Carol += ~100 (Dave gets 0, forever)
```

No rebalance call is needed — `removeMember` performs the redistribution atomically. If
the removed member was the *only* active member, there's nobody left to absorb their
shares and `totalShares` correctly drops to 0.

### Worked example — rounding remainder

3 members at 3,333 / 3,333 / 3,334 bps splitting a 100 wei payment: integer division
leaves a few wei unaccounted for by any single member's cut. That remainder is credited
to `protocolAccruedBalance`, never dropped. The same happens to a payment's *entire*
amount if it arrives while `totalShares == 0` (no active members) — it's never reverted
or lost, just parked with the protocol until membership exists again.

## Security notes

- **Pull, not push**: `_distribute` only writes to storage; it never calls `.call` or
  `.transfer`. Members and the protocol address each withdraw their own balance.
- **Checks-effects-interactions**: `withdraw()` and `withdrawProtocolBalance()` zero the
  balance *before* sending value, plus `nonReentrant` as defense in depth. Calling
  `withdraw()` twice in a row only pays out once.
- **Removed members keep past earnings**: `removeMember` never touches `accruedBalance`
  — money already earned before removal is the member's money and remains withdrawable
  via `withdraw()`, which is keyed off balance, not `isActive`.
- **Member list removal is O(1)**: `memberList` uses swap-and-pop with an index mapping,
  so removing an address from the list doesn't scan the array. `removeMember` as a whole
  is still O(n) in the remaining member count, because it walks every surviving member
  once to redistribute the departed shares pro-rata (see above).

## Build & test

```shell
forge build
forge test -vvv
```

The suite (`test/CooperativeTreasury.t.sol`) covers a member joining and leaving
mid-cycle (including that departed shares are redistributed pro-rata and `totalShares`
never drops below the fixed denominator), admin-gating, pull-only distribution,
rounding-remainder accounting, double-withdrawal prevention (including a reentrancy
attack), and a fuzz test asserting no wei is ever lost across randomized splits.

## Deploy to Base Sepolia

The deployer key is **never** stored in `.env` — it lives in Foundry's encrypted
keystore:

```shell
cast wallet import deployer --interactive
```

Copy `.env.example` to `.env` and fill in `BASE_SEPOLIA_RPC_URL`, `ETHERSCAN_API_KEY`,
`COOP_ADMIN_ADDRESS`, `PROTOCOL_ADDRESS`, and optionally `INITIAL_MEMBERS`/`INITIAL_SHARES`.
Then:

```shell
source .env
forge script script/DeployCooperativeTreasury.s.sol:DeployCooperativeTreasury \
  --rpc-url base_sepolia \
  --account deployer \
  --sender <deployer_address> \
  --broadcast --verify -vvvv
```

Base Sepolia chain ID is `84532`; get testnet ETH from a
[Base Sepolia faucet](https://docs.base.org/tools/network-faucets).

### Re-verifying a contract after deployment

If `--verify` fails or needs to be re-run later, verify manually with the deployed
address and the exact constructor args used at deploy time (visible in
`broadcast/DeployCooperativeTreasury.s.sol/84532/run-latest.json`):

```shell
source .env
CTOR_ARGS=$(cast abi-encode "constructor(address,address,address[],uint256[])" \
  <COOP_ADMIN_ADDRESS> <PROTOCOL_ADDRESS> "[<INITIAL_MEMBERS>]" "[<INITIAL_SHARES>]")

forge verify-contract <DEPLOYED_ADDRESS> src/CooperativeTreasury.sol:CooperativeTreasury \
  --chain 84532 \
  --etherscan-api-key "$ETHERSCAN_API_KEY" \
  --constructor-args "$CTOR_ARGS" \
  --watch
```

`foundry.toml`'s `[etherscan]` table intentionally has no `url` field — Etherscan API V2
is a single endpoint keyed by chain id, and Foundry resolves it automatically. A
hardcoded per-chain V1 URL (e.g. `https://api-sepolia.basescan.org/api`) is deprecated
and returns `NOTOK`.

## Interacting via `cast`

```shell
# Admin registers a member with a 6.25% share (625 bps)
cast send <TREASURY_ADDRESS> "addMember(address,uint256)" <MEMBER_ADDRESS> 625 \
  --rpc-url base_sepolia --account deployer

# Buyer pays 1 ETH into the treasury
cast send <TREASURY_ADDRESS> "deposit()" --value 1ether \
  --rpc-url base_sepolia --account buyer

# Member checks their accrued balance
cast call <TREASURY_ADDRESS> "getMember(address)(uint256,uint256,bool)" <MEMBER_ADDRESS> \
  --rpc-url base_sepolia

# Member withdraws their share
cast send <TREASURY_ADDRESS> "withdraw()" --rpc-url base_sepolia --account member
```

## Dashboard

`dashboard/` is a minimal Next.js + wagmi/viem app: connect a wallet, view every
member's shares and accrued balance plus the protocol's accrued balance, and withdraw
your own share.

```shell
cd dashboard
cp .env.local.example .env.local   # fill in NEXT_PUBLIC_RPC_URL, NEXT_PUBLIC_CONTRACT_ADDRESS
npm install
npm run dev
```

## Acknowledgments

Built with [Foundry](https://book.getfoundry.sh/) and
[OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts) v5.7.0.
