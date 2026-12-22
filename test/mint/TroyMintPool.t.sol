// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

import {TroyMintHook, IMintToken} from "../../src/mint/TroyMintHook.sol";
import {TroyMintToken} from "../../src/mint/TroyMintToken.sol";
import {TroyMintPool, MintPoolTerms} from "../../src/mint/TroyMintPool.sol";
import {MintKit} from "./MintKit.sol";

/// eNVDA / USDC at $150, liquidity from anyone through a TroyMintPool.
contract TroyMintPoolTest is MintKit {
    TroyMintToken env;
    TroyMintPool lp;

    address builder = makeAddr("builder");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address trader = makeAddr("trader");

    function setUp() public {
        _engine();
        _allow(builder);
        vm.prank(builder);
        (PoolKey memory k, address t, address p) = hook.createPoolMarket(_listing("eNVDA"), _terms());
        (key, env, lp) = (k, TroyMintToken(t), TroyMintPool(p));

        for (uint256 i; i < 3; i++) {
            address u = [alice, bob, trader][i];
            usdc.mint(u, 10_000_000e6);
            vm.startPrank(u);
            usdc.approve(address(lp), type(uint256).max);
            usdc.approve(address(swapRouter), type(uint256).max);
            usdc.approve(address(donator), type(uint256).max);
            env.approve(address(swapRouter), type(uint256).max);
            vm.stopPrank();
        }
    }

    /// The delay passes with the mark unchanged (the mock feed is pushed again).
    function _wait() internal {
        _wait(DELAY);
    }

    function _mark(uint64 p) internal {
        feed.set(NVDA, p);
    }

    function _deposit(address who, uint256 amount) internal returns (uint256 shares) {
        vm.prank(who);
        lp.requestDeposit(amount);
        _wait();
        shares = lp.claimDeposit(who);
    }

    function _withdraw(address who, uint256 shares) internal returns (uint256 amount) {
        vm.prank(who);
        lp.requestWithdraw(shares);
        _wait();
        amount = lp.claimWithdraw(who);
    }

    function _trade(bool buy, uint256 amount) internal {
        _swapAs(trader, key, address(env), buy, true, amount);
    }

    /// external so a test can catch a refused swap
    function swapAs(address who, bool buy, bool exactIn, uint256 amount) external {
        _swapAs(who, key, address(env), buy, exactIn, amount);
    }

    function _value(address who) internal view returns (uint256) {
        return lp.previewWithdrawFor(lp.balanceOf(who));
    }

    // ------------------------------------------------------------ the basics

    function test_anyone_deposits_and_gets_proportional_shares() public {
        vm.prank(alice);
        lp.requestDeposit(100_000e6);
        vm.prank(bob);
        lp.requestDeposit(50_000e6);
        assertEq(lp.float(), 0); // escrowed, not in the float yet
        _wait();
        uint256 sa = lp.claimDeposit(alice);
        uint256 sb = lp.claimDeposit(bob);
        // bob enters second, so he also pays into alice's entry fee: within the fee of 2:1
        assertApproxEqRel(sa, sb * 2, 0.0021e18);
        assertEq(lp.float(), 150_000e6);
        assertEq(_claims(address(lp)), 150_000e6);
        assertEq(lp.surplus(), 0);
        assertEq(lp.decimals(), 12);
        assertEq(lp.balanceOf(alice), sa);
    }

    function test_claim_waits_for_the_delay_and_anyone_can_send_it() public {
        vm.prank(alice);
        lp.requestDeposit(10_000e6);
        vm.expectRevert(TroyMintPool.NotReady.selector);
        lp.claimDeposit(alice);
        vm.warp(block.timestamp + DELAY - 1);
        _mark(150e8);
        vm.expectRevert(TroyMintPool.NotReady.selector);
        lp.claimDeposit(alice);
        vm.warp(block.timestamp + 1);
        vm.prank(bob); // a stranger sends the claim; alice gets the shares
        uint256 s = lp.claimDeposit(alice);
        assertEq(lp.balanceOf(alice), s);
        assertEq(lp.balanceOf(bob), 0);
        vm.expectRevert(TroyMintPool.NothingRequested.selector);
        lp.claimDeposit(alice);

        vm.prank(alice);
        lp.requestWithdraw(s);
        assertEq(lp.balanceOf(alice), 0);
        assertEq(lp.balanceOf(address(lp)), s); // escrowed
        vm.expectRevert(TroyMintPool.NotReady.selector);
        lp.claimWithdraw(alice);
        _wait();
        uint256 before = usdc.balanceOf(alice);
        vm.prank(bob);
        uint256 out = lp.claimWithdraw(alice);
        assertEq(usdc.balanceOf(alice) - before, out);
        assertEq(usdc.balanceOf(bob), 10_000_000e6);
        assertEq(lp.totalSupply(), 0);
        vm.expectRevert(TroyMintPool.NothingRequested.selector);
        lp.claimWithdraw(alice);
    }

    function test_fees_stay_with_the_depositors_who_remain() public {
        uint256 sa = _deposit(alice, 100_000e6);
        uint256 aliceBefore = lp.previewWithdrawFor(sa);
        uint256 sb = _deposit(bob, 100_000e6);
        uint256 out = _withdraw(bob, sb);
        // bob pays 0.2% in (half of it comes back to him as a holder) and 0.2% out
        assertLt(out, 100_000e6 - 290e6);
        assertGt(out, 100_000e6 - 310e6);
        // and alice holds everything bob left behind
        assertApproxEqAbs(lp.previewWithdrawFor(sa) - aliceBefore, 100_000e6 - out, 1e6);
        assertEq(lp.float(), 200_000e6 - out);
    }

    /// A deposit is priced at the request and at the claim and gets the smaller share count.
    function test_deposit_gets_the_smaller_share_count_of_two_marks() public {
        _deposit(alice, 100_000e6);
        _trade(true, 50_000e6);

        // share price rises between request and claim: the claim price counts
        vm.prank(bob);
        uint256 maxShares = lp.requestDeposit(10_000e6);
        vm.warp(block.timestamp + DELAY);
        _mark(147e8);
        uint256 atClaim = uint256(10_000e6 - 20e6) * (lp.totalSupply() + 1e6) / (uint256(lp.nav()) + 1);
        uint256 got = lp.claimDeposit(bob);
        assertEq(got, atClaim);
        assertLt(got, maxShares);

        // share price slips within the tolerance between request and claim: the request price counts
        vm.prank(bob);
        maxShares = lp.requestDeposit(10_000e6);
        vm.warp(block.timestamp + DELAY);
        _mark(147.5e8);
        atClaim = uint256(10_000e6 - 20e6) * (lp.totalSupply() + 1e6) / (uint256(lp.nav()) + 1);
        assertGt(atClaim, maxShares);
        assertEq(lp.claimDeposit(bob), maxShares);
    }

    /// A withdrawal is priced at the request and at the claim and is paid the smaller amount.
    function test_withdrawal_is_paid_the_smaller_value_of_two_marks() public {
        uint256 sa = _deposit(alice, 100_000e6);
        uint256 sb = _deposit(bob, 100_000e6);
        _trade(true, 50_000e6);

        // pool gains after the request: alice is paid her request-time value, the rest stays
        vm.prank(alice);
        uint256 cap = lp.requestWithdraw(sa);
        vm.warp(block.timestamp + DELAY);
        _mark(135e8);
        assertGt(lp.previewWithdrawFor(sa), cap);
        uint256 out = lp.claimWithdraw(alice);
        assertEq(out, cap - (cap * FEE + 9_999) / 10_000);

        // pool loses after the request: bob is paid the lower claim-time value
        vm.prank(bob);
        cap = lp.requestWithdraw(sb / 2);
        vm.warp(block.timestamp + DELAY);
        _mark(150e8);
        uint256 nowValue = lp.previewWithdrawFor(sb / 2);
        assertLt(nowValue, cap);
        out = lp.claimWithdraw(bob);
        assertEq(out, nowValue - (nowValue * FEE + 9_999) / 10_000);
    }

    function test_spreads_accrue_to_depositors() public {
        uint256 s = _deposit(alice, 100_000e6);
        for (uint256 i; i < 5; i++) {
            _trade(true, 10_000e6);
            _trade(false, env.balanceOf(trader));
        }
        hook.sweep(address(env));
        // 10 round trips of ~$10k at 0.2% each side, 80% of spread to the pool: ~ +$160
        assertGt(uint256(lp.nav()), 100_000e6 + 150e6);
        // a withdrawal request made now is worth that; it stops earning from here on
        vm.prank(alice);
        uint256 cap = lp.requestWithdraw(s);
        assertGt(cap, 100_000e6 + 150e6);
        _trade(true, 10_000e6);
        _trade(false, env.balanceOf(trader));
        _wait();
        uint256 out = lp.claimWithdraw(alice);
        assertEq(out, cap - (cap * FEE + 9_999) / 10_000);
    }

    function test_depositors_are_counterparty_when_price_moves() public {
        _deposit(alice, 100_000e6);
        _trade(true, 30_000e6);   // traders buy ~$30k of eNVDA
        _mark(165e8);             // NVDA +10%
        assertLt(lp.nav(), int256(100_000e6) - 2_500e6); // pool owes traders ~ $3k more
        _mark(135e8);             // NVDA -10% from start
        assertGt(lp.nav(), int256(100_000e6) + 2_500e6); // pool gains what traders lost
    }

    /// The float always keeps 110% of what holders are owed. A withdrawal larger than the float
    /// can spare is paid in parts: what is free now, the rest as soon as holders sell.
    function test_withdraw_keeps_coverage_and_pays_in_parts() public {
        uint256 s = _deposit(alice, 100_000e6);
        _trade(true, 80_000e6); // ~ $80k owed to holders, float ~ $180k
        vm.prank(alice);
        lp.requestWithdraw(s);
        _wait();
        uint256 out1 = lp.claimWithdraw(alice);
        assertGt(out1, 90_000e6);
        assertLt(out1, 93_000e6);
        assertGe(lp.float() * 10_000, lp.liability() * 11_000);
        assertLt((lp.float() - 1e6) * 10_000, lp.liability() * 11_000); // nothing more to spare
        (uint112 left,,) = lp.withdrawRequests(alice);
        assertGt(left, 0);
        vm.expectRevert(TroyMintPool.CoverageTooLow.selector);
        lp.claimWithdraw(alice);

        // holders sell: the float is free again and the rest is paid at once, no new delay
        _trade(false, env.balanceOf(trader));
        uint256 out2 = lp.claimWithdraw(alice);
        (left,,) = lp.withdrawRequests(alice);
        assertEq(left, 0);
        assertEq(lp.totalSupply(), 0);
        assertGt(out1 + out2, 100_000e6 - 200e6 - 1e6); // her deposit less the exit fee, plus spreads
    }

    /// Pausing the market stops mints. Depositors still come and go, and holders still sell.
    function test_pool_stays_open_while_the_market_is_paused() public {
        uint256 s = _deposit(alice, 100_000e6);
        _trade(true, 10_000e6);
        vm.prank(builder);
        hook.setPaused(key, true);
        vm.expectRevert();
        this.swapAs(trader, true, true, 100e6);
        uint256 out = _withdraw(alice, s / 2);
        assertGt(out, 49_000e6);
        _deposit(bob, 1_000e6);
        uint256 held = env.balanceOf(trader);
        uint256 u0 = usdc.balanceOf(trader);
        _trade(false, held);
        assertApproxEqRel(usdc.balanceOf(trader) - u0, uint256(10_000e6) * 9_980 / 10_020, 1e12);
        assertEq(hook.outstanding(IMintToken(address(env))), 0);
    }

    function test_no_deposits_while_underwater() public {
        _deposit(alice, 10_000e6);
        vm.prank(bob);
        lp.requestDeposit(1_000e6);
        _trade(true, 9_000e6);
        vm.warp(block.timestamp + DELAY);
        _mark(330e8); // NVDA more than doubles: liability > float
        assertLt(lp.nav(), 0);
        vm.prank(bob);
        vm.expectRevert(TroyMintPool.PoolUnderwater.selector);
        lp.requestDeposit(1_000e6);
        // a request made earlier is not claimed into an underwater pool either
        vm.expectRevert(TroyMintPool.PoolUnderwater.selector);
        lp.claimDeposit(bob);
        // and its owner takes the USDC back without waiting
        vm.prank(bob);
        assertEq(lp.cancelDeposit(), 1_000e6);
    }

    /// A healthy request is not cancellable on a whim: its owner waits a day past the due
    /// time, after which the USDC comes back with or without an oracle.
    function test_unclaimed_deposit_can_be_taken_back() public {
        vm.prank(bob);
        lp.requestDeposit(1_000e6);
        assertFalse(lp.canCancelDeposit(bob));
        vm.prank(bob);
        vm.expectRevert(TroyMintPool.NotReady.selector);
        lp.cancelDeposit();
        vm.warp(block.timestamp + DELAY + 1 days - 1);
        vm.prank(bob);
        vm.expectRevert(TroyMintPool.NotReady.selector);
        lp.cancelDeposit();
        vm.warp(block.timestamp + 1); // the mark is long gone by now
        vm.prank(alice);
        vm.expectRevert(TroyMintPool.NothingRequested.selector);
        lp.cancelDeposit();
        assertTrue(lp.canCancelDeposit(bob));
        vm.prank(bob);
        assertEq(lp.cancelDeposit(), 1_000e6);
        assertEq(usdc.balanceOf(bob), 10_000_000e6);
        assertEq(usdc.balanceOf(address(lp)), 0);
    }

    function test_adding_to_a_request_restarts_its_delay() public {
        vm.prank(alice);
        lp.requestDeposit(1_000e6);
        vm.warp(block.timestamp + DELAY - 1);
        _mark(150e8);
        vm.prank(alice);
        lp.requestDeposit(2_000e6);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(TroyMintPool.NotReady.selector);
        lp.claimDeposit(alice);
        _wait();
        uint256 s = lp.claimDeposit(alice);
        assertEq(lp.float(), 3_000e6);

        vm.prank(alice);
        lp.requestWithdraw(s / 2);
        vm.warp(block.timestamp + DELAY - 1);
        _mark(150e8);
        vm.prank(alice);
        lp.requestWithdraw(s - s / 2);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(TroyMintPool.NotReady.selector);
        lp.claimWithdraw(alice);
        _wait();
        lp.claimWithdraw(alice);
        assertEq(lp.totalSupply(), 0);
    }

    function test_no_price_blocks_requests_and_claims() public {
        uint256 s = _deposit(alice, 1_000e6);
        _trade(true, 100e6);
        vm.prank(alice);
        lp.requestWithdraw(s / 2);
        vm.prank(bob);
        lp.requestDeposit(1_000e6);
        vm.warp(block.timestamp + DELAY);
        vm.prank(alice);
        vm.expectRevert(TroyMintPool.StalePrice.selector);
        lp.requestWithdraw(s / 2);
        vm.prank(bob);
        vm.expectRevert(TroyMintPool.StalePrice.selector);
        lp.requestDeposit(1_000e6);
        vm.expectRevert(TroyMintPool.StalePrice.selector);
        lp.claimWithdraw(alice);
        vm.expectRevert(TroyMintPool.StalePrice.selector);
        lp.claimDeposit(bob);
        assertFalse(lp.canCancelDeposit(bob)); // nothing to judge the pool by: the day's wait applies
        _mark(150e8); // the next push: everything is claimable again
        lp.claimWithdraw(alice);
        lp.claimDeposit(bob);
    }

    // ------------------------------------- new money never covers old losses

    /// The mark moves against the pool between a request and its claim. Nobody can push the
    /// deposit in at the old price: the claim is refused whoever sends it, and the depositor
    /// takes the USDC back at once.
    function test_claim_refused_and_cancellable_after_the_share_price_fell() public {
        _deposit(alice, 100_000e6);
        _trade(true, 50_000e6);
        vm.prank(bob);
        lp.requestDeposit(10_000e6);
        vm.prank(bob);
        vm.expectRevert(TroyMintPool.NotReady.selector);
        lp.cancelDeposit(); // nothing happened yet
        uint256 before = lp.sharePrice();
        vm.warp(block.timestamp + DELAY);
        _mark(153e8); // +2%: the pool is down ~$1,000, a share ~1%
        assertLt(lp.sharePrice(), before * 9_950 / 10_000);
        assertGt(lp.nav(), 0);

        address[3] memory senders = [alice, bob, trader];
        for (uint256 i; i < senders.length; i++) {
            vm.prank(senders[i]);
            vm.expectRevert(TroyMintPool.SharePriceFell.selector);
            lp.claimDeposit(bob);
        }
        assertEq(lp.balanceOf(bob), 0);
        assertTrue(lp.canCancelDeposit(bob));
        vm.prank(alice);
        vm.expectRevert(TroyMintPool.NothingRequested.selector);
        lp.cancelDeposit(); // only the owner of a request takes it back
        vm.prank(bob);
        assertEq(lp.cancelDeposit(), 10_000e6);
        assertEq(usdc.balanceOf(bob), 10_000_000e6);
    }

    /// A request left open through a dip is claimable again when the share price is back.
    function test_claim_opens_again_when_the_share_price_recovers() public {
        _deposit(alice, 100_000e6);
        _trade(true, 50_000e6);
        vm.prank(bob);
        uint256 maxShares = lp.requestDeposit(10_000e6);
        vm.warp(block.timestamp + DELAY);
        _mark(153e8);
        vm.expectRevert(TroyMintPool.SharePriceFell.selector);
        lp.claimDeposit(bob);
        vm.warp(block.timestamp + 30);
        _mark(150e8);
        assertFalse(lp.canCancelDeposit(bob));
        assertEq(lp.claimDeposit(bob), maxShares);
        assertGe(_value(bob), 10_000e6 * 9_979 / 10_000);
    }

    /// Whatever happens between request and claim, a claimed deposit is worth what was paid
    /// less the fee and the tolerance, right after the claim; otherwise it is not claimed.
    function testFuzz_claimed_deposit_is_worth_what_was_paid(uint256 amount, uint256 px, uint256 longs) public {
        amount = bound(amount, 10e6, 1_000_000e6);
        px = bound(px, 100e8, 200e8);
        longs = bound(longs, 1e6, 1_000_000e6);
        _deposit(alice, 100_000e6);
        _trade(true, longs);
        vm.prank(bob);
        lp.requestDeposit(amount);
        vm.warp(block.timestamp + DELAY);
        _mark(uint64(px));
        uint256 aliceBefore = lp.nav() > 0 ? _value(alice) : 0;
        vm.prank(alice);
        try lp.claimDeposit(bob) {
            assertGe(_value(bob), amount * (10_000 - FEE - 50) / 10_000 - 2, "new money covered old losses");
            assertGe(_value(alice), aliceBefore, "the deposit cost the resident depositor");
        } catch {
            // refused: either it is claimable later, or it comes back whole right now
            if (lp.canCancelDeposit(bob)) {
                vm.prank(bob);
                assertEq(lp.cancelDeposit(), amount);
            }
            assertEq(lp.balanceOf(bob), 0);
        }
    }

    // ------------------------------------------------------------- the floor

    /// Under half of par the pool takes no deposits: not a new request, not a waiting one.
    function test_no_deposits_under_the_floor() public {
        uint256 sa = _deposit(alice, 100_000e6);
        vm.prank(bob);
        lp.requestDeposit(50_000e6);
        _trade(true, 1_000_000e6); // holders are long ~$998k against ~$101.6k of pool value
        uint256 healthy = lp.previewWithdrawFor(sa);
        vm.warp(block.timestamp + DELAY);

        _mark(157e8); // +4.7%: a share is worth ~55% of par, still above the floor
        assertGt(lp.sharePrice(), 0.5e6);
        vm.prank(trader);
        lp.requestDeposit(100e6);

        _mark(158.5e8); // +5.7%: ~45% of par
        assertGt(lp.nav(), 0);
        assertLt(lp.sharePrice(), 0.5e6);
        vm.prank(trader);
        vm.expectRevert(TroyMintPool.BelowFloor.selector);
        lp.requestDeposit(100e6);
        vm.expectRevert(TroyMintPool.BelowFloor.selector);
        lp.claimDeposit(bob);
        // the depositor who was waiting leaves at once if he likes
        assertTrue(lp.canCancelDeposit(bob));
        uint256 snap = vm.snapshotState();
        vm.prank(bob);
        assertEq(lp.cancelDeposit(), 50_000e6);
        vm.revertToState(snap);

        // nearly empty: $100 would have bought most of the pool here
        _mark(165e8);
        assertGt(lp.nav(), 0);
        assertLt(lp.sharePrice(), 0.02e6);
        vm.prank(trader);
        vm.expectRevert(TroyMintPool.BelowFloor.selector);
        lp.requestDeposit(100e6);

        // the mark comes back: the pool is the old depositor's, and deposits open again
        vm.warp(block.timestamp + 30);
        _mark(150e8);
        assertEq(lp.balanceOf(alice), sa);
        assertGe(lp.previewWithdrawFor(sa), healthy);
        lp.claimDeposit(bob);
        vm.prank(trader);
        lp.requestDeposit(100e6);
    }

    /// An empty pool sits exactly at par, so the floor never locks out the first deposit or
    /// the next one after everybody left.
    function test_empty_pool_is_at_par() public {
        uint256 s = _deposit(alice, 50_000e6);
        _withdraw(alice, s);
        assertEq(lp.totalSupply(), 0);
        assertGt(_deposit(bob, 50_000e6), 0);
    }

    // ------------------------------------------- claims sent straight to the pool

    /// Quote claims sent to the pool's PoolManager balance change nothing the pool computes:
    /// not the float, not NAV, not the share price, not what a share is paid.
    function test_claims_sent_to_the_pool_do_not_move_nav() public {
        uint256 sa = _deposit(alice, 100_000e6);
        _trade(true, 50_000e6);
        (uint256 f, int256 n, uint256 p, uint256 v) = (lp.float(), lp.nav(), lp.sharePrice(), lp.previewWithdrawFor(sa));
        vm.prank(bob);
        donator.donate(address(usdc), address(lp), 77_777e6);
        assertEq(_claims(address(lp)), f + 77_777e6);
        assertEq(lp.surplus(), 77_777e6);
        assertEq(lp.float(), f);
        assertEq(lp.nav(), n);
        assertEq(lp.sharePrice(), p);
        assertEq(lp.previewWithdrawFor(sa), v);
        // the next deposit is priced as if nothing was sent
        vm.prank(bob);
        uint256 quoted = lp.requestDeposit(10_000e6);
        assertEq(quoted, uint256(10_000e6 - 20e6) * (lp.totalSupply() + 1e6) / (uint256(n) + 1));
        // and nobody is paid from it: alice leaves with her value, the surplus stays behind
        _trade(false, env.balanceOf(trader));
        uint256 out = _withdraw(alice, sa);
        assertLe(out, lp.previewWithdrawFor(0) + v + 250e6);
        assertEq(lp.surplus(), 77_777e6);
    }

    /// An underwater pool cannot be lifted to a chosen NAV: sending it the shortfall leaves it
    /// underwater, closed to deposits, and a waiting deposit stays unclaimed.
    function test_shortfall_sent_to_the_pool_opens_nothing() public {
        _deposit(alice, 100_000e6);
        _trade(true, 1_000_000e6);
        vm.prank(bob);
        lp.requestDeposit(100_000e6);
        vm.warp(block.timestamp + DELAY);
        _mark(166e8);
        int256 n = lp.nav();
        assertLt(n, 0);
        vm.startPrank(alice);
        donator.donate(address(usdc), address(lp), uint256(-n));
        assertEq(lp.nav(), n);
        vm.expectRevert(TroyMintPool.PoolUnderwater.selector);
        lp.claimDeposit(bob);
        vm.expectRevert(TroyMintPool.PoolUnderwater.selector);
        lp.requestDeposit(100e6);
        donator.donate(address(usdc), address(lp), 1_000_000e6);
        assertEq(lp.nav(), n);
        vm.expectRevert(TroyMintPool.PoolUnderwater.selector);
        lp.claimDeposit(bob);
        vm.stopPrank();
        vm.prank(bob);
        assertEq(lp.cancelDeposit(), 100_000e6);
    }

    /// Sent before the first depositor arrives, a large amount does not price anyone out.
    function test_claims_sent_ahead_of_the_first_deposits_cost_only_the_sender() public {
        uint256 a0 = usdc.balanceOf(alice);
        uint256 sa = _deposit(alice, 2);
        vm.prank(alice);
        donator.donate(address(usdc), address(lp), 10_000e6);
        uint256 sb = _deposit(bob, 10_000e6);
        assertGe(lp.previewWithdrawFor(sb), 10_000e6 * 9_979 / 10_000);
        assertLe(lp.previewWithdrawFor(sa), 2);
        assertEq(a0 - usdc.balanceOf(alice), 10_000e6 + 2);
    }

    // ------------------------------------------------- mints tied to the float

    /// The hook mints only while the float covers what holders are owed times the coverage.
    function test_mints_stop_at_the_coverage_ratio() public {
        vm.expectRevert(); // nothing in the pool: nothing to mint against
        this.swapAs(trader, true, true, 100e6);
        _deposit(alice, 100_000e6);
        vm.expectRevert(); // $1.2m of tokens against $100k of pool value
        this.swapAs(trader, true, true, 1_200_000e6);
        _trade(true, 1_000_000e6); // float ~$1.0996m, owed ~$998k: 110.2%
        assertGe(lp.float() * 10_000, lp.liability() * 11_000);
        vm.expectRevert();
        this.swapAs(trader, true, true, 50_000e6);
        vm.expectRevert();
        this.swapAs(trader, true, false, 300e18);
        // the mark rises: the float no longer covers 110%, and not even a small mint passes
        vm.warp(block.timestamp + 30);
        _mark(152e8);
        vm.expectRevert();
        this.swapAs(trader, true, true, 100e6);
        // holders sell, room returns
        _trade(false, env.balanceOf(trader) / 2);
        _trade(true, 100_000e6);
        assertGe(lp.float() * 10_000, lp.liability() * 11_000);
    }

    /// Right after any mint, a mark move under 9% leaves the pool above water.
    function testFuzz_fresh_mint_survives_a_nine_percent_move(uint256 size) public {
        size = bound(size, 1e6, 2_000_000e6);
        _deposit(alice, 100_000e6);
        try this.swapAs(trader, true, true, size) {} catch {}
        _mark(uint64(uint256(PX) * 109 / 100));
        assertGt(lp.nav(), 0);
    }

    /// A sell is paid out of the float the pool counted and nothing else.
    function test_sells_are_limited_by_the_float_only() public {
        _deposit(alice, 10_000e6);
        _trade(true, 9_000e6);
        uint256 held = env.balanceOf(trader);
        vm.warp(block.timestamp + 30);
        _mark(330e8); // holders are owed more than the float holds
        assertLt(lp.nav(), 0);
        vm.prank(bob);
        donator.donate(address(usdc), address(lp), 50_000e6); // not the pool's to pay out
        vm.expectRevert();
        this.swapAs(trader, false, true, held);
        // every cap at its tightest and the market paused: half of it still sells
        vm.prank(builder);
        hook.setParams(key, 20, 80, 1, 1, 1);
        vm.warp(block.timestamp + 1 days);
        _mark(330e8);
        hook.applyParams(key);
        vm.prank(builder);
        hook.setPaused(key, true);
        uint256 f = lp.float();
        uint256 cut = _claims(treasury);
        uint256 u0 = usdc.balanceOf(trader);
        _trade(false, held / 2);
        uint256 got = usdc.balanceOf(trader) - u0;
        cut = _claims(treasury) - cut;
        assertGt(got, 9_000e6);
        assertEq(lp.float(), f - got - cut);
        assertEq(lp.surplus(), 50_000e6);
    }

    /// Depositors priced their risk on the market's terms. In a pool market the issuer
    /// changes none of them at once, in either direction: a tighter spread or a higher cap
    /// waits like a wider spread or a lower cap does.
    function test_every_change_of_terms_waits_in_a_pool_market() public {
        _deposit(alice, 100_000e6);
        uint16[2][4] memory spreads = [[uint16(1), 1], [uint16(20), 40], [uint16(100), 80 + 100], [uint16(20), 80]];
        uint128[3][4] memory caps = [[uint128(0), 0, NO_CAP], [uint128(1e6), 1e6, 1e18], [uint128(0), 0, NO_CAP], [uint128(0), 0, NO_CAP - 1]];
        vm.startPrank(builder);
        for (uint256 i; i < 4; i++) {
            uint256 eta = hook.setParams(key, spreads[i][0], spreads[i][1], caps[i][0], caps[i][1], caps[i][2]);
            assertEq(eta, block.timestamp + 1 days);
        }
        vm.stopPrank();
        (uint256 out, uint16 spread,) = hook.quote(key, true, true, 1_002e6);
        assertEq(spread, 20);
        assertEq(out, uint256(1_000e18) / 150);
        // the last request is the one that lands, a day later
        vm.expectRevert(TroyMintHook.NotReady.selector);
        hook.applyParams(key);
        _wait(1 days);
        hook.applyParams(key);
        (, spread,) = hook.quote(key, true, true, 1_002e6);
        assertEq(spread, 20);
        // pausing is the one thing that takes effect at once
        vm.prank(builder);
        hook.setPaused(key, true);
        vm.expectRevert(TroyMintHook.MarketPaused.selector);
        hook.quote(key, true, true, 1_002e6);
    }

    // ------------------------------------- stepping in and out around an event

    /// Deposit right before an oracle update that lifts the pool, leave as soon as possible:
    /// the deposit is priced after the update, so there is nothing to take. Any size, any move.
    function testFuzz_deposit_ahead_of_an_oracle_update_never_profits(uint256 size, uint256 px) public {
        size = bound(size, 100e6, 900_000e6);
        px = bound(px, 120e8, 150e8); // the mark falls: the pool gains
        uint256 sa = _deposit(alice, 100_000e6);
        _trade(true, 50_000e6);
        uint256 aliceBefore = lp.previewWithdrawFor(sa);

        vm.prank(bob);
        lp.requestDeposit(size);
        _mark(uint64(px));
        _wait();
        uint256 sb = lp.claimDeposit(bob);
        _withdraw(bob, sb);
        assertLt(usdc.balanceOf(bob), 10_000_000e6, "stepping in and out paid");
        // the resident depositor keeps the whole gain, and bob's fees on top
        assertGe(lp.previewWithdrawFor(sa) - aliceBefore, uint256(50_000e6) * (150e8 - px) / 150e8 * 995 / 1000);
    }

    /// A depositor who asks out right before an update that costs the pool still carries the loss.
    function test_withdrawal_ahead_of_an_oracle_update_still_carries_the_loss() public {
        uint256 sa = _deposit(alice, 100_000e6);
        uint256 sb = _deposit(bob, 100_000e6);
        _trade(true, 100_000e6);
        vm.prank(bob);
        uint256 cap = lp.requestWithdraw(sb);
        _mark(153e8); // +2%: the pool loses ~$2,000
        _wait();
        uint256 aliceValue = lp.previewWithdrawFor(sa);
        uint256 out = lp.claimWithdraw(bob);
        assertLt(out, cap - 950e6);                           // bob carried his half
        assertGe(lp.previewWithdrawFor(sa), aliceValue);      // and left nothing for alice to pay
    }

    /// Deposit in front of a large trade, leave behind it: the spread goes to the depositors
    /// who were already there.
    function testFuzz_deposit_in_front_of_a_trade_earns_none_of_its_spread(uint256 size) public {
        size = bound(size, 100e6, 900_000e6);
        uint256 sa = _deposit(alice, 100_000e6);
        uint256 aliceBefore = lp.previewWithdrawFor(sa);
        vm.prank(bob);
        lp.requestDeposit(size);
        _trade(true, 500_000e6); // pays ~$1,000 spread, $800 to the pool
        _wait();
        uint256 sb = lp.claimDeposit(bob);
        _withdraw(bob, sb);
        assertLt(usdc.balanceOf(bob), 10_000_000e6, "stepping in and out paid");
        assertGe(lp.previewWithdrawFor(sa) - aliceBefore, 795e6);
    }

    /// With no trading, nobody can withdraw more than they put in, in any order.
    function testFuzz_no_free_money_without_trades(uint96 a, uint96 b, bool bobFirst) public {
        uint256 da = bound(a, 1e4, 500_000e6);
        uint256 db = bound(b, 1e4, 500_000e6);
        uint256 sa = _deposit(alice, da);
        uint256 sb = _deposit(bob, db);
        if (bobFirst) {
            _withdraw(bob, sb);
            _withdraw(alice, sa);
        } else {
            _withdraw(alice, sa);
            _withdraw(bob, sb);
        }
        // together they never take out more than they put in
        assertLe(usdc.balanceOf(alice) + usdc.balanceOf(bob), 20_000_000e6);
        // and whoever leaves first always pays; the last one out may collect the other's fees
        assertLt(usdc.balanceOf(bobFirst ? bob : alice), 10_000_000e6);
    }

    // ------------------------------------------------------------- sequences

    /// At a constant mark, one participant requests, claims, cancels, trades in all four
    /// shapes, sends claims straight to the pool and sends other people's claims, in any
    /// order, next to a resident depositor who keeps a position throughout. He never ends
    /// with more than he put in; the share price never falls at any step, so no deposit of
    /// his lowers what the resident depositor's shares are worth; each of his deposits is
    /// worth what he paid for it less the fee. When the resident depositor then leaves too,
    /// she has her money less her own two fees, and the two of them together hold no more
    /// than they started with.
    /// (The pool's fees go to whoever still holds shares. Once the resident depositor is
    /// gone, a position left behind collects her exit fee, which is why the participant is
    /// measured while she is still in and the pair is measured after.)
    function testFuzz_sequences_at_a_constant_mark(uint256[16] memory seeds) public {
        _deposit(alice, 100_000e6);
        vm.startPrank(alice);
        lp.requestWithdraw(lp.balanceOf(alice) / 2); // an open withdrawal others can send
        lp.requestDeposit(10_000e6);                 // and an open deposit
        vm.stopPrank();
        uint256 aliceStart = usdc.balanceOf(alice) + 110_000e6;
        uint256 bobStart = usdc.balanceOf(bob);
        uint256 price = lp.sharePrice();

        for (uint256 i; i < seeds.length; i++) {
            uint256 a = seeds[i] % 12;
            uint256 x = seeds[i] >> 16;
            if (a == 0) {
                vm.prank(bob);
                try lp.requestDeposit(bound(x, 1, 200_000e6)) {} catch {}
            } else if (a == 1) {
                (uint104 paid,,) = lp.depositRequests(bob);
                uint256 had = _value(bob);
                try lp.claimDeposit(bob) {
                    assertGe(_value(bob) + 2, had + uint256(paid) * (10_000 - FEE) / 10_000, "deposit worth less than paid");
                } catch {}
            } else if (a == 2) {
                uint256 bal = lp.balanceOf(bob);
                if (bal == 0) continue;
                vm.prank(bob);
                try lp.requestWithdraw(bound(x, 1, bal)) {} catch {}
            } else if (a == 3) {
                try lp.claimWithdraw(bob) {} catch {}
            } else if (a == 4) {
                try this.swapAs(bob, true, true, bound(x, 1, 300_000e6)) {} catch {}
            } else if (a == 5) {
                uint256 tb = env.balanceOf(bob);
                if (tb == 0) continue;
                try this.swapAs(bob, false, true, bound(x, 1, tb)) {} catch {}
            } else if (a == 6) {
                try lp.claimDeposit(alice) {} catch {}
                try lp.claimWithdraw(alice) {} catch {}
            } else if (a == 7) {
                _wait(bound(x, 1, DELAY));
            } else if (a == 8) {
                vm.prank(bob);
                donator.donate(address(usdc), address(lp), bound(x, 1, 500e6));
            } else if (a == 9) {
                try this.swapAs(bob, true, false, bound(x, 1, 1_000e18)) {} catch {}
            } else if (a == 10) {
                try this.swapAs(bob, false, false, bound(x, 1, 100_000e6)) {} catch {}
            } else {
                vm.prank(bob);
                try lp.cancelDeposit() {} catch {}
            }
            uint256 nowPrice = lp.sharePrice();
            assertGe(nowPrice, price, "share price fell at a constant mark");
            price = nowPrice;
            assertEq(lp.float() + lp.surplus(), _claims(address(lp)));
        }

        // the participant winds down while the resident depositor stays in
        _wait(DELAY);
        if (env.balanceOf(bob) > 0) {
            // dust worth less than one USDC unit cannot be sold; it is valued below
            try this.swapAs(bob, false, true, env.balanceOf(bob)) {} catch {}
        }
        try lp.claimDeposit(bob) {} catch {}
        try lp.claimDeposit(alice) {} catch {}
        if (lp.balanceOf(bob) > 0) {
            uint256 bal = lp.balanceOf(bob);
            vm.prank(bob);
            try lp.requestWithdraw(bal) {} catch {}
        }
        _wait(DELAY);
        try lp.claimWithdraw(bob) {} catch {}
        assertGe(lp.sharePrice(), price, "share price fell at a constant mark");
        // he may hold dust shares, a dust request the pool will not pay or a dust deposit it
        // will not mint for; shares are valued at NAV, escrow at face
        uint256 bobEnd = _worth(bob);
        if (env.balanceOf(bob) > 0) assertLt(env.balanceOf(bob) * 150 / 1e12, 2, "only unsellable dust is left");
        assertLe(bobEnd, bobStart, "a participant came out ahead at a constant mark");

        // then the resident depositor leaves
        try lp.claimWithdraw(alice) {} catch {}
        if (lp.balanceOf(alice) > 0) {
            uint256 bal = lp.balanceOf(alice);
            vm.prank(alice);
            lp.requestWithdraw(bal);
        }
        _wait(DELAY);
        try lp.claimWithdraw(alice) {} catch {}
        (uint112 leftA,,) = lp.withdrawRequests(alice);
        (uint104 escrowA,,) = lp.depositRequests(alice);
        assertEq(leftA, 0, "alice fully paid");
        assertEq(escrowA, 0, "alice's deposit went in");
        uint256 aliceEnd = usdc.balanceOf(alice) + _value(alice);
        assertGe(aliceEnd, aliceStart - 110_000e6 * 41 / 10_000, "the resident depositor lost more than her two fees");
        assertLe(aliceEnd + _worth(bob), aliceStart + bobStart, "the two hold more than they started with");
    }

    /// Everything `who` has: USDC, shares in hand and in an open withdrawal at NAV, an open
    /// deposit at face, tokens at the mark.
    function _worth(address who) internal view returns (uint256) {
        (uint112 leaving,,) = lp.withdrawRequests(who);
        (uint104 escrow,,) = lp.depositRequests(who);
        return usdc.balanceOf(who) + lp.previewWithdrawFor(lp.balanceOf(who) + leaving) + escrow + env.balanceOf(who) * 150 / 1e12;
    }

    /// The mark moves at every step while deposits are requested, claimed by whoever gets
    /// there first, cancelled, and traders and senders of claims act in between. Every claim
    /// that goes through leaves the share price where it was or higher, so no depositor
    /// already in pays for a newcomer, and gives the newcomer shares worth what he paid less
    /// the fee and the tolerance. Every claim the pool's state refuses can be taken back whole.
    function testFuzz_sequences_with_a_moving_mark(uint256[16] memory seeds) public {
        _deposit(alice, 100_000e6);
        _trade(true, 200_000e6);
        uint256 mark = PX;
        for (uint256 i; i < seeds.length; i++) {
            uint256 a = seeds[i] % 7;
            uint256 x = seeds[i] >> 16;
            // the mark steps up to 3% either way, between $105 and $195
            mark = bound(mark * (9_700 + (x >> 128) % 601) / 10_000, 105e8, 195e8);
            vm.warp(block.timestamp + bound(x >> 200, 1, DELAY));
            vm.roll(block.number + 1);
            _mark(uint64(mark));
            if (a == 0) {
                vm.prank(bob);
                try lp.requestDeposit(bound(x, 1e6, 300_000e6)) {} catch {}
            } else if (a <= 2) {
                (uint104 paid,, uint40 readyAt) = lp.depositRequests(bob);
                if (paid == 0 || block.timestamp < readyAt) continue;
                uint256 price = lp.sharePrice();
                uint256 had = lp.nav() > 0 ? _value(bob) : 0;
                uint256 aliceHad = lp.nav() > 0 ? _value(alice) : 0;
                vm.prank(a == 1 ? alice : trader);
                try lp.claimDeposit(bob) {
                    assertGe(lp.sharePrice(), price, "a deposit lowered the share price");
                    assertGe(_value(alice), aliceHad, "a deposit cost the resident depositor");
                    assertGe(
                        _value(bob) + 2, had + uint256(paid) * (10_000 - FEE - 50) / 10_000, "new money covered old losses"
                    );
                } catch {
                    assertTrue(lp.canCancelDeposit(bob), "a refused claim must be cancellable");
                    vm.prank(bob);
                    assertEq(lp.cancelDeposit(), paid);
                }
            } else if (a == 3) {
                try this.swapAs(trader, true, true, bound(x, 1e6, 200_000e6)) {} catch {}
            } else if (a == 4) {
                uint256 tb = env.balanceOf(trader);
                if (tb == 0) continue;
                try this.swapAs(trader, false, true, bound(x, 1, tb)) {} catch {}
            } else if (a == 5) {
                int256 n = lp.nav();
                vm.prank(trader);
                donator.donate(address(usdc), address(lp), bound(x, 1, 2_000_000e6));
                assertEq(lp.nav(), n);
            } else {
                vm.prank(bob);
                try lp.cancelDeposit() {} catch {}
            }
            assertEq(lp.float() + lp.surplus(), _claims(address(lp)));
        }
    }
}
