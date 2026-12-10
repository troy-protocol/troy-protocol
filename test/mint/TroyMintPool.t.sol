// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";

import {TroyMintHook, IMintToken, IMintVault} from "../../src/mint/TroyMintHook.sol";
import {TroyMintToken} from "../../src/mint/TroyMintToken.sol";
import {TroyMintPool, IMintPoolFeed} from "../../src/mint/TroyMintPool.sol";
import {MintFeed} from "./TroyMintHook.t.sol";

/// eNVDA / USDC at $150, liquidity from anyone through a TroyMintPool.
contract TroyMintPoolTest is Test, Deployers {
    uint32 constant NVDA = 110002;
    uint160 constant FLAGS = uint160((1 << 13) | (1 << 11) | (1 << 7) | (1 << 3));
    uint256 constant OPEN_TS = 1796137200;

    MintFeed feed;
    TroyMintHook hook;
    TroyMintToken env;
    TroyMintPool lp;
    MockERC20 usdc;

    address builder = makeAddr("builder");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address trader = makeAddr("trader");
    PoolSwapTest.TestSettings S = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

    function setUp() public {
        vm.warp(OPEN_TS);
        deployFreshManagerAndRouters();
        feed = new MintFeed();
        feed.set(NVDA, 150e8);
        usdc = new MockERC20("USDC", "USDC", 6);
        address h = address(FLAGS | (uint160(0x5555) << 144));
        deployCodeTo("TroyMintHook.sol:TroyMintHook", abi.encode(manager, feed, makeAddr("troy"), makeAddr("treasury")), h);
        hook = TroyMintHook(h);
        env = new TroyMintToken("Elysium NVDA", "eNVDA", h, builder);
        lp = new TroyMintPool(manager, h, address(usdc), address(env), IMintPoolFeed(address(feed)), NVDA, builder, 11_000, "Troy eNVDA LP", "tLP-eNVDA");
        (address a, address b) = address(env) < address(usdc) ? (address(env), address(usdc)) : (address(usdc), address(env));
        key = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(h));
        vm.prank(builder);
        hook.register(key, IMintVault(address(lp)), IMintToken(address(env)), TroyMintHook.Params(NVDA, 20, 80, 0, 0, 0));
        manager.initialize(key, SQRT_PRICE_1_1);

        for (uint256 i; i < 3; i++) {
            address u = [alice, bob, trader][i];
            usdc.mint(u, 1_000_000e6);
            vm.startPrank(u);
            usdc.approve(address(lp), type(uint256).max);
            usdc.approve(address(swapRouter), type(uint256).max);
            env.approve(address(swapRouter), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _trade(bool buy, uint256 amount) internal {
        bool tokenIs0 = address(env) < address(usdc);
        bool z = buy ? !tokenIs0 : tokenIs0;
        vm.prank(trader);
        swapRouter.swap(key, SwapParams(z, -int256(amount), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), S, "");
    }

    function test_anyone_deposits_and_gets_proportional_shares() public {
        vm.prank(alice);
        uint256 sa = lp.deposit(100_000e6);
        vm.prank(bob);
        uint256 sb = lp.deposit(50_000e6);
        assertApproxEqRel(sa, sb * 2, 1e12);
        assertEq(lp.float(), 150_000e6);
        assertEq(lp.decimals(), 12);
    }

    function test_spreads_accrue_to_depositors() public {
        vm.prank(alice);
        uint256 s = lp.deposit(100_000e6);
        for (uint256 i; i < 5; i++) {
            _trade(true, 10_000e6);
            _trade(false, env.balanceOf(trader));
        }
        hook.sweep(address(env));
        // 10 round trips of ~$10k at 0.2% each side, 80% of spread to the pool: ~ +$160
        assertGt(uint256(lp.nav()), 100_000e6 + 150e6);
        vm.prank(alice);
        uint256 out = lp.withdraw(s, alice);
        assertGt(out, 100_000e6 + 150e6);
    }

    function test_depositors_are_counterparty_when_price_moves() public {
        vm.prank(alice);
        lp.deposit(100_000e6);
        _trade(true, 30_000e6);   // traders buy ~$30k of eNVDA
        feed.set(NVDA, 165e8);    // NVDA +10%
        assertLt(lp.nav(), int256(100_000e6) - 2_500e6); // pool owes traders ~ $3k more
        feed.set(NVDA, 135e8);    // NVDA -10% from start
        assertGt(lp.nav(), int256(100_000e6) + 2_500e6); // pool gains what traders lost
    }

    function test_withdraw_keeps_coverage() public {
        vm.prank(alice);
        uint256 s = lp.deposit(100_000e6);
        _trade(true, 80_000e6); // ~ $80k owed to holders, float ~ $180k
        vm.prank(alice);
        vm.expectRevert(TroyMintPool.CoverageTooLow.selector);
        lp.withdraw(s, alice); // would leave float ~ $80k < 110% of $80k
        vm.prank(alice);
        lp.withdraw(s / 10, alice); // small withdrawal still fine
    }

    function test_no_deposits_while_underwater() public {
        vm.prank(alice);
        lp.deposit(10_000e6);
        _trade(true, 9_000e6);
        feed.set(NVDA, 330e8); // NVDA more than doubles: liability > float
        assertLt(lp.nav(), 0);
        vm.prank(bob);
        vm.expectRevert(TroyMintPool.PoolUnderwater.selector);
        lp.deposit(1_000e6);
    }

    function test_stale_price_blocks_deposits_and_withdrawals() public {
        vm.prank(alice);
        uint256 s = lp.deposit(1_000e6);
        _trade(true, 100e6);
        vm.warp(block.timestamp + 61);
        vm.prank(alice);
        vm.expectRevert(TroyMintPool.StalePrice.selector);
        lp.withdraw(s, alice);
        vm.prank(bob);
        vm.expectRevert(TroyMintPool.StalePrice.selector);
        lp.deposit(1_000e6);
    }

    /// The classic share-price attack: deposit 1 unit, donate a large amount straight to the
    /// vault so 1 share is worth a fortune, then the next depositor's shares round to almost
    /// nothing. The virtual offset makes the attacker lose most of the donation instead.
    function test_donation_attack_loses_money() public {
        Donator d = new Donator(manager);
        usdc.mint(address(d), 10_000e6);
        vm.prank(alice);
        uint256 sa = lp.deposit(1);
        d.donate(address(usdc), address(lp), 10_000e6); // claims straight into the vault
        vm.prank(bob);
        uint256 sb = lp.deposit(10_000e6);
        assertGt(sb, 0);
        uint256 bobOut = lp.previewWithdrawFor(sb);
        uint256 aliceOut = lp.previewWithdrawFor(sa);
        // bob keeps essentially all of his deposit; the attacker loses money on the attempt
        assertGe(bobOut, 10_000e6 * 9_999 / 10_000);
        assertLt(aliceOut, 10_000e6 + 1);          // gets back less than donation + deposit
        assertLe(aliceOut, 10_000e6 * 6_000 / 10_000); // in fact loses about half
    }

    /// With no trading, nobody can withdraw more than they put in, in any order.
    function testFuzz_no_free_money_without_trades(uint96 a, uint96 b, bool bobFirst) public {
        uint256 da = bound(a, 1, 500_000e6);
        uint256 db = bound(b, 1, 500_000e6);
        vm.prank(alice);
        uint256 sa = lp.deposit(da);
        vm.prank(bob);
        uint256 sb = lp.deposit(db);
        uint256 oa;
        uint256 ob;
        if (bobFirst) {
            vm.prank(bob); ob = lp.withdraw(sb, bob);
            vm.prank(alice); oa = lp.withdraw(sa, alice);
        } else {
            vm.prank(alice); oa = lp.withdraw(sa, alice);
            vm.prank(bob); ob = lp.withdraw(sb, bob);
        }
        assertLe(oa, da);
        assertLe(ob, db);
    }
}

/// Donates USDC to a vault as ERC-6909 claims, bypassing deposit().
contract Donator is IUnlockCallback {
    IPoolManager immutable pm;
    constructor(IPoolManager _pm) { pm = _pm; }
    function donate(address token, address to, uint256 amt) external {
        pm.unlock(abi.encode(token, to, amt));
    }
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address token, address to, uint256 amt) = abi.decode(data, (address, address, uint256));
        pm.sync(Currency.wrap(token));
        MockERC20(token).transfer(address(pm), amt);
        pm.settle();
        pm.mint(to, Currency.wrap(token).toId(), amt);
        return "";
    }
}
