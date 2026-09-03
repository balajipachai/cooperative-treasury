// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title CooperativeTreasury
/// @notice Splits incoming buyer payments across currently registered cooperative
///         members according to an on-chain, admin-updatable share table. Members
///         pull their own accrued balance instead of being paid in a push loop.
/// @dev Shares are plain integers denominated in basis points (bps) out of
///      TOTAL_SHARES_DENOMINATOR — e.g. a member with `shares == 625` holds 6.25% of
///      totalShares, NOT 625%. `totalShares` is the sum of every currently active
///      member's `shares` and is capped at TOTAL_SHARES_DENOMINATOR. Removing a member
///      redistributes their departed shares pro-rata across the remaining active
///      members (see removeMember) instead of shrinking the denominator, so
///      totalShares stays fixed at whatever it was before removal — the sum of active
///      members' shares never drifts below the fixed denominator, and no separate
///      rebalance call is ever needed.
contract CooperativeTreasury is AccessControl, ReentrancyGuard {
    /// @notice Role permitted to add, remove, and re-share cooperative members.
    bytes32 public constant COOPERATIVE_ADMIN_ROLE = keccak256("COOPERATIVE_ADMIN_ROLE");

    /// @notice Basis-point denominator; a member's `shares` is out of this total.
    ///         `totalShares` (the sum of active members' shares) can never exceed it.
    uint256 public constant TOTAL_SHARES_DENOMINATOR = 10_000;

    struct Member {
        uint256 shares; // basis points, out of TOTAL_SHARES_DENOMINATOR (not a percentage)
        uint256 accruedBalance; // wei owed to this member, withdrawable via withdraw()
        bool isActive; // false once removed; distinct from "active with 0 shares"
    }

    /// @notice Per-member share and balance record, keyed by member address.
    mapping(address account => Member) public members;

    /// @dev Addresses of currently active members only, for iteration during a split.
    address[] public memberList;

    /// @dev 1-based index into memberList; 0 means "not present". Enables O(1) removal
    ///      from memberList via swap-and-pop without scanning the array.
    mapping(address account => uint256 index) private memberIndex;

    /// @notice Sum of shares of all currently active members. Always <= TOTAL_SHARES_DENOMINATOR.
    uint256 public totalShares;

    /// @notice Address that receives amounts that don't divide evenly across shares,
    ///         and any payment received while there are zero active members.
    address public protocolAddress;

    /// @notice Wei owed to protocolAddress, withdrawable via withdrawProtocolBalance().
    uint256 public protocolAccruedBalance;

    event MemberAdded(address indexed member, uint256 shares);
    event MemberRemoved(address indexed member);
    event MemberSharesUpdated(address indexed member, uint256 oldShares, uint256 newShares);
    event PaymentDistributed(address indexed payer, uint256 amount, uint256 remainderToProtocol);
    event Withdrawal(address indexed member, uint256 amount);
    event ProtocolWithdrawal(uint256 amount);
    event ProtocolAddressUpdated(address indexed oldAddress, address indexed newAddress);

    error ZeroAddress();
    error ZeroAmount();
    error ZeroShares();
    error MemberAlreadyActive(address member);
    error MemberNotActive(address member);
    error TotalSharesExceeded(uint256 attempted, uint256 max);
    error ArrayLengthMismatch();
    error NoAccruedBalance();
    error TransferFailed();

    /// @notice Deploys the treasury and optionally registers an initial set of members.
    /// @param admin Receives DEFAULT_ADMIN_ROLE and COOPERATIVE_ADMIN_ROLE.
    /// @param protocolAddress_ Receives rounding remainders and zero-member deposits.
    /// @param initialMembers Optional initial member addresses (parallel to initialShares).
    /// @param initialShares Optional initial member shares in basis points (parallel to initialMembers).
    constructor(
        address admin,
        address protocolAddress_,
        address[] memory initialMembers,
        uint256[] memory initialShares
    ) {
        if (admin == address(0) || protocolAddress_ == address(0)) revert ZeroAddress();
        if (initialMembers.length != initialShares.length) revert ArrayLengthMismatch();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(COOPERATIVE_ADMIN_ROLE, admin);

        protocolAddress = protocolAddress_;

        // Accumulate in a local variable and write totalShares to storage once after the
        // loop, rather than once per iteration (flagged by static analysis as a costly
        // storage write inside a loop) — _registerMember validates against and returns
        // the running total without touching storage itself.
        uint256 runningTotal = 0;
        uint256 len = initialMembers.length;
        for (uint256 i = 0; i < len;) {
            runningTotal = _registerMember(initialMembers[i], initialShares[i], runningTotal);
            unchecked {
                ++i;
            }
        }
        totalShares = runningTotal;
    }

    // ---------------------------------------------------------------------
    // Membership management (admin-gated)
    // ---------------------------------------------------------------------

    /// @notice Registers a new member with a share of future payments.
    /// @dev Re-adding a previously-removed address preserves any unwithdrawn
    ///      accruedBalance from before their removal — see _registerMember.
    /// @param member Address to register. Must not already be an active member.
    /// @param shares Share of future payments in basis points (e.g. 625 == 6.25%).
    ///        Must be > 0, and `totalShares + shares` must not exceed TOTAL_SHARES_DENOMINATOR.
    function addMember(address member, uint256 shares) external onlyRole(COOPERATIVE_ADMIN_ROLE) {
        totalShares = _registerMember(member, shares, totalShares);
    }

    /// @dev Validates and records a new member against `currentTotal` — the running total
    ///      of shares assigned so far — WITHOUT writing to the `totalShares` storage slot;
    ///      the caller persists the returned value. This lets the constructor accumulate
    ///      shares across its initial-member loop in a local variable and write
    ///      `totalShares` to storage exactly once after the loop, instead of once per
    ///      iteration, while `addMember` writes it once immediately as normal.
    ///
    ///      Reads the member's existing storage record into memory once, mutates only
    ///      the fields that change, and writes it back in a single SSTORE-batching
    ///      assignment. `accruedBalance` is read and rewritten unchanged, so a
    ///      previously-removed member's unwithdrawn balance survives re-registration.
    /// @return newTotal `currentTotal + shares`, to be persisted by the caller.
    function _registerMember(address member, uint256 shares, uint256 currentTotal) internal returns (uint256 newTotal) {
        if (member == address(0)) revert ZeroAddress();
        if (shares == 0) revert ZeroShares();

        Member memory m = members[member];
        if (m.isActive) revert MemberAlreadyActive(member);

        newTotal = currentTotal + shares;
        if (newTotal > TOTAL_SHARES_DENOMINATOR) revert TotalSharesExceeded(newTotal, TOTAL_SHARES_DENOMINATOR);

        m.shares = shares;
        m.isActive = true;
        members[member] = m;

        memberList.push(member);
        memberIndex[member] = memberList.length; // 1-based

        emit MemberAdded(member, shares);
    }

    /// @notice Removes a member and redistributes their departed shares pro-rata across
    ///         the remaining active members, so totalShares stays fixed at whatever it
    ///         was before removal instead of shrinking.
    /// @dev Deliberately does NOT touch accruedBalance: money already earned from splits
    ///      that happened while this member was active is the member's money, not the
    ///      cooperative's or the protocol's, so it must remain withdrawable. withdraw()
    ///      is keyed off accruedBalance rather than isActive for exactly this reason.
    ///
    ///      Redistribution walks every remaining active member once — O(n) in
    ///      memberList length, unlike the O(1) list removal itself — to compute and
    ///      write each member's new pro-rata share; see _redistributeShares. If the
    ///      removed member was the only active member, there is nobody left to absorb
    ///      their shares and totalShares correctly drops to 0.
    /// @param member Address to deactivate. Must currently be active.
    function removeMember(address member) external onlyRole(COOPERATIVE_ADMIN_ROLE) {
        Member memory m = members[member];
        if (!m.isActive) revert MemberNotActive(member);

        uint256 removedShares = m.shares;

        m.shares = 0;
        m.isActive = false;
        members[member] = m;

        _removeFromMemberList(member);

        uint256 remainingTotal = totalShares - removedShares;
        if (remainingTotal > 0) {
            _redistributeShares(removedShares, remainingTotal);
        } else {
            totalShares = 0;
        }

        emit MemberRemoved(member);
    }

    /// @dev Reassigns `sharesToRedistribute` (the departed member's former shares)
    ///      across every address currently in memberList, proportional to each
    ///      member's existing share of `remainingTotalBefore` (totalShares as it stood
    ///      immediately before the removed member's shares were subtracted out). The
    ///      last member visited absorbs whatever integer-division rounding left over,
    ///      instead of a separately-tracked remainder, so the amounts handed out here
    ///      always sum to exactly `sharesToRedistribute` — totalShares itself is left
    ///      untouched by this function because that sum is conserved automatically.
    /// @param sharesToRedistribute The removed member's former basis-point shares.
    /// @param remainingTotalBefore Sum of the remaining active members' shares,
    ///        i.e. totalShares immediately after subtracting sharesToRedistribute.
    function _redistributeShares(uint256 sharesToRedistribute, uint256 remainingTotalBefore) internal {
        uint256 distributed = 0;
        uint256 len = memberList.length;
        uint256 lastIdx = len - 1;
        for (uint256 i = 0; i < len;) {
            address account = memberList[i];
            uint256 oldShares = members[account].shares;

            uint256 add = i == lastIdx
                ? sharesToRedistribute - distributed
                : (sharesToRedistribute * oldShares) / remainingTotalBefore;

            if (add > 0) {
                uint256 newShares = oldShares + add;
                members[account].shares = newShares;
                distributed += add;
                emit MemberSharesUpdated(account, oldShares, newShares);
            }

            unchecked {
                ++i;
            }
        }
    }

    /// @notice Updates an active member's share of future payments.
    /// @param member Address to reshare. Must currently be active.
    /// @param newShares New basis-point share; must be > 0, and
    ///        `totalShares - oldShares + newShares` must not exceed TOTAL_SHARES_DENOMINATOR.
    function updateMemberShares(address member, uint256 newShares) external onlyRole(COOPERATIVE_ADMIN_ROLE) {
        Member memory m = members[member];
        if (!m.isActive) revert MemberNotActive(member);
        if (newShares == 0) revert ZeroShares();

        uint256 oldShares = m.shares;
        uint256 newTotal = totalShares - oldShares + newShares;
        if (newTotal > TOTAL_SHARES_DENOMINATOR) revert TotalSharesExceeded(newTotal, TOTAL_SHARES_DENOMINATOR);

        m.shares = newShares;
        members[member] = m;
        totalShares = newTotal;

        emit MemberSharesUpdated(member, oldShares, newShares);
    }

    /// @dev Swap-and-pop removal from memberList: moves the last element into the
    ///      removed slot (unless it IS the last element) and updates its index, then
    ///      pops the array. O(1) regardless of memberList length.
    function _removeFromMemberList(address member) internal {
        uint256 idx = memberIndex[member]; // 1-based
        uint256 lastIdx = memberList.length;

        if (idx != lastIdx) {
            address lastMember = memberList[lastIdx - 1];
            memberList[idx - 1] = lastMember;
            memberIndex[lastMember] = idx;
        }

        memberList.pop();
        delete memberIndex[member];
    }

    // ---------------------------------------------------------------------
    // Payments
    // ---------------------------------------------------------------------

    /// @notice Explicit entrypoint for a buyer payment; identical to sending ETH directly.
    function deposit() external payable {
        _distribute(msg.value);
    }

    /// @notice Accepts a plain ETH transfer as a buyer payment.
    receive() external payable {
        _distribute(msg.value);
    }

    /// @dev Credits every active member's accruedBalance proportionally to their current
    ///      share of totalShares, and routes any integer-division remainder — or the
    ///      full amount, if there are currently no active members — to
    ///      protocolAccruedBalance, so funds are never lost or reverted away. This
    ///      function only mutates storage; it never sends value directly, so it cannot
    ///      be used to push funds to members within the same transaction (members must
    ///      call withdraw() themselves).
    /// @param amount Wei amount to split, i.e. msg.value of the triggering payment.
    function _distribute(uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();

        if (totalShares == 0) {
            protocolAccruedBalance += amount;
            emit PaymentDistributed(msg.sender, amount, amount);
            return;
        }

        uint256 distributed = 0;
        uint256 len = memberList.length;
        for (uint256 i = 0; i < len;) {
            address account = memberList[i];
            uint256 cut = (amount * members[account].shares) / totalShares;
            if (cut > 0) {
                members[account].accruedBalance += cut;
                distributed += cut;
            }
            unchecked {
                ++i;
            }
        }

        uint256 remainder = amount - distributed;
        if (remainder > 0) {
            protocolAccruedBalance += remainder;
        }

        emit PaymentDistributed(msg.sender, amount, remainder);
    }

    // ---------------------------------------------------------------------
    // Withdrawals (pull payment pattern)
    // ---------------------------------------------------------------------

    /// @notice Withdraws the caller's full accrued balance.
    /// @dev Balance is zeroed before the external call (checks-effects-interactions),
    ///      and nonReentrant guards against reentrant double withdrawal as defense in
    ///      depth. Calling this twice in a row only pays out once: the second call
    ///      reverts with NoAccruedBalance since accruedBalance is already 0.
    function withdraw() external nonReentrant {
        uint256 amount = members[msg.sender].accruedBalance;
        if (amount == 0) revert NoAccruedBalance();

        members[msg.sender].accruedBalance = 0;
        emit Withdrawal(msg.sender, amount);

        (bool ok,) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Withdraws the accumulated protocol balance to protocolAddress.
    /// @dev Restricted to DEFAULT_ADMIN_ROLE rather than protocolAddress itself, and
    ///      always pays out to the stored protocolAddress (never msg.sender), so the
    ///      destination can't be redirected by whoever happens to hold the admin role.
    function withdrawProtocolBalance() external nonReentrant onlyRole(DEFAULT_ADMIN_ROLE) {
        uint256 amount = protocolAccruedBalance;
        if (amount == 0) revert NoAccruedBalance();

        protocolAccruedBalance = 0;
        emit ProtocolWithdrawal(amount);

        (bool ok,) = payable(protocolAddress).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Updates the address that receives rounding remainders and future protocol withdrawals.
    /// @param newProtocolAddress New non-zero protocol address.
    function setProtocolAddress(address newProtocolAddress) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newProtocolAddress == address(0)) revert ZeroAddress();
        address old = protocolAddress;
        protocolAddress = newProtocolAddress;
        emit ProtocolAddressUpdated(old, newProtocolAddress);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Number of currently active members.
    function getMemberCount() external view returns (uint256) {
        return memberList.length;
    }

    /// @notice Addresses of all currently active members, in no particular order
    ///         (swap-and-pop removal reorders this array over time).
    function getAllMembers() external view returns (address[] memory) {
        return memberList;
    }

    /// @notice Returns a member's raw record.
    /// @param member Address to look up.
    /// @return shares Basis-point share (0 if never registered or removed).
    /// @return accruedBalance Withdrawable wei balance.
    /// @return isActive Whether the member currently participates in future splits.
    function getMember(address member) external view returns (uint256 shares, uint256 accruedBalance, bool isActive) {
        Member storage m = members[member];
        return (m.shares, m.accruedBalance, m.isActive);
    }

    /// @notice Returns a member's current share of payments, in basis points out of
    ///         TOTAL_SHARES_DENOMINATOR, computed against the current totalShares.
    /// @dev Equal to the raw `shares` field whenever totalShares == TOTAL_SHARES_DENOMINATOR
    ///      (the normal case, since removeMember redistributes departed shares to keep
    ///      totalShares fixed). Only diverges from the raw field when totalShares is
    ///      genuinely below the denominator — e.g. not all bps have been allocated yet,
    ///      or the last active member was just removed and totalShares dropped to 0.
    function getMemberSharePercentageBps(address member) external view returns (uint256) {
        if (totalShares == 0) return 0;
        return (members[member].shares * TOTAL_SHARES_DENOMINATOR) / totalShares;
    }
}
