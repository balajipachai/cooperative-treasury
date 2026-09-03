// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {CooperativeTreasury} from "../src/CooperativeTreasury.sol";

/// @dev Malicious withdrawer used to prove withdraw() cannot be reentered.
contract ReentrantWithdrawer {
    CooperativeTreasury public treasury;
    bool public attacked;

    constructor(CooperativeTreasury treasury_) {
        treasury = treasury_;
    }

    receive() external payable {
        if (!attacked) {
            attacked = true;
            treasury.withdraw();
        }
    }

    function attack() external {
        treasury.withdraw();
    }
}

contract CooperativeTreasuryTest is Test {
    CooperativeTreasury internal treasury;

    address internal admin = makeAddr("admin");
    address internal protocol = makeAddr("protocol");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");
    address internal buyer = makeAddr("buyer");
    address internal stranger = makeAddr("stranger");

    uint256 internal constant DENOM = 10_000;

    function setUp() public {
        address[] memory noMembers = new address[](0);
        uint256[] memory noShares = new uint256[](0);
        treasury = new CooperativeTreasury(admin, protocol, noMembers, noShares);
        vm.deal(buyer, 1000 ether);
    }

    function _addMember(address member, uint256 shares) internal {
        vm.prank(admin);
        treasury.addMember(member, shares);
    }

    function _removeMember(address member) internal {
        vm.prank(admin);
        treasury.removeMember(member);
    }

    function _pay(uint256 amount) internal {
        vm.prank(buyer);
        (bool ok,) = address(treasury).call{value: amount}("");
        require(ok, "payment failed");
    }

    // ---------------------------------------------------------------------
    // Criterion 1: shares read from an on-chain, updatable member table
    // ---------------------------------------------------------------------

    function test_SharesReadFromMemberMapping() public {
        _addMember(alice, 2500); // 25%
        _addMember(bob, 7500); // 75%

        _pay(100 ether);

        (, uint256 aliceBalance,) = treasury.getMember(alice);
        (, uint256 bobBalance,) = treasury.getMember(bob);
        assertEq(aliceBalance, 25 ether);
        assertEq(bobBalance, 75 ether);

        // Update shares on-chain, then split again — the new split must reflect the
        // updated value, proving it's read live from state, not baked into the logic.
        // Bob's decrease must be applied before Alice's increase: doing it the other way
        // round would transiently push totalShares to 12500 (2500 -> 5000 for Alice while
        // Bob still holds 7500), exceeding TOTAL_SHARES_DENOMINATOR and reverting.
        vm.prank(admin);
        treasury.updateMemberShares(bob, 5000); // 75% -> 50%
        vm.prank(admin);
        treasury.updateMemberShares(alice, 5000); // 25% -> 50%

        _pay(100 ether);

        (, aliceBalance,) = treasury.getMember(alice);
        (, bobBalance,) = treasury.getMember(bob);
        assertEq(aliceBalance, 25 ether + 50 ether);
        assertEq(bobBalance, 75 ether + 50 ether);
    }

    // ---------------------------------------------------------------------
    // Criterion 2: payouts reach only currently registered members
    // (also: the explicit "member joins and leaves mid-cycle" scenario)
    // ---------------------------------------------------------------------

    function test_MemberRemovedMidCycle_NoFutureShare_RemainingAbsorbProRata() public {
        _addMember(alice, 2500);
        _addMember(bob, 2500);
        _addMember(carol, 2500);
        _addMember(dave, 2500);

        _pay(400 ether);

        (, uint256 aliceAfter1,) = treasury.getMember(alice);
        (, uint256 bobAfter1,) = treasury.getMember(bob);
        (, uint256 carolAfter1,) = treasury.getMember(carol);
        (, uint256 daveAfter1,) = treasury.getMember(dave);
        assertEq(aliceAfter1, 100 ether);
        assertEq(bobAfter1, 100 ether);
        assertEq(carolAfter1, 100 ether);
        assertEq(daveAfter1, 100 ether);

        // Dave leaves mid-cycle. His 2500 bps is redistributed pro-rata to the
        // remaining members instead of shrinking the denominator, so totalShares stays
        // fixed at the full 10,000 bps (criterion 6).
        _removeMember(dave);
        assertEq(treasury.totalShares(), DENOM);

        (uint256 aliceShares,,) = treasury.getMember(alice);
        (uint256 bobShares,,) = treasury.getMember(bob);
        (uint256 carolShares,,) = treasury.getMember(carol);
        assertEq(
            aliceShares + bobShares + carolShares, DENOM, "redistributed shares must still sum to the fixed denominator"
        );
        // Alice/Bob/Carol held an equal 1/3 of the surviving pool before removal, so
        // each absorbs an equal share of Dave's departed 2500 bps (mod rounding).
        assertApproxEqAbs(aliceShares, 3333, 1);
        assertApproxEqAbs(bobShares, 3333, 1);
        assertApproxEqAbs(carolShares, 3333, 1);

        _pay(300 ether);

        // Dave's balance is frozen at what he earned before removal.
        (, uint256 daveAfter2, bool daveActive) = treasury.getMember(dave);
        assertEq(daveAfter2, daveAfter1, "removed member must not accrue from future splits");
        assertFalse(daveActive);

        (, uint256 aliceAfter2,) = treasury.getMember(alice);
        (, uint256 bobAfter2,) = treasury.getMember(bob);
        (, uint256 carolAfter2,) = treasury.getMember(carol);
        assertEq(aliceAfter2, aliceAfter1 + (300 ether * aliceShares) / DENOM);
        assertEq(bobAfter2, bobAfter1 + (300 ether * bobShares) / DENOM);
        assertEq(carolAfter2, carolAfter1 + (300 ether * carolShares) / DENOM);

        // Full accounting: every wei of payment #2 landed somewhere.
        uint256 totalIncrements = (aliceAfter2 - aliceAfter1) + (bobAfter2 - bobAfter1) + (carolAfter2 - carolAfter1);
        assertEq(totalIncrements + treasury.protocolAccruedBalance(), 300 ether);
    }

    function test_RemovedMemberCanStillWithdrawPreRemovalBalance() public {
        _addMember(alice, 10_000);
        _pay(10 ether);
        _removeMember(alice);

        uint256 before = alice.balance;
        vm.prank(alice);
        treasury.withdraw();
        assertEq(alice.balance, before + 10 ether);
    }

    // ---------------------------------------------------------------------
    // Criterion 3: member add/remove/update is admin-gated
    // ---------------------------------------------------------------------

    // NOTE: vm.expectPartialRevert is a Foundry cheatcode used to assert that the next
    // call reverts with a specific 4-byte error selector, ignoring any extra ABI-encoded
    // parameters or trailing data in the revert reason. We need it here (instead of
    // vm.expectRevert) because AccessControlUnauthorizedAccount(address, bytes32) carries
    // arguments, so an exact vm.expectRevert(selector) match would fail against the
    // longer encoded revert data.
    function test_RevertWhen_NonAdminAddsMember() public {
        vm.prank(stranger);
        vm.expectPartialRevert(IAccessControl.AccessControlUnauthorizedAccount.selector);
        treasury.addMember(alice, 1000);
    }

    function test_RevertWhen_NonAdminRemovesMember() public {
        _addMember(alice, 1000);
        vm.prank(stranger);
        vm.expectPartialRevert(IAccessControl.AccessControlUnauthorizedAccount.selector);
        treasury.removeMember(alice);
    }

    function test_RevertWhen_NonAdminUpdatesShares() public {
        _addMember(alice, 1000);
        vm.prank(stranger);
        vm.expectPartialRevert(IAccessControl.AccessControlUnauthorizedAccount.selector);
        treasury.updateMemberShares(alice, 2000);
    }

    function test_AdminCanAddAndRemoveMember() public {
        _addMember(alice, 1000);
        (uint256 shares,, bool isActive) = treasury.getMember(alice);
        assertEq(shares, 1000);
        assertTrue(isActive);

        _removeMember(alice);
        (,, isActive) = treasury.getMember(alice);
        assertFalse(isActive);
    }

    // ---------------------------------------------------------------------
    // Criterion 4: pull payment, not push
    // ---------------------------------------------------------------------

    function test_DistributeOnlyCreditsBalances_NoDirectTransfer() public {
        _addMember(alice, 5000);
        _addMember(bob, 5000);

        uint256 aliceBalanceBefore = alice.balance;
        uint256 bobBalanceBefore = bob.balance;

        _pay(10 ether);

        // Distribution must not move any ETH to members directly.
        assertEq(alice.balance, aliceBalanceBefore);
        assertEq(bob.balance, bobBalanceBefore);

        (, uint256 aliceAccrued,) = treasury.getMember(alice);
        assertEq(aliceAccrued, 5 ether);

        // Only an explicit withdraw() moves ETH to the member.
        vm.prank(alice);
        treasury.withdraw();
        assertEq(alice.balance, aliceBalanceBefore + 5 ether);
    }

    // ---------------------------------------------------------------------
    // Criterion 5: rounding remainder is tracked, never dropped
    // ---------------------------------------------------------------------

    function test_RemainderCreditedToProtocol() public {
        _addMember(alice, 3333);
        _addMember(bob, 3333);
        _addMember(carol, 3334);

        _pay(100); // 100 wei does not divide evenly by these shares

        (, uint256 aliceBalance,) = treasury.getMember(alice);
        (, uint256 bobBalance,) = treasury.getMember(bob);
        (, uint256 carolBalance,) = treasury.getMember(carol);
        uint256 remainder = treasury.protocolAccruedBalance();

        assertEq(aliceBalance + bobBalance + carolBalance + remainder, 100);
        assertGt(remainder, 0);
    }

    function testFuzz_DistributeNeverLosesWei(uint256 amount, uint16 sharesA, uint16 sharesB, uint16 sharesC) public {
        amount = bound(amount, 1, 1000 ether);
        sharesA = uint16(bound(sharesA, 1, 3333));
        sharesB = uint16(bound(sharesB, 1, 3333));
        sharesC = uint16(bound(sharesC, 1, 3333));

        _addMember(alice, sharesA);
        _addMember(bob, sharesB);
        _addMember(carol, sharesC);

        _pay(amount);

        (, uint256 aliceBalance,) = treasury.getMember(alice);
        (, uint256 bobBalance,) = treasury.getMember(bob);
        (, uint256 carolBalance,) = treasury.getMember(carol);
        uint256 remainder = treasury.protocolAccruedBalance();

        assertEq(aliceBalance + bobBalance + carolBalance + remainder, amount);
    }

    function test_DistributeWithZeroTotalShares_CreditsAllToProtocol() public {
        _pay(5 ether);
        assertEq(treasury.protocolAccruedBalance(), 5 ether);
    }

    // ---------------------------------------------------------------------
    // Criterion 6: shares always respect the fixed denominator
    // ---------------------------------------------------------------------

    function test_RevertWhen_AddMemberExceedsTotalSharesCap() public {
        _addMember(alice, DENOM);
        vm.prank(admin);
        vm.expectPartialRevert(CooperativeTreasury.TotalSharesExceeded.selector);
        treasury.addMember(bob, 1);
    }

    function test_AddMemberExactlyToCap_Succeeds() public {
        _addMember(alice, DENOM);
        assertEq(treasury.totalShares(), DENOM);
    }

    function test_RevertWhen_UpdateSharesExceedsCap() public {
        _addMember(alice, 5000);
        _addMember(bob, 5000);
        vm.prank(admin);
        vm.expectPartialRevert(CooperativeTreasury.TotalSharesExceeded.selector);
        treasury.updateMemberShares(alice, 5001);
    }

    function test_RemoveMember_KeepsTotalSharesFixedAtDenominator() public {
        _addMember(alice, 5000);
        _addMember(bob, 3000);
        _addMember(carol, 2000);
        assertEq(treasury.totalShares(), DENOM);

        _removeMember(bob);
        assertEq(
            treasury.totalShares(), DENOM, "removing a member must not shrink totalShares below the fixed denominator"
        );

        (uint256 aliceShares,,) = treasury.getMember(alice);
        (uint256 carolShares,,) = treasury.getMember(carol);
        assertEq(aliceShares + carolShares, DENOM);
    }

    function test_RemoveLastActiveMember_TotalSharesDropsToZero() public {
        _addMember(alice, DENOM);
        _removeMember(alice);
        // Nobody remains to absorb Alice's departed shares.
        assertEq(treasury.totalShares(), 0);
    }

    function test_RevertWhen_AddingDuplicateMember() public {
        _addMember(alice, 1000);
        vm.prank(admin);
        vm.expectPartialRevert(CooperativeTreasury.MemberAlreadyActive.selector);
        treasury.addMember(alice, 1000);
    }

    function test_RevertWhen_RemovingNonMember() public {
        vm.prank(admin);
        vm.expectPartialRevert(CooperativeTreasury.MemberNotActive.selector);
        treasury.removeMember(alice);
    }

    function test_RevertWhen_ZeroAddressMember() public {
        vm.prank(admin);
        vm.expectRevert(CooperativeTreasury.ZeroAddress.selector);
        treasury.addMember(address(0), 1000);
    }

    function test_ReAddingRemovedMember_PreservesUnwithdrawnBalance() public {
        _addMember(alice, 10_000);
        _pay(10 ether);
        _removeMember(alice);

        (, uint256 balanceAfterRemoval,) = treasury.getMember(alice);
        assertEq(balanceAfterRemoval, 10 ether);

        _addMember(alice, 5000);
        (, uint256 balanceAfterReAdd,) = treasury.getMember(alice);
        assertEq(balanceAfterReAdd, 10 ether, "re-adding must not wipe prior unwithdrawn balance");
    }

    // ---------------------------------------------------------------------
    // Criterion 7: no double withdrawal
    // ---------------------------------------------------------------------

    function test_RevertWhen_WithdrawTwiceInARow() public {
        _addMember(alice, 10_000);
        _pay(10 ether);

        vm.prank(alice);
        treasury.withdraw();

        vm.prank(alice);
        vm.expectRevert(CooperativeTreasury.NoAccruedBalance.selector);
        treasury.withdraw();
    }

    function test_RevertWhen_WithdrawWithNoBalance() public {
        vm.prank(alice);
        vm.expectRevert(CooperativeTreasury.NoAccruedBalance.selector);
        treasury.withdraw();
    }

    function test_RevertWhen_MaliciousReceiverReenters() public {
        ReentrantWithdrawer attacker = new ReentrantWithdrawer(treasury);
        _addMember(address(attacker), 10_000);
        _pay(10 ether);

        // The reentrant inner withdraw() call correctly reverts with
        // ReentrancyGuardReentrantCall, but it's reached via a low-level `.call` inside
        // the outer withdraw() — low-level calls swallow the callee's revert reason and
        // just return `false`, so the outer withdraw() sees that failure and reverts with
        // its own TransferFailed() instead. The whole outer transaction still reverts
        // either way, so the reentrancy guard did its job: nothing gets paid out twice.
        vm.expectRevert(CooperativeTreasury.TransferFailed.selector);
        attacker.attack();

        // Because the whole transaction reverted, state changes (including the
        // checks-effects zeroing of accruedBalance) were rolled back too.
        (, uint256 accruedBalance,) = treasury.getMember(address(attacker));
        assertEq(accruedBalance, 10 ether);
    }

    // ---------------------------------------------------------------------
    // Protocol address / protocol balance admin controls
    // ---------------------------------------------------------------------

    function test_ProtocolAddressWithdraw_OnlyDefaultAdmin() public {
        _pay(1 ether); // zero members -> full amount to protocol

        vm.prank(stranger);
        vm.expectPartialRevert(IAccessControl.AccessControlUnauthorizedAccount.selector);
        treasury.withdrawProtocolBalance();

        uint256 before = protocol.balance;
        vm.prank(admin);
        treasury.withdrawProtocolBalance();
        assertEq(protocol.balance, before + 1 ether);
    }

    function test_SetProtocolAddress_OnlyDefaultAdmin_RevertsOnZeroAddress() public {
        vm.prank(stranger);
        vm.expectPartialRevert(IAccessControl.AccessControlUnauthorizedAccount.selector);
        treasury.setProtocolAddress(bob);

        vm.prank(admin);
        vm.expectRevert(CooperativeTreasury.ZeroAddress.selector);
        treasury.setProtocolAddress(address(0));

        vm.prank(admin);
        treasury.setProtocolAddress(bob);
        assertEq(treasury.protocolAddress(), bob);
    }

    // ---------------------------------------------------------------------
    // View helpers
    // ---------------------------------------------------------------------

    function test_GetAllMembersAndViewHelpers() public {
        _addMember(alice, 2500);
        _addMember(bob, 7500);

        address[] memory all = treasury.getAllMembers();
        assertEq(all.length, 2);
        assertEq(treasury.getMemberCount(), 2);
        assertEq(treasury.getMemberSharePercentageBps(alice), 2500);
        assertEq(treasury.getMemberSharePercentageBps(bob), 7500);

        _removeMember(bob);
        // Bob's departed 7500 bps is redistributed entirely to Alice, the only
        // remaining member, so her raw `shares` field itself rises to the full
        // denominator (not just her effective percentage).
        (uint256 aliceShares,,) = treasury.getMember(alice);
        assertEq(aliceShares, DENOM);
        assertEq(treasury.getMemberSharePercentageBps(alice), DENOM);
        assertEq(treasury.getAllMembers().length, 1);
    }

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    function test_ConstructorRegistersInitialMembers() public {
        address[] memory initMembers = new address[](2);
        uint256[] memory initShares = new uint256[](2);
        initMembers[0] = alice;
        initMembers[1] = bob;
        initShares[0] = 6000;
        initShares[1] = 4000;

        CooperativeTreasury t = new CooperativeTreasury(admin, protocol, initMembers, initShares);
        assertEq(t.totalShares(), 10_000);
        (uint256 aliceShares,,) = t.getMember(alice);
        assertEq(aliceShares, 6000);
    }

    function test_RevertWhen_ConstructorArrayLengthMismatch() public {
        address[] memory initMembers = new address[](2);
        uint256[] memory initShares = new uint256[](1);
        initMembers[0] = alice;
        initMembers[1] = bob;
        initShares[0] = 10_000;

        vm.expectRevert(CooperativeTreasury.ArrayLengthMismatch.selector);
        new CooperativeTreasury(admin, protocol, initMembers, initShares);
    }
}
