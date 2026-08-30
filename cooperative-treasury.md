---
date: 2026-08-30
tags: [solidity, foundry, smart-contracts, evm, wagmi, nextjs, security, gas-optimization]
project: "[[Cooperative Treasury]]"
status: evergreen
---

# Cooperative Treasury — Session Learnings

Built an [[ERC-4626]]-*rejected* pull-payment treasury: buyer pays ETH in, it splits across an on-chain, admin-updatable [[Basis Points|basis-point]] share table, members withdraw for themselves. The interesting learnings are more general than the project — indexed below.

## Why not ERC-4626 here

[[ERC-4626]] models deposit-token-for-shares, redeem-shares-for-token. This use case is buyer-pays / artisans-split — there's no token being exchanged for a claim, just an incoming payment fanned out by a share table. **Heuristic: if "shares" represent a claim on future inflows rather than a claim on a pooled asset the holder deposited, it's not a vault — it's a payment splitter.** Don't reach for a standard because the word "shares" appears in both.

## The dynamic-denominator trick for auto-absorbing removed members

Core design insight, reusable pattern: → [[Dynamic Denominator Splitting]]

- Track `totalShares` = sum of *currently active* members' shares, capped at a fixed denominator (e.g. 10,000 bps).
- Split math divides by the **current** `totalShares`, never by the fixed cap.
- Consequence: removing a member shrinks the denominator, so everyone else's *effective* percentage rises automatically on the next split — no rebalance call, no frozen payouts, full distribution always guaranteed.
- The raw `shares` field never changes for survivors; only the ratio does. Expose a separate `getEffectiveSharePercentage()` view if consumers need the human-facing number — don't make them recompute `shares / totalShares` themselves.
- This only works if remainder handling is airtight (see below) — the whole trick is "always divide by what's actually there."

## Pull-payment accounting checklist

→ [[Pull Payment Pattern]]

A distribute/split function should be **pure storage mutation** — no `.call`, no loop-and-push. Checklist that generalizes beyond this project:
1. Credit a per-account `accruedBalance` mapping, nothing more.
2. Route unallocated remainder (integer-division dust, or 100% of it if there are zero eligible recipients) to a designated catch-all address's balance — never `require(remainder == 0)`, never drop it.
3. `withdraw()` is the *only* function that moves value. Zero the balance **before** the external call ([[Checks-Effects-Interactions]]), plus `nonReentrant` as defense in depth — belt and suspenders, not either/or.
4. A removed/deactivated account keeps its *already-accrued* balance withdrawable. Gate future participation on an `isActive` flag; gate withdrawal only on `accruedBalance > 0`. Conflating "no longer active" with "forfeits past earnings" is a subtle correctness bug that's easy to introduce by convenience (e.g. `delete members[x]`).

## Gas: batch storage ops, and watch loops specifically

- Read a storage struct into memory once, mutate the memory copy, write back once — fewer implicit SLOAD/SSTORE than touching `storageRef.fieldA` / `.fieldB` separately across a function.
- **[[Slither]] `costly-loop` detector**: flags a storage write that happens once per loop iteration when it could be accumulated locally and written once after the loop. Concretely: a constructor that loops over an initial-members array calling an "add member" helper that does `totalShares += x` internally — refactor the helper to take/return a running total (no storage write), accumulate in a local var across the loop, and write to storage exactly once after. The single-item call path (e.g. the public `addMember`) still writes once immediately — same helper, caller decides when to persist.
- `unchecked { ++i; }` for loop counters bounded by a known-safe array length is free correctness (can't realistically overflow) traded for lower gas — a default worth reaching for in Solidity ≥0.8, not a micro-optimization to skip.
- Named mapping parameters (`mapping(address account => Member)`) — pure readability, zero cost, available since Solidity 0.8.18. Prefer over positional mapping types now.

## Foundry testing gotchas

- `vm.expectRevert(Error.selector)` requires an **exact** match against the revert data. A custom error *with arguments* (`error Foo(address, uint256)`) encodes more than 4 bytes, so this fails even though the right error fired. Use `vm.expectPartialRevert(Error.selector)` instead — it matches the 4-byte selector prefix and ignores trailing ABI-encoded args. Parameterless errors are fine with plain `expectRevert`.
- A low-level `.call` **swallows the callee's revert reason** and surfaces it only as `success = false`. So: contract A's function does `.call` to B, B reverts with `SpecificError()` — A doesn't see `SpecificError`, A just sees `false` and (if written that way) reverts with its own generic `TransferFailed()`. When testing a reentrancy guard through a `.call` boundary, expect the *outer* function's own failure error, not the inner guard's error — and separately assert state didn't change, since the whole tx still reverted.
- Order-of-operations bug hiding in a "should be equivalent" share reassignment: moving two members from (25%, 75%) to (50%, 50%) *by calling update twice* can transiently exceed a fixed-sum cap depending on which one you update first (increasing the one with headroom last, decreasing the one over budget first). A cap invariant enforced per-call, not per-batch, makes call order load-bearing — worth a code comment wherever this bites you, because it silently reads like a random test failure otherwise.

## Deploy-script secret hygiene

- Don't read the deployer's private key from `.env` at all. Use `cast wallet import <name> --interactive` (Foundry's encrypted keystore) and `forge script ... --account <name> --sender <address> --broadcast`. `vm.startBroadcast()` called with **no argument** picks up the CLI-supplied signer — no key ever touches an env var, a shell history, or a file.
- `${VAR}` interpolation inside `foundry.toml` (`[rpc_endpoints]`, `[etherscan]`) keeps RPC URLs and API keys out of the tracked config file entirely — resolved at invocation time from the shell/`.env`.
- **Gitignore trap**: a blanket `.env*` pattern (the default `create-next-app` gitignore ships this) also matches `.env.local.example` — the very file you want tracked for onboarding. Needs an explicit `!.env.local.example` exception line, same as `.env.example` needs `!.env.example` against a bare `.env` root-level ignore. Always `git check-ignore -v` a freshly-scaffolded project's example-env file before trusting it'll actually get committed.

## Next.js 16 / wagmi v3 hydration mismatch

→ [[React Hydration Mismatch]]

- `useAccount()` from wagmi restores a previously-authorized wallet connection **after mount**, asynchronously — but the server-rendered HTML (especially a statically-prerendered page) was built with no wallet connected. If the client's very first paint already reflects the restored connection, React's hydration diff fails: server said `<button>Connect</button>`, client says `<div>Connected as 0x...</div>`.
- Fix: gate all wallet-dependent JSX behind a `mounted` boolean that starts `false` and flips to `true` inside a `useEffect` (which never runs during SSR or the first client render pass). First client render therefore matches the server exactly; the "real" UI appears one tick later, invisibly.
- This is a **generic pattern for any client-only browser API state** (wallet connection, `localStorage`, `matchMedia`, geolocation) rendered inside an app-router page that gets statically prerendered — not wagmi-specific.
- Caught this only by actually opening the built app in a real browser (via [[claude-in-chrome]]) and reading a Next.js dev-overlay error — `forge test` and `next build`/`tsc --noEmit` both passed clean. **Unit tests and type-checks don't catch hydration mismatches; only a browser does.**

## Verification workflow that actually caught bugs

1. `forge build` / `forge test` — logic correctness, fast, no chain needed.
2. Local `anvil` + `cast send`/`cast call` — real on-chain smoke test of the deployed bytecode + a real split, using `--unlocked --from <account>` against anvil's own pre-funded accounts instead of fumbling with copy-pasted private keys.
3. Point the frontend at the anvil deployment and load it in an actual browser ([[claude-in-chrome]]) — this is the step that caught the hydration bug. Matching the frontend's configured `chainId` to the local node's actual chain ID mattered (swapped `viem/chains`' `baseSepolia` for `foundry` temporarily, reverted after).
4. [[Slither]] as a final static-analysis pass on top of manual review + compiler lints — caught the constructor-loop storage-write pattern that neither `forge build`'s lints nor the test suite flagged.

Each layer caught something the others didn't. None of them alone would have shipped a clean result.

## Git history as documentation

Asked to make commits "logical enough that a new developer can follow along" — the resulting shape: spec doc → scaffold/deps → contract → tests → deploy tooling → README → frontend, one concern per commit, each one independently buildable (`forge build`/`forge test` pass at every commit, not just HEAD). Splitting a single edited file's final state backward across commits (e.g. `foundry.toml` gained its `[rpc_endpoints]` block only in the deploy-tooling commit, not the scaffold commit) is worth the extra `git add`/edit choreography when the file's sections genuinely belong to different concerns.

## Related

- [[Solidity]]
- [[Foundry]]
- [[OpenZeppelin AccessControl]]
- [[ReentrancyGuard]]
- [[Pull Payment Pattern]]
- [[Dynamic Denominator Splitting]]
- [[Slither]]
- [[React Hydration Mismatch]]
- [[wagmi]]
- [[Base Sepolia]]
