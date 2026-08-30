# Problem Statement:

The Aggregator Who Pays Late, In Cash, Minus a Cut

Sixteen Warli painters in a village outside Palghar sell through a local aggregator who collects buyer payments in a lump sum, then pays each artisan weeks later, in cash, minus a cut nobody ever agreed to. Nobody's ever seen the math. When a member leaves the group or a new one joins, the payouts get even murkier.

The cooperative wants a shared treasury that does what the aggregator claims to do, honestly: buyer money comes in, and it splits automatically across whoever the current members actually are, by a share they can see and adjust together.

The Treasury should be an ERC-4626 Tokenized Vault, (this is my guess, we will discuss and come to the final solution)

# Tech Stack

- Solidity
- Foundry
- OpenZeppelin (AccessControl or Ownable2Step)
- Pull-payment pattern (hand-rolled)
- Base Sepolia
- Next.js + wagmi/viem (minimal dashboard)

# Learnings

1. Reading payout shares from on-chain state instead of hardcoding percentages
2. Making sure a payout only reaches members who are actually registered at that moment
3. The gas and safety reasons to let members withdraw their own share instead of the contract pushing payments in a loop
4. Handling the leftover cents that don't divide evenly

# What to do:

1. Build a way to register cooperative members and assign each a share of future income.
2. Let a buyer payment arrive and be split according to current member shares, not a snapshot from whenever the contract was deployed.
3. Give a cooperative-admin role the ability to add or remove members, and make sure a removed member stops receiving future splits.
4. Let members withdraw their accumulated share themselves, rather than having the contract send money to everyone automatically.
5. Decide what happens to amounts that don't divide evenly across shares, don't let that leftover just disappear. (create a protocol address state variable, that will receive the leftover amount)

# Assumptions

1. One possibility could be to divide the amount into 16 equal shares i.e. each painters share will be 6.25% ?
2. OR How can we determine shares while deployment if we go with a struct and each artisan having different shares?
3. Member struct will include the following members: 
```solidity
struct Member {
    uint256 shares;
    uint256 accruedBalance;
}
```
4. I don't think ERC4626 is the solution here because it requires tokens to be deposited in return for the shares and for this use case the payment comes from the buyer and then the split happens.
5. Adding member shares must be admin gated
6. OZ's AccessControl can be used for different roles
7. Can ERC4626 be used here ?

# Output

- Deliverable. A single GitHub repo with the treasury contract, tests covering a member joining and leaving mid-cycle, and a README describing how a payment splits.


# Acceptance Criteria:

A buyer's payment lands in the treasury and every current member can see and withdraw their correct share — with no member ever paid twice, no removed member ever paid again, and no leftover money stuck with nowhere to go

# Test Cases:

1. Shares are read from an on-chain, updatable member table - 20 points
Passes if Each member's share is looked up from a mapping/struct that can be updated after deployment, and the split function reads current values from it.
Fails if Share percentages are hardcoded as constants or literals in the split function's logic itself.

2. Payouts reach only currently registered members - 20 points
Passes if A member removed before a payment splits receives no share of that payment.
Fails if A removed member can still receive or accrue a share of a payment that splits after their removal.

3.Member add/remove is admin-gated - 8 points
Passes if Adding or removing a member requires a specific cooperative-admin role, not an open call from any address.
Fails if Any address can add or remove a member with no access restriction.

4.Members withdraw their own share (pull, not push) - 8 points
Passes if A payment splits by crediting each member's accrued balance, and members call a separate function to withdraw their own funds.
Fails if The distribution function loops over members and sends value to each of them directly within that same transaction.

5.Rounding remainder is accounted for - 7 points
Passes if Any leftover amount from integer division is tracked somewhere (credited to a member, carried to the next split, or otherwise recorded) rather than lost.
Fails if The remainder from an uneven split is silently dropped and unaccounted for anywhere in contract state.

6.Member shares always sum to a fixed total - 5 points
Passes if Adding, removing, or updating a member enforces that total shares sum to a fixed denominator (e.g., 10000 basis points).
Fails if Shares can be added or updated with no check against the total, allowing shares to sum to more or less than the fixed denominator.

7.No double withdrawal of the same payout - 7 points
Passes if A member's withdrawable balance is zeroed or decremented before/atomically with the transfer, so calling withdraw twice in a row does not pay out twice.
Fails if Calling the withdrawal function twice in succession transfers funds to the same member both times.

8.No credentials in tracked files - 5 points
Passes if No credential, key, or authenticated URL appears anywhere in the tracked repository.
Fails if Any private key, API key, or authenticated URL is found in a tracked file.


# Important

- Agent skills for secure smart contract development with OpenZeppelin Contracts libraries are added and are available.
- Reference: [develop-secure-contracts](https://github.com/OpenZeppelin/openzeppelin-skills/blob/main/skills/develop-secure-contracts/SKILL.md)