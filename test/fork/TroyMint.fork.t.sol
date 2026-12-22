// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {TroyMintHook, IMintFeed, IMintToken, IMintVault} from "../../src/mint/TroyMintHook.sol";
import {TroyMintToken} from "../../src/mint/TroyMintToken.sol";
import {TroyMintPool, MintPoolTerms} from "../../src/mint/TroyMintPool.sol";
import {TroyMintRouter} from "../../src/mint/TroyMintRouter.sol";

/// The Troy Mint engine on a fork of Elysium mainnet: the real Uniswap v4 PoolManager, the real
/// Troy Oracle (live xyz:NVDA mark) and real USDC. Run:
///   forge test --match-contract TroyMintFork --fork-url https://rpc.elysium.kinetiq.xyz -vv
contract TroyMintFork is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant FEED = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    uint32 constant NVDA = 110002;
    uint160 constant FLAGS = uint160((1 << 13) | (1 << 11) | (1 << 7) | (1 << 3));

    TroyMintHook hook;
    TroyMintToken env;
    TroyMintPool lp;
    PoolSwapTest router;
    PoolKey key;
    address treasury = makeAddr("treasury");
    address builder = makeAddr("builder");
    address alice = makeAddr("alice");
    address trader = makeAddr("trader");
    PoolSwapTest.TestSettings S = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
    uint64 mark;

    function setUp() public {
        vm.createSelectFork("https://rpc.elysium.kinetiq.xyz");
        mark = IMintFeed(FEED).markPx(NVDA);
        if (mark == 0) {
            console.log("Troy Oracle NVDA tick is stale at this block: skipping");
            vm.skip(true);
        }
        address h = address(FLAGS | (uint160(0x7777) << 144));
        deployCodeTo("TroyMintHook.sol:TroyMintHook", abi.encode(PM, FEED, makeAddr("troy"), treasury), h);
        hook = TroyMintHook(h);
        // Troy lists USDC, xyz:NVDA and the builder; the hook deploys the token and the pool
        vm.startPrank(makeAddr("troy"));
        hook.setQuote(USDC, true);
        hook.setAsset(NVDA, true);
        hook.setCreator(builder, true);
        vm.stopPrank();
        vm.prank(builder);
        // launch caps from the recommendation: $50k outstanding, ~2% / 5% of a $20k pool per buy / block
        (PoolKey memory k, address t, address p) = hook.createPoolMarket(
            TroyMintHook.Listing(
                "Elysium NVDA", "eNVDA", NVDA, USDC, 20, 80, 400e6, 1_000e6,
                uint128(uint256(50_000e6) * 1e12 * 1e8 / (uint256(mark) * 1e6) * 1e6)
            ),
            MintPoolTerms(11_000, 15 minutes, 20)
        );
        (key, env, lp) = (k, TroyMintToken(t), TroyMintPool(p));
        assertEq(address(lp.pm()), address(PM));
        assertEq(address(lp.feed()), FEED);
        router = new PoolSwapTest(PM);

        deal(USDC, alice, 20_000e6);
        deal(USDC, trader, 5_000e6);
        vm.prank(alice);
        IERC20(USDC).approve(address(lp), type(uint256).max);
        vm.startPrank(trader);
        IERC20(USDC).approve(address(router), type(uint256).max);
        env.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.prank(alice);
        lp.requestDeposit(20_000e6);
        // the pool turns a deposit into shares 15 minutes later; the fork has no pushes after
        // its block, so the live mark read above is held for the rest of the test
        vm.warp(block.timestamp + 15 minutes);
        vm.mockCall(FEED, abi.encodeWithSelector(IMintFeed.markPx.selector, NVDA), abi.encode(mark));
        lp.claimDeposit(alice);
    }

    function _trade(bool buy, uint256 amount) internal {
        bool tokenIs0 = address(env) < USDC;
        bool z = buy ? !tokenIs0 : tokenIs0;
        vm.prank(trader);
        router.swap(key, SwapParams(z, -int256(amount), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), S, "");
    }

    function test_fork_buy_and_sell_at_live_oracle_price() public {
        uint16 s = hook.isOpen(block.timestamp) ? 20 : 80;
        console.log("live NVDA mark (1e8):", mark);
        console.log("market open:", hook.isOpen(block.timestamp));

        _trade(true, 300e6);
        uint256 got = env.balanceOf(trader);
        uint256 want = uint256(300e6) * 1e12 * 1e8 * 1e4 / (uint256(mark) * (10_000 + s));
        assertApproxEqAbs(got, want, 1e6);
        console.log("bought eNVDA (1e18):", got);

        uint256 u0 = IERC20(USDC).balanceOf(trader);
        _trade(false, got);
        uint256 back = IERC20(USDC).balanceOf(trader) - u0;
        console.log("sold back for USDC (1e6):", back);
        assertLt(back, 300e6);                     // the round trip pays two spreads
        assertGt(back, uint256(300e6) * (10_000 - 3 * uint256(s)) / 10_000);

        hook.sweep(address(env));
        assertEq(env.totalSupply(), 0);
        assertGt(uint256(lp.nav()), 20_000e6);      // depositors kept the spread
        assertGt(PM.balanceOf(treasury, Currency.wrap(USDC).toId()), 0); // Troy's cut
        console.log("pool NAV after round trip (1e6):", uint256(lp.nav()));
    }

    function test_fork_caps_hold() public {
        vm.expectRevert(); // over the $400 per-buy cap
        _trade(true, 450e6);
        _trade(true, 390e6);
        _trade(true, 390e6);
        vm.expectRevert(); // over the $1,000 per-block cap
        _trade(true, 390e6);
        _trade(false, env.balanceOf(trader)); // a sell of ~$780 passes both caps
    }

    function test_fork_real_usdc_settles_through_real_pool_manager() public {
        uint256 pmBefore = IERC20(USDC).balanceOf(address(PM));
        _trade(true, 100e6);
        // the trader's USDC sits in the PoolManager as the pool's claims, not in the hook
        assertEq(IERC20(USDC).balanceOf(address(PM)) - pmBefore, 100e6);
        assertEq(IERC20(USDC).balanceOf(address(hook)), 0);
    }

    function test_fork_mint_router_round_trip() public {
        TroyMintRouter r = new TroyMintRouter(PM);
        bool tokenIs0 = address(env) < USDC;
        vm.startPrank(trader);
        IERC20(USDC).approve(address(r), type(uint256).max);
        env.approve(address(r), type(uint256).max);
        uint256 got = r.swapExactIn(key, !tokenIs0, 50e6, 1, trader);
        assertEq(env.balanceOf(trader), got);
        vm.expectRevert(); // minimum output enforced
        r.swapExactIn(key, tokenIs0, got, 50e6, trader);
        uint256 back = r.swapExactIn(key, tokenIs0, got, 49e6, trader);
        vm.stopPrank();
        assertGt(back, 49e6);
        assertEq(IERC20(USDC).balanceOf(address(r)), 0);
        assertEq(env.balanceOf(address(r)), 0);
    }
}
