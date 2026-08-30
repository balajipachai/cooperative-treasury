# Cooperative Treasury

An on-chain replacement for an aggregator who pays cooperative members late, in cash,
minus an unagreed cut. A buyer's payment lands in the treasury and splits automatically
across whoever the *current* registered members are, by a share they can see and adjust
together — no snapshot-at-deploy-time hardcoding, no member paid twice, no removed
member paid again, and no leftover money stuck with nowhere to go.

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
`updateMemberShares` call.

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

### Worked example — auto-absorption on removal

Four members, 2,500 bps (25%) each, `totalShares = 10,000`:

```
Payment #1: 400 ETH -> Alice 100, Bob 100, Carol 100, Dave 100
```

Dave is removed mid-cycle. `totalShares` drops to 7,500 — **nobody's stored `shares`
number changes**, but the split denominator shrinks:

```
Payment #2: 300 ETH, split by shares/totalShares (2500/7500 each) ->
  Alice += 100, Bob += 100, Carol += 100 (Dave gets 0, forever)
```

Dave's 25% is auto-absorbed pro-rata by the remaining three members purely because the
denominator shrank — no rebalance call is needed. `getMemberSharePercentageBps` reflects
this effective percentage (now 33.3% each) even though the raw `shares` field still
reads 2,500 for each.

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
- **O(1) member removal**: `memberList` uses swap-and-pop with an index mapping, so
  removing a member doesn't scan the array.

## Build & test

```shell
forge build
forge test -vvv
```

The suite (`test/CooperativeTreasury.t.sol`) covers a member joining and leaving
mid-cycle, admin-gating, pull-only distribution, rounding-remainder accounting, the
fixed-share-denominator invariant, double-withdrawal prevention (including a reentrancy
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
