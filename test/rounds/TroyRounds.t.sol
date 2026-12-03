// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {TroyRounds} from "../../src/rounds/TroyRounds.sol";
import {ITroyFeed} from "../../src/rounds/ITroyFeed.sol";

/// Latest-print-only feed, same shape as PoseidonFeed.ticks.
contract MockFeed is ITroyFeed {
    struct T {
        uint64 mark;
        uint40 at;
    }

    mapping(uint32 => T) public t;
    bool public broken;

    function set(uint32 asset, uint64 mark, uint40 at) external {
        t[asset] = T(mark, at);
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function ticks(uint32 asset) external view returns (uint64, uint64, uint64, uint64, uint40) {
        require(!broken, "feed down");
        T memory x = t[asset];
        return (x.mark, x.mark, 0, 0, x.at);
    }
}

/// Tries to claim twice by re-entering from its receive hook.
contract Reenterer {
    TroyRounds immutable rounds;
    uint256[] ids;
    bool public swallow; // catch the inner revert so the outer transfer succeeds
    uint256 public reentries;
    bool public innerFailed;

    constructor(TroyRounds r) {
        rounds = r;
    }

    function stake(uint256 id, bool up) external payable {
        rounds.stake{value: msg.value}(id, up, address(0));
    }

    function attack(uint256 id, bool swallow_) external {
        delete ids;
        ids.push(id);
        swallow = swallow_;
        rounds.claim(ids);
    }

    receive() external payable {
        if (reentries++ > 0) return;
        if (swallow) {
            try rounds.claim(ids) {}
            catch {
                innerFailed = true;
            }
        } else {
            rounds.claim(ids);
        }
    }
}

contract TroyRoundsTest is Test {
    uint32 constant HYPE = 159;
    uint32 constant NVDA = 110002;
    uint32 constant P = 300;
    uint32 constant LAG = 60;
    uint32 constant CUT = 60;
    uint256 constant T0 = 1_800_000_000; // multiple of 300

    MockFeed feed;
    TroyRounds rounds;
    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address ref = makeAddr("ref");
    uint256 m; // HYPE 5m

    function setUp() public {
        vm.warp(T0 + 10);
        feed = new MockFeed();
        rounds = new TroyRounds(feed, owner, treasury, LAG, CUT);
        vm.prank(owner);
        m = rounds.addMarket(HYPE, P, 0.01 ether, 100 ether, 1000 ether);
        vm.deal(alice, 1000 ether);
        vm.deal(bob, 1000 ether);
        vm.deal(carol, 1000 ether);
    }

    // ------------------------------------------------------------- helpers

    function _open() internal view returns (uint256 id) {
        (id,,,) = rounds.currentRounds(m);
    }

    function _lockTime(uint256 id) internal pure returns (uint256) {
        return uint64(id);
    }

    function _stake(address u, uint256 id, bool up, uint256 amt) internal {
        vm.prank(u);
        rounds.stake{value: amt}(id, up, address(0));
    }

    function _stakeRef(address u, uint256 id, bool up, uint256 amt, address r) internal {
        vm.prank(u);
        rounds.stake{value: amt}(id, up, r);
    }

    /// Warp to boundary + dt, push a print stamped now, advance the market.
    function _boundary(uint256 b, uint256 dt, uint64 px) internal {
        vm.warp(b + dt);
        feed.set(HYPE, px, uint40(block.timestamp));
        rounds.advance(m);
    }

    /// Lock at `lockPx`, close at `closePx`.
    function _run(uint256 id, uint64 lockPx, uint64 closePx) internal {
        uint256 l = _lockTime(id);
        _boundary(l, 5, lockPx);
        _boundary(l + P, 7, closePx);
    }

    function _claim(address u, uint256 id) internal returns (uint256 got) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint256 b0 = u.balance;
        vm.prank(u);
        rounds.claim(ids);
        got = u.balance - b0;
    }

    function _one(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _status(uint256 id) internal view returns (TroyRounds.Status s) {
        (,,,,, s) = rounds.roundInfo(id);
    }

    // ------------------------------------------------------------ happy path

    function test_HappyPathUp() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 2 ether);
        _stake(carol, id, true, 1 ether);

        (uint256 upX, uint256 downX) = rounds.multipliers(id);
        assertEq(upX, 1.94e18); // (4 - 0.12) / 2
        assertEq(downX, 1.94e18); // (4 - 0.12) / 2

        _run(id, 100e8, 110e8);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Up));
        assertEq(rounds.rakeAccrued(), 0.12 ether);

        assertEq(_claim(alice, id), 1.94 ether);
        assertEq(_claim(carol, id), 1.94 ether);
        vm.expectRevert(TroyRounds.NothingToClaim.selector);
        _claim(bob, id);
        vm.expectRevert(TroyRounds.NothingToClaim.selector); // no double claim
        _claim(alice, id);

        rounds.withdrawRake();
        assertEq(treasury.balance, 0.12 ether);
        assertEq(address(rounds).balance, 0);
    }

    function test_DownWins() public {
        uint256 id = _open();
        _stake(alice, id, true, 3 ether);
        _stake(bob, id, false, 1 ether);
        _run(id, 100e8, 99e8);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Down));
        assertEq(_claim(bob, id), 3.88 ether);
        vm.expectRevert(TroyRounds.NothingToClaim.selector);
        _claim(alice, id);
    }

    /// One advance settles round N and locks round N+1 with the same print.
    function test_AdvanceSettlesAndLocks() public {
        uint256 id1 = _open();
        _stake(alice, id1, true, 1 ether);
        _stake(bob, id1, false, 1 ether);
        _boundary(_lockTime(id1), 3, 100e8);

        uint256 id2 = _open();
        assertEq(_lockTime(id2), _lockTime(id1) + P);
        _stake(alice, id2, false, 1 ether);
        _stake(bob, id2, true, 1 ether);

        _boundary(_lockTime(id2), 4, 105e8); // settles id1 (Up), locks id2 at 105
        assertEq(uint8(_status(id1)), uint8(TroyRounds.Status.Up));
        (,,, TroyRounds.Print memory lp,,) = rounds.roundInfo(id2);
        assertEq(lp.price, 105e8);
        assertEq(lp.state, 1);

        _boundary(_lockTime(id2) + P, 4, 104e8);
        assertEq(uint8(_status(id2)), uint8(TroyRounds.Status.Down));
        assertEq(_claim(alice, id1) + _claim(alice, id2), 2 * 1.94 ether);
    }

    function test_LockAndSettleEntryPoints() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 1 ether);
        uint256 l = _lockTime(id);

        vm.warp(l + 2);
        vm.expectRevert(TroyRounds.NotYet.selector); // feed has not printed past the lock yet
        rounds.lock(id);
        feed.set(HYPE, 50e8, uint40(block.timestamp));
        rounds.lock(id);
        vm.expectRevert(TroyRounds.AlreadyRecorded.selector);
        rounds.lock(id);

        vm.warp(l + P - 1);
        vm.expectRevert(TroyRounds.NotYet.selector);
        rounds.settle(id);
        vm.warp(l + P + 20);
        feed.set(HYPE, 49e8, uint40(block.timestamp));
        rounds.settle(id);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Down));
    }

    /// Nobody locked in time: settle() records the lock as void and refunds.
    function test_SettleVoidsMissedLock() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 1 ether);
        uint256 l = _lockTime(id);
        vm.warp(l + P + 10);
        feed.set(HYPE, 50e8, uint40(block.timestamp));
        rounds.settle(id);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Refund));
        assertEq(_claim(alice, id), 1 ether);
        assertEq(_claim(bob, id), 1 ether);
        assertEq(rounds.rakeAccrued(), 0);
    }

    // ---------------------------------------------------------------- refunds

    function test_TieRefunds() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 2 ether);
        _run(id, 100e8, 100e8);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Refund));
        assertEq(_claim(alice, id), 1 ether);
        assertEq(_claim(bob, id), 2 ether);
        assertEq(rounds.rakeAccrued(), 0);
    }

    function test_OneSidedRefunds() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(carol, id, true, 2 ether);
        _run(id, 100e8, 150e8);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Refund));
        assertEq(_claim(alice, id), 1 ether);
        assertEq(_claim(carol, id), 2 ether);
        assertEq(rounds.rakeAccrued(), 0);
    }

    /// Feed did not print past the lock within maxLag: the lock is void.
    function test_StaleLockRefunds() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 1 ether);
        uint256 l = _lockTime(id);
        feed.set(HYPE, 100e8, uint40(l - 30)); // last print before the lock, then silence
        vm.warp(l + LAG);
        vm.expectRevert(TroyRounds.NotYet.selector); // still inside the window
        rounds.advance(m);
        vm.warp(l + LAG + 1);
        rounds.advance(m);
        (,,, TroyRounds.Print memory lp,,) = rounds.roundInfo(id);
        assertEq(lp.state, 2);
        _boundary(l + P, 5, 120e8);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Refund));
        assertEq(_claim(alice, id), 1 ether);
    }

    /// A print exists but is older than the boundary + maxLag window when recorded late.
    function test_LateRecordedPrintRefunds() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 1 ether);
        uint256 l = _lockTime(id);
        vm.warp(l + LAG + 5);
        feed.set(HYPE, 100e8, uint40(block.timestamp)); // print at l+65: outside the window
        rounds.advance(m);
        (,,, TroyRounds.Print memory lp,,) = rounds.roundInfo(id);
        assertEq(lp.state, 2);
    }

    /// Print exactly at lock + maxLag is accepted; the print's own time counts, not block time.
    function test_PrintAtEdgeAcceptedEvenIfRecordedLater() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 1 ether);
        uint256 l = _lockTime(id);
        feed.set(HYPE, 100e8, uint40(l + LAG));
        vm.warp(l + LAG + 25); // keeper is late but no newer print landed
        rounds.advance(m);
        (,,, TroyRounds.Print memory lp,,) = rounds.roundInfo(id);
        assertEq(lp.state, 1);
        assertEq(lp.at, l + LAG);
    }

    function test_StaleSettleRefunds() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 1 ether);
        uint256 l = _lockTime(id);
        _boundary(l, 5, 100e8);
        vm.warp(l + P + LAG + 1); // no print since the lock
        rounds.advance(m);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Refund));
        assertEq(_claim(bob, id), 1 ether);
    }

    function test_BrokenFeedVoidsAfterWindow() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 1 ether);
        uint256 l = _lockTime(id);
        _boundary(l, 5, 100e8);
        feed.setBroken(true);
        vm.warp(l + P + 10);
        vm.expectRevert(TroyRounds.NotYet.selector);
        rounds.advance(m);
        vm.warp(l + P + LAG + 1);
        rounds.advance(m);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Refund));
    }

    /// Keeper down for many periods: advance voids the previous boundary too, so no round hangs.
    function test_KeeperOutageNothingHangs() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        _stake(bob, id, false, 1 ether);
        uint256 l = _lockTime(id);
        _boundary(l + 3 * P, 5, 100e8); // lock (l) and close (l+P) never recorded via advance
        // l+2P was voided by the catch-up; l and l+P still unrecorded -> settle() voids them
        rounds.settle(id);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Refund));
        assertEq(_claim(alice, id), 1 ether);
    }

    // --------------------------------------------------------------- entries

    function test_EntryCutoff() public {
        uint256 id = _open();
        uint256 l = _lockTime(id);
        vm.warp(l - CUT);
        _stake(alice, id, true, 1 ether); // last second is fine
        vm.warp(l - CUT + 1);
        vm.prank(bob);
        vm.expectRevert(TroyRounds.EntriesClosed.selector);
        rounds.stake{value: 1 ether}(id, false, address(0));

        // the next round is open now
        uint256 next = _open();
        assertEq(_lockTime(next), l + P);
        _stake(bob, next, false, 1 ether);

        // the round after it is not open yet
        vm.prank(bob);
        vm.expectRevert(TroyRounds.RoundNotOpen.selector);
        rounds.stake{value: 1 ether}(next + P, false, address(0));

        // misaligned round id
        vm.prank(bob);
        vm.expectRevert(TroyRounds.BadRound.selector);
        rounds.stake{value: 1 ether}(next + 1, false, address(0));
    }

    function test_Caps() public {
        uint256 id = _open();
        vm.prank(alice);
        vm.expectRevert(TroyRounds.StakeTooSmall.selector);
        rounds.stake{value: 0.001 ether}(id, true, address(0));

        _stake(alice, id, true, 60 ether);
        vm.prank(alice);
        vm.expectRevert(TroyRounds.WalletCap.selector);
        rounds.stake{value: 41 ether}(id, false, address(0)); // both sides count

        vm.prank(owner);
        rounds.setCaps(m, 0.01 ether, 100 ether, 150 ether);
        _stake(bob, id, true, 90 ether);
        vm.prank(carol);
        vm.expectRevert(TroyRounds.SideCap.selector);
        rounds.stake{value: 1 ether}(id, true, address(0));
        _stake(carol, id, false, 100 ether); // the other side still has room

        vm.prank(alice);
        vm.expectRevert(TroyRounds.UnknownMarket.selector);
        rounds.stake{value: 1 ether}((uint256(7) << 64) | _lockTime(id), true, address(0));
    }

    function test_DirectTransferRejected() public {
        vm.prank(alice);
        (bool ok,) = address(rounds).call{value: 1 ether}("");
        assertFalse(ok);
    }

    // ----------------------------------------------------------------- pause

    function test_PauseRefundsUnlockedKeepsLocked() public {
        uint256 live = _open();
        _stake(alice, live, true, 1 ether);
        _stake(bob, live, false, 1 ether);
        _boundary(_lockTime(live), 5, 100e8); // live is locked now

        uint256 open = _open();
        _stake(alice, open, true, 2 ether);
        _stake(bob, open, false, 2 ether);

        vm.prank(owner);
        rounds.setPaused(m, true);

        vm.prank(carol);
        vm.expectRevert(TroyRounds.MarketIsPaused.selector);
        rounds.stake{value: 1 ether}(open, true, address(0));

        // the open round refunds at once, while paused
        assertEq(uint8(_status(open)), uint8(TroyRounds.Status.Refund));
        assertEq(_claim(alice, open), 2 ether);

        // the locked round still settles from the oracle and pays while paused
        _boundary(_lockTime(live) + P, 5, 90e8);
        assertEq(uint8(_status(live)), uint8(TroyRounds.Status.Down));
        assertEq(_claim(bob, live), 1.94 ether);
        assertEq(_claim(bob, open), 2 ether);

        vm.prank(owner);
        rounds.setPaused(m, false);
        _stake(carol, _open(), true, 1 ether);
    }

    /// Paused during the entry cutoff: the round in cutoff and the open round both refund.
    function test_PauseInCutoffVoidsBoth() public {
        uint256 a = _open();
        _stake(alice, a, true, 1 ether);
        _stake(bob, a, false, 1 ether);
        vm.warp(_lockTime(a) - 10);
        uint256 b = _open();
        _stake(alice, b, true, 1 ether);
        vm.prank(owner);
        rounds.setPaused(m, true);
        assertEq(uint8(_status(a)), uint8(TroyRounds.Status.Refund));
        assertEq(uint8(_status(b)), uint8(TroyRounds.Status.Refund));
        // a later print can no longer change it
        _boundary(_lockTime(a), 5, 100e8);
        _boundary(_lockTime(a) + P, 5, 110e8);
        assertEq(uint8(_status(a)), uint8(TroyRounds.Status.Refund));
        assertEq(_claim(alice, a) + _claim(alice, b), 2 ether);
    }

    function test_StakeIntoVoidedRoundAfterQuickUnpause() public {
        uint256 id = _open();
        vm.startPrank(owner);
        rounds.setPaused(m, true);
        rounds.setPaused(m, false);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(TroyRounds.RoundNotOpen.selector);
        rounds.stake{value: 1 ether}(id, true, address(0));
    }

    // ------------------------------------------------------------ rake math

    /// The rake never exceeds the losing pool: winners always get their stake back.
    function test_RakeCappedAtLosingPool() public {
        uint256 id = _open();
        _stake(alice, id, true, 100 ether);
        _stake(bob, id, false, 1 ether);
        _run(id, 100e8, 101e8);
        assertEq(rounds.rakeAccrued(), 1 ether); // 3% of 101 = 3.03 > 1
        assertEq(_claim(alice, id), 100 ether);
    }

    function test_RakeSnapshotPerRound() public {
        uint256 id = _open();
        _stake(alice, id, true, 1 ether);
        vm.prank(owner);
        rounds.setRake(500, 0);
        _stake(bob, id, false, 1 ether);
        _run(id, 100e8, 101e8);
        assertEq(rounds.rakeAccrued(), 0.06 ether); // 3% kept

        uint256 id2 = _open();
        _stake(alice, id2, true, 1 ether);
        _stake(bob, id2, false, 1 ether);
        _run(id2, 101e8, 102e8);
        assertEq(rounds.rakeAccrued(), 0.06 ether + 0.1 ether); // 5% on the new round
    }

    function test_AdminBounds() public {
        vm.startPrank(owner);
        vm.expectRevert(TroyRounds.BadParams.selector);
        rounds.setRake(501, 2000);
        vm.expectRevert(TroyRounds.BadParams.selector);
        rounds.setRake(300, 5001);
        vm.expectRevert(TroyRounds.BadParams.selector);
        rounds.addMarket(HYPE, 100, 0, 1, 1); // shorter than 2 * maxLag
        vm.expectRevert(TroyRounds.BadParams.selector);
        rounds.setCaps(m, 0, 10 ether, 5 ether); // wallet cap above side cap
        vm.expectRevert(TroyRounds.ZeroAddress.selector);
        rounds.setTreasury(address(0));
        vm.expectRevert(TroyRounds.NoRenounce.selector);
        rounds.renounceOwnership();
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        rounds.setPaused(m, true);
    }

    function test_TwoStepOwnership() public {
        vm.prank(owner);
        rounds.transferOwnership(alice);
        assertEq(rounds.owner(), owner);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob));
        rounds.acceptOwnership();
        vm.prank(alice);
        rounds.acceptOwnership();
        assertEq(rounds.owner(), alice);
    }

    // -------------------------------------------------------------- referral

    function test_ReferralShare() public {
        uint256 id = _open();
        _stakeRef(alice, id, true, 1 ether, ref);
        _stakeRef(bob, id, false, 3 ether, address(0));
        _stakeRef(carol, id, false, 1 ether, carol); // self-referral is ignored
        _run(id, 100e8, 101e8);
        // total 5, rake 0.15, ref brought 1/5 of the pool -> 20% of 0.03 = 0.006
        assertEq(rounds.rakeAccrued(), 0.15 ether - 0.006 ether);
        assertEq(rounds.referralClaimable(ref, _one(id)), 0.006 ether);
        assertEq(rounds.referralClaimable(carol, _one(id)), 0);
        vm.prank(ref);
        rounds.claimReferral(_one(id));
        assertEq(ref.balance, 0.006 ether);
        vm.prank(ref);
        vm.expectRevert(TroyRounds.NothingToClaim.selector);
        rounds.claimReferral(_one(id));

        assertEq(_claim(alice, id), 4.85 ether);
        rounds.withdrawRake();
        assertEq(address(rounds).balance, 0);
    }

    function test_ReferralNothingOnRefund() public {
        uint256 id = _open();
        _stakeRef(alice, id, true, 1 ether, ref);
        _run(id, 100e8, 101e8); // one-sided
        vm.prank(ref);
        vm.expectRevert(TroyRounds.NothingToClaim.selector);
        rounds.claimReferral(_one(id));
        assertEq(rounds.referralClaimable(ref, _one(id)), 0);
    }

    function test_ReferralPendingRoundSkipped() public {
        uint256 id = _open();
        _stakeRef(alice, id, true, 1 ether, ref);
        _stake(bob, id, false, 1 ether);
        vm.prank(ref);
        vm.expectRevert(TroyRounds.NothingToClaim.selector);
        rounds.claimReferral(_one(id));
        assertEq(rounds.referredBy(id, ref), 1 ether); // kept for later
    }

    // ----------------------------------------------------------- reentrancy

    function test_ReentrantClaimBlocked() public {
        Reenterer evil = new Reenterer(rounds);
        vm.deal(address(evil), 0);
        uint256 id = _open();
        evil.stake{value: 1 ether}(id, true);
        _stake(bob, id, false, 1 ether);
        _run(id, 100e8, 101e8);

        // inner claim reverts -> the outer transfer fails -> whole claim reverts
        vm.expectRevert(TroyRounds.TransferFailed.selector);
        evil.attack(id, false);

        // swallowing the inner revert: paid exactly once
        evil.attack(id, true);
        assertTrue(evil.innerFailed());
        assertEq(address(evil).balance, 1.94 ether);
        assertEq(address(rounds).balance, 0.06 ether); // only the rake is left
    }

    // ------------------------------------------------------------------ views

    function test_Views() public {
        uint256 id = _open();
        (uint256 openId, uint256 liveId, uint256 closingId, uint256 deadline) = rounds.currentRounds(m);
        assertEq(openId, id);
        assertEq(_lockTime(liveId), T0);
        assertEq(_lockTime(closingId), T0 - P);
        assertEq(deadline, _lockTime(id) - CUT);
        assertEq(rounds.idOf(m, _lockTime(id)), id);

        _stake(alice, id, true, 1 ether);
        assertEq(rounds.quote(id, false, 1 ether), 1.94 ether);
        _stake(bob, id, false, 1 ether);
        _run(id, 100e8, 101e8);
        (TroyRounds.Position memory pos, uint256 c, bool refund) = rounds.positionOf(id, alice);
        assertEq(pos.up, 1 ether);
        assertEq(c, 1.94 ether);
        assertFalse(refund);
        assertEq(rounds.claimable(alice, _one(id)), 1.94 ether);
        assertEq(rounds.marketCount(), 1);
        assertEq(rounds.marketInfo(m).asset, HYPE);
    }

    /// An empty round still reports its outcome through roundInfo.
    function test_EmptyRoundOutcomeView() public {
        uint256 id = _open();
        _run(id, 100e8, 101e8);
        assertEq(uint8(_status(id)), uint8(TroyRounds.Status.Refund));
    }

    function test_AdvanceManySkipsNotReady() public {
        vm.prank(owner);
        uint256 m2 = rounds.addMarket(NVDA, P, 0.01 ether, 100 ether, 1000 ether);
        uint256[] memory ms = new uint256[](2);
        ms[0] = m;
        ms[1] = m2;
        vm.warp(T0 + P + 5);
        feed.set(HYPE, 100e8, uint40(block.timestamp)); // NVDA has no print past the boundary yet
        feed.set(NVDA, 1e8, uint40(T0 + P - 3));
        uint256 done = rounds.advanceMany(ms);
        // HYPE: T0 (void, missed) + T0+P recorded; NVDA: T0 voided by catch-up, T0+P not yet
        assertEq(done, 1);
        assertEq(rounds.boundaryPrint(m, T0 + P).state, 1);
        assertEq(rounds.boundaryPrint(m2, T0 + P).state, 0);
        assertEq(rounds.boundaryPrint(m2, T0).state, 2);
    }

    // ------------------------------------------------------------------- gas

    function test_Gas() public {
        uint256 id = _open();
        uint256 g = gasleft();
        _stakeRef(alice, id, true, 1 ether, ref);
        console.log("stake (first in round, with referrer)", g - gasleft());
        g = gasleft();
        _stake(bob, id, false, 1 ether);
        console.log("stake (new position)", g - gasleft());
        g = gasleft();
        _stake(bob, id, false, 1 ether);
        console.log("stake (top-up)", g - gasleft());

        uint256 l = _lockTime(id);
        vm.warp(l + 5);
        feed.set(HYPE, 100e8, uint40(block.timestamp));
        g = gasleft();
        rounds.lock(id);
        console.log("lock", g - gasleft());

        vm.warp(l + P + 5);
        feed.set(HYPE, 101e8, uint40(block.timestamp));
        g = gasleft();
        rounds.advance(m);
        console.log("advance (settle N + lock N+1)", g - gasleft());

        g = gasleft();
        _claim(alice, id);
        console.log("claim (1 round)", g - gasleft());
    }

    // ------------------------------------------------------------------ fuzz

    /// Sum of payouts + referral + rake == total pool; dust bounded by the number of payees.
    function testFuzz_PoolMath(uint256 seed, uint8 n, uint64 lockPx, uint64 closePx, uint16 rakeBps, uint16 refBps)
        public
    {
        n = uint8(bound(n, 1, 12));
        lockPx = uint64(bound(lockPx, 1, type(uint64).max));
        closePx = uint64(bound(closePx, 1, type(uint64).max));
        rakeBps = uint16(bound(rakeBps, 0, 500));
        refBps = uint16(bound(refBps, 0, 5000));
        vm.prank(owner);
        rounds.setRake(rakeBps, refBps);

        uint256 id = _open();
        address[] memory users = new address[](n);
        address[3] memory refs = [makeAddr("r1"), makeAddr("r2"), address(0)];
        uint256 total;
        for (uint256 i; i < n; ++i) {
            users[i] = address(uint160(0x10000 + i));
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 amt = bound(r, 0.01 ether, 80 ether);
            vm.deal(users[i], amt);
            vm.prank(users[i]);
            rounds.stake{value: amt}(id, r & 1 == 0, refs[(r >> 8) % 3]);
            total += amt;
        }
        _run(id, lockPx, closePx);
        assertEq(address(rounds).balance, total);

        uint256 paid;
        for (uint256 i; i < n; ++i) {
            if (rounds.claimable(users[i], _one(id)) == 0) continue;
            uint256 b0 = users[i].balance;
            vm.prank(users[i]);
            rounds.claim(_one(id));
            paid += users[i].balance - b0;
        }
        for (uint256 k; k < 2; ++k) {
            if (rounds.referralClaimable(refs[k], _one(id)) == 0) continue;
            uint256 b0 = refs[k].balance;
            vm.prank(refs[k]);
            rounds.claimReferral(_one(id));
            paid += refs[k].balance - b0;
        }
        uint256 rake = rounds.rakeAccrued();
        if (rake > 0) rounds.withdrawRake();
        paid += rake;

        TroyRounds.Status s = _status(id);
        uint256 dust = address(rounds).balance;
        assertEq(paid + dust, total, "conservation");
        if (s == TroyRounds.Status.Refund) assertEq(dust, 0, "refunds exact");
        assertLe(dust, n + 2, "dust bound");
    }
}
