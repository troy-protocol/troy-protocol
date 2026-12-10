// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TroyMintHook, IMintFeed, IMintToken, IMintVault} from "../../src/mint/TroyMintHook.sol";
import {TroyMintToken} from "../../src/mint/TroyMintToken.sol";
import {TroyMintVault} from "../../src/mint/TroyMintVault.sol";

contract MintFeed is IMintFeed {
    mapping(uint32 => uint64) public px;
    mapping(uint32 => uint40) public at;

    function set(uint32 a, uint64 p) external {
        px[a] = p;
        at[a] = uint40(block.timestamp);
    }

    function markPx(uint32 a) external view returns (uint64) {
        return at[a] != 0 && block.timestamp <= uint256(at[a]) + 60 ? px[a] : 0;
    }
}

/// eNVDA (18 decimals) / USDC (6 decimals) at $150 on the Troy Mint engine.
contract TroyMintHookTest is Test, Deployers {
    uint32 constant NVDA = 110002;
    uint64 constant PX = 150e8;
    uint160 constant FLAGS = uint160((1 << 13) | (1 << 11) | (1 << 7) | (1 << 3));
    // Tue 2026-12-01 15:00 UTC (open) and Sat 2026-12-05 15:00 UTC (closed)
    uint256 constant OPEN_TS = 1796137200;
    uint256 constant CLOSED_TS = 1796482800;

    MintFeed feed;
    TroyMintHook hook;
    TroyMintToken env;
    TroyMintVault vault;
    MockERC20 usdc;

    address troy = makeAddr("troy");
    address treasury = makeAddr("treasury");
    address issuer = makeAddr("issuer");
    PoolSwapTest.TestSettings S = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

    function setUp() public {
        vm.warp(OPEN_TS);
        deployFreshManagerAndRouters();
        feed = new MintFeed();
        feed.set(NVDA, PX);
        usdc = new MockERC20("USDC", "USDC", 6);

        address h = address(FLAGS | (uint160(0x4444) << 144));
        deployCodeTo("TroyMintHook.sol:TroyMintHook", abi.encode(manager, feed, troy, treasury), h);
        hook = TroyMintHook(h);

        env = new TroyMintToken("Elysium NVDA", "eNVDA", h, issuer);
        vault = new TroyMintVault(manager, h, address(usdc), issuer);
        key = _key();
        vm.prank(issuer);
        hook.register(key, IMintVault(address(vault)), IMintToken(address(env)), TroyMintHook.Params(NVDA, 20, 80, 0, 0, 0));
        manager.initialize(key, SQRT_PRICE_1_1);

        // issuer seeds the float with $100k
        usdc.mint(issuer, 100_000e6);
        vm.startPrank(issuer);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(100_000e6);
        vm.stopPrank();

        usdc.mint(address(this), 1_000_000e6);
        usdc.approve(address(swapRouter), type(uint256).max);
        env.approve(address(swapRouter), type(uint256).max);
    }

    function _key() internal view returns (PoolKey memory k) {
        (address a, address b) = address(env) < address(usdc) ? (address(env), address(usdc)) : (address(usdc), address(env));
        k = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(address(hook)));
    }

    function _tokenIs0() internal view returns (bool) {
        return address(env) < address(usdc);
    }

    /// buy: pay USDC (input), receive eNVDA. exactIn: amount is USDC in; else eNVDA out.
    function _buy(uint256 amount, bool exactIn) internal {
        bool z = !_tokenIs0(); // input USDC is currency0 when the token is currency1
        swapRouter.swap(
            key,
            SwapParams(z, exactIn ? -int256(amount) : int256(amount), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1),
            S,
            ""
        );
    }

    function _sell(uint256 amount, bool exactIn) internal {
        bool z = _tokenIs0();
        swapRouter.swap(
            key,
            SwapParams(z, exactIn ? -int256(amount) : int256(amount), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1),
            S,
            ""
        );
    }

    function _claims(address who) internal view returns (uint256) {
        return manager.balanceOf(who, Currency.wrap(address(usdc)).toId());
    }

    // ---------------------------------------------------------------- buys

    function test_buy_exactIn_mints_at_mark_plus_open_spread() public {
        uint256 u0 = usdc.balanceOf(address(this));
        _buy(1_502e6, true); // $1,502 at $150 * 1.002 = $150.30 -> 9.9933... eNVDA
        assertEq(u0 - usdc.balanceOf(address(this)), 1_502e6);
        uint256 got = env.balanceOf(address(this));
        assertApproxEqRel(got, uint256(1_502e6) * 1e12 * 1e4 / (150 * 10_020), 1e10);
        assertEq(env.totalSupply(), got);
        // spread = 1502 - 1502/1.002 ≈ $2.998; Troy 20% ≈ $0.5996
        uint256 spread = 1_502e6 - uint256(1_502e6) * 10_000 / 10_020;
        assertApproxEqAbs(_claims(treasury), spread * 2000 / 10_000, 2);
        assertApproxEqAbs(_claims(address(vault)), 100_000e6 + 1_502e6 - _claims(treasury), 0);
    }

    function test_buy_exactOut_charges_rounded_up() public {
        uint256 u0 = usdc.balanceOf(address(this));
        _buy(10e18, true == false); // 10 eNVDA out
        assertEq(env.balanceOf(address(this)), 10e18);
        assertEq(u0 - usdc.balanceOf(address(this)), 1_503e6); // 10 * 150.30
    }

    function test_closed_market_uses_wider_spread() public {
        vm.warp(CLOSED_TS);
        feed.set(NVDA, PX);
        uint256 u0 = usdc.balanceOf(address(this));
        _buy(10e18, false);
        assertEq(u0 - usdc.balanceOf(address(this)), 1_512e6); // 10 * 150 * 1.008
        assertFalse(hook.isOpen(CLOSED_TS));
        assertTrue(hook.isOpen(OPEN_TS));
    }

    // ---------------------------------------------------------------- sells

    function test_sell_exactIn_pays_mark_minus_spread_and_sweeps() public {
        _buy(10e18, false);
        uint256 u0 = usdc.balanceOf(address(this));
        uint256 v0 = _claims(address(vault));
        uint256 t0 = _claims(treasury);
        _sell(10e18, true);
        assertEq(usdc.balanceOf(address(this)) - u0, 1_497e6); // 10 * 149.70
        // spread on the sell = 1500 - 1497 = $3; Troy 20% = $0.60 out of the vault
        assertEq(_claims(treasury) - t0, 0.6e6);
        assertEq(v0 - _claims(address(vault)), 1_497e6 + 0.6e6);
        // sold tokens wait as claims until sweep
        assertEq(hook.pendingBurn(address(env)), 10e18);
        assertEq(hook.outstanding(IMintToken(address(env))), 0);
        hook.sweep(address(env));
        assertEq(env.totalSupply(), 0);
        assertEq(hook.pendingBurn(address(env)), 0);
    }

    function test_sell_exactOut() public {
        _buy(10e18, false);
        uint256 e0 = env.balanceOf(address(this));
        _sell(749e6, true == false); // want $749 out at $149.70 -> 5.00334 eNVDA in, rounded up
        uint256 spent = e0 - env.balanceOf(address(this));
        assertApproxEqRel(spent, uint256(749e6) * 1e12 * 1e4 / (150 * 9_980), 1e10);
        assertGe(spent * 150 * 9_980 / 1e4 / 1e12, 749e6 - 1);
    }

    function test_round_trip_never_profits_the_trader() public {
        uint256 u0 = usdc.balanceOf(address(this));
        _buy(5_000e6, true);
        _sell(env.balanceOf(address(this)), true);
        assertLt(usdc.balanceOf(address(this)), u0);
    }

    // ---------------------------------------------------------------- guards

    function test_stale_price_reverts() public {
        vm.warp(block.timestamp + 61);
        vm.expectRevert();
        _buy(100e6, true);
    }

    function test_caps() public {
        vm.prank(issuer);
        hook.setParams(key, 20, 80, 1_000e6, 1_500e6, 12e18);
        vm.expectRevert(); // single swap over $1,000
        _buy(1_100e6, true);
        _buy(900e6, true);
        vm.expectRevert(); // block total over $1,500
        _buy(900e6, true);
        vm.roll(block.number + 1);
        _buy(900e6, true);
        vm.roll(block.number + 1);
        vm.expectRevert(); // supply over 12 eNVDA (already ~11.98)
        _buy(10e6, true);
    }

    function test_pause_by_issuer_and_troy() public {
        vm.prank(issuer);
        hook.setPaused(key, true);
        vm.expectRevert();
        _buy(100e6, true);
        vm.prank(troy);
        hook.setPaused(key, false);
        _buy(100e6, true);
        vm.prank(makeAddr("x"));
        vm.expectRevert(TroyMintHook.NotIssuer.selector);
        hook.setPaused(key, true);
    }

    function test_sell_reverts_when_vault_float_is_short() public {
        _buy(10e18, false);
        uint256 all = vault.balance();
        vm.prank(issuer);
        vault.withdraw(issuer, all); // issuer pulls everything to hedge
        assertEq(usdc.balanceOf(issuer), all);
        vm.expectRevert();
        _sell(1e18, true);
    }

    function test_no_liquidity_can_be_added() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-60, 60, 1e18, 0), "");
    }

    function test_only_hook_mints_and_vault_access() public {
        vm.expectRevert(TroyMintToken.NotMinter.selector);
        env.mint(address(this), 1);
        vm.expectRevert(TroyMintVault.NotIssuer.selector);
        vault.withdraw(address(this), 1);
    }

    function test_register_rejects_foreign_minter_or_vault() public {
        TroyMintToken t2 = new TroyMintToken("x", "x", address(this), issuer); // minter is not the hook
        TroyMintVault v2 = new TroyMintVault(manager, address(hook), address(usdc), issuer);
        (address a, address b) = address(t2) < address(usdc) ? (address(t2), address(usdc)) : (address(usdc), address(t2));
        PoolKey memory k2 = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(address(hook)));
        vm.prank(issuer);
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.register(k2, IMintVault(address(v2)), IMintToken(address(t2)), TroyMintHook.Params(NVDA, 20, 80, 0, 0, 0));
        // someone else's vault
        TroyMintToken t3 = new TroyMintToken("y", "y", address(hook), issuer);
        (a, b) = address(t3) < address(usdc) ? (address(t3), address(usdc)) : (address(usdc), address(t3));
        PoolKey memory k3 = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(address(hook)));
        vm.prank(makeAddr("mallory"));
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.register(k3, IMintVault(address(v2)), IMintToken(address(t3)), TroyMintHook.Params(NVDA, 20, 80, 0, 0, 0));
    }

    /// A token backs one market only: no second market on another vault or price source.
    function test_register_blocks_second_market_for_same_token() public {
        address mallory = makeAddr("mallory");
        uint32 CHEAP = 999;
        feed.set(CHEAP, 1); // $0.00000001
        TroyMintVault mv = new TroyMintVault(manager, address(hook), address(usdc), mallory);
        (address a, address b) = address(env) < address(usdc) ? (address(env), address(usdc)) : (address(usdc), address(env));
        PoolKey memory k2 = PoolKey(Currency.wrap(a), Currency.wrap(b), 3000, 60, IHooks(address(hook)));
        vm.prank(mallory);
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.register(k2, IMintVault(address(mv)), IMintToken(address(env)), TroyMintHook.Params(CHEAP, 1, 1, 0, 0, 0));
        // not even the token's own issuer can open a second market for it
        TroyMintVault iv = new TroyMintVault(manager, address(hook), address(usdc), issuer);
        vm.prank(issuer);
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.register(k2, IMintVault(address(iv)), IMintToken(address(env)), TroyMintHook.Params(CHEAP, 1, 1, 0, 0, 0));
    }

    /// Only the token's issuer registers its market.
    function test_register_only_token_issuer() public {
        address mallory = makeAddr("mallory");
        TroyMintToken t4 = new TroyMintToken("z", "z", address(hook), issuer);
        TroyMintVault mv = new TroyMintVault(manager, address(hook), address(usdc), mallory);
        (address a, address b) = address(t4) < address(usdc) ? (address(t4), address(usdc)) : (address(usdc), address(t4));
        PoolKey memory k4 = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(address(hook)));
        vm.prank(mallory);
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.register(k4, IMintVault(address(mv)), IMintToken(address(t4)), TroyMintHook.Params(NVDA, 20, 80, 0, 0, 0));
    }

    function test_troy_cut_bounded() public {
        vm.prank(troy);
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.setTroy(treasury, 5001, 870, 1260);
        vm.prank(troy);
        hook.setTroy(treasury, 0, 870, 1260);
        _buy(1_000e6, true);
        assertEq(_claims(treasury), 0);
    }

    function test_quote_view_matches_swap() public {
        (uint256 out,,) = hook.quote(key, true, true, 2_000e6);
        _buy(2_000e6, true);
        assertEq(env.balanceOf(address(this)), out);
    }
}
