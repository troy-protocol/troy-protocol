// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TroyMintHook, IMintFeed, IMintToken, IMintVault} from "../../src/mint/TroyMintHook.sol";
import {TroyMintFactory} from "../../src/mint/TroyMintFactory.sol";
import {TroyMintToken} from "../../src/mint/TroyMintToken.sol";
import {TroyMintVault} from "../../src/mint/TroyMintVault.sol";
import {TroyMintPool, MintPoolTerms} from "../../src/mint/TroyMintPool.sol";
import {MintKit, MintFeed} from "./MintKit.sol";

/// eNVDA (18 decimals) / USDC (6 decimals) at $150 on the Troy Mint engine, backed by a
/// single-issuer vault.
contract TroyMintHookTest is MintKit {
    using PoolIdLibrary for PoolKey;

    TroyMintToken env;
    TroyMintVault vault;

    address issuer = makeAddr("issuer");
    address mallory = makeAddr("mallory");

    function setUp() public {
        _engine();
        _allow(issuer);
        vm.prank(issuer);
        (PoolKey memory k, address t, address v) = hook.createVaultMarket(_listing("eNVDA"));
        (key, env, vault) = (k, TroyMintToken(t), TroyMintVault(v));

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

    /// buy: pay USDC (input), receive eNVDA. exactIn: amount is USDC in; else eNVDA out.
    function _buy(uint256 amount, bool exactIn) internal {
        swapRouter.swap(key, _swapParams(address(env), true, exactIn, amount), S, "");
    }

    function _sell(uint256 amount, bool exactIn) internal {
        swapRouter.swap(key, _swapParams(address(env), false, exactIn, amount), S, "");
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
        _buy(10e18, false); // 10 eNVDA out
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
        _sell(749e6, false); // want $749 out at $149.70 -> 5.00334 eNVDA in, rounded up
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

    function test_no_price_reverts_both_ways() public {
        _buy(1e18, false);
        vm.warp(block.timestamp + 61);
        vm.expectRevert();
        _buy(100e6, true);
        vm.expectRevert();
        _sell(1e18, true);
    }

    function test_caps_limit_buys() public {
        vm.prank(issuer);
        hook.setParams(key, 20, 80, 1_000e6, 1_500e6, 12e18);
        vm.warp(block.timestamp + hook.PARAM_DELAY());
        feed.set(NVDA, PX);
        hook.applyParams(key);
        vm.expectRevert(); // single buy over $1,000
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

    /// The per-swap and per-block caps count buys only. A holder sells any size, in the same
    /// block as other trades, whatever the issuer set.
    function test_sells_pass_at_any_cap_setting() public {
        _buy(60e18, false); // $9,000 of eNVDA held
        uint128[3] memory swapCaps = [uint128(1), 100e6, 0];
        uint128[3] memory blockCaps = [uint128(1), 150e6, 0];
        for (uint256 i; i < 3; i++) {
            vm.prank(issuer);
            hook.setParams(key, 20, 80, swapCaps[i], blockCaps[i], 1); // supply cap of one unit
            if (i == 0) {
                // caps came down: the change waits out its delay before it binds
                vm.warp(block.timestamp + hook.PARAM_DELAY());
                feed.set(NVDA, PX);
                hook.applyParams(key);
            }
            TroyMintHook.Market memory m = hook.market(key.toId());
            assertEq(m.maxSwapQuote, swapCaps[i]);
            if (i < 2) {
                vm.expectRevert();
                _buy(1e18, false); // buys are held by the caps
            }
            uint256 u0 = usdc.balanceOf(address(this));
            _sell(10e18, true); // $1,500 at mark, far above every cap
            _sell(1_000e6, false);
            assertEq(usdc.balanceOf(address(this)) - u0, 1_497e6 + 1_000e6);
        }
    }

    /// A paused market mints nothing. Holders still sell, and a quote for a buy is refused.
    function test_pause_stops_buys_and_leaves_sells_open() public {
        _buy(10e18, false);
        vm.prank(issuer);
        hook.setPaused(key, true);
        vm.expectRevert();
        _buy(100e6, true);
        vm.expectRevert();
        _buy(1e18, false);
        vm.expectRevert(TroyMintHook.MarketPaused.selector);
        hook.quote(key, true, true, 100e6);
        uint256 u0 = usdc.balanceOf(address(this));
        _sell(4e18, true);
        _sell(149.7e6, false);
        assertEq(usdc.balanceOf(address(this)) - u0, 4 * 149.7e6 + 149.7e6);
        // Troy pauses and resumes too; nobody else does
        vm.prank(troy);
        hook.setPaused(key, false);
        _buy(100e6, true);
        vm.prank(troy);
        hook.setPaused(key, true);
        vm.expectRevert();
        _buy(100e6, true);
        _sell(env.balanceOf(address(this)), true);
        vm.prank(mallory);
        vm.expectRevert(TroyMintHook.NotIssuer.selector);
        hook.setPaused(key, false);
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

    function test_only_hook_mints_and_only_issuer_draws_on_the_vault() public {
        vm.expectRevert(TroyMintToken.NotMinter.selector);
        env.mint(address(this), 1);
        vm.prank(issuer);
        vm.expectRevert(TroyMintToken.NotMinter.selector);
        env.burn(address(this), 1);
        vm.expectRevert(TroyMintVault.NotIssuer.selector);
        vault.withdraw(address(this), 1);
        vm.prank(troy);
        vm.expectRevert(TroyMintVault.NotIssuer.selector);
        vault.withdraw(troy, 1);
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

    // -------------------------------------------------------------- creation

    /// One call deploys the token and the vault, records the market and initialises the pool.
    function test_creation_wires_everything_to_the_hook() public view {
        TroyMintFactory f = hook.factory();
        assertEq(f.hook(), address(hook));
        assertEq(env.minter(), address(hook));
        assertEq(env.name(), "Elysium eNVDA");
        assertEq(env.symbol(), "eNVDA");
        assertEq(address(vault.pm()), address(manager));
        assertEq(vault.hook(), address(hook));
        assertEq(vault.quote(), address(usdc));
        assertEq(vault.issuer(), issuer);
        assertTrue(manager.isOperator(address(vault), address(hook)));
        assertEq(hook.vaultOf(address(env)), address(vault));
        assertEq(hook.issuerOf(address(vault)), issuer);
        TroyMintHook.Market memory m = hook.market(key.toId());
        assertTrue(m.set);
        assertFalse(m.pooled);
        assertEq(m.vault, address(vault));
        assertEq(address(m.token), address(env));
        assertEq(m.asset, NVDA);
        assertEq(m.tokenIs0, address(env) < address(usdc));
        assertEq(m.tokenDec, 18);
        assertEq(m.quoteDec, 6);
        assertEq(m.maxSupply, NO_CAP);
        // the key is the hook's own: token and quote in order, fee 0, spacing 60
        PoolKey memory want = _keyFor(address(env), 0, 60);
        assertEq(PoolId.unwrap(key.toId()), PoolId.unwrap(want.toId()));
    }

    function test_pool_market_carries_the_hooks_manager_and_feed() public {
        vm.prank(issuer);
        (PoolKey memory k, address t, address p) = hook.createPoolMarket(_listing("eTSLA"), MintPoolTerms(12_500, 1 hours, 35));
        TroyMintPool lp = TroyMintPool(p);
        assertEq(address(lp.pm()), address(manager));
        assertEq(address(lp.pm()), address(hook.poolManager()));
        assertEq(address(lp.feed()), address(feed));
        assertEq(address(lp.feed()), address(hook.feed()));
        assertEq(lp.hook(), address(hook));
        assertEq(lp.token(), t);
        assertEq(lp.quote(), address(usdc));
        assertEq(lp.asset(), NVDA);
        assertEq(lp.issuer(), issuer);
        assertEq(lp.minCoverageBps(), 12_500);
        assertEq(lp.delay(), 1 hours);
        assertEq(lp.feeBps(), 35);
        assertEq(lp.name(), "Troy Mint eTSLA LP");
        assertEq(lp.symbol(), "tmLP-eTSLA");
        assertEq(TroyMintToken(t).minter(), address(hook));
        assertTrue(manager.isOperator(p, address(hook)));
        assertEq(hook.vaultOf(t), p);
        TroyMintHook.Market memory m = hook.market(k.toId());
        assertTrue(m.set && m.pooled);
        assertEq(m.vault, p);
    }

    /// The owner alone creates markets at launch. It opens creation to an issuer, and closes
    /// it again, with one call each.
    function test_only_listed_creators() public {
        TroyMintHook.Listing memory l = _listing("eTSLA");
        vm.prank(mallory);
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        hook.createVaultMarket(l);
        vm.prank(mallory);
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        hook.createPoolMarket(l, _terms());
        assertFalse(hook.creators(troy)); // the owner needs no entry
        vm.prank(troy);
        hook.createPoolMarket(l, _terms());

        vm.prank(mallory);
        vm.expectRevert(TroyMintHook.NotOwner.selector);
        hook.setCreator(mallory, true);
        _allow(mallory);
        vm.prank(mallory);
        hook.createVaultMarket(l);
        vm.prank(troy);
        hook.setCreator(mallory, false);
        vm.prank(mallory);
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        hook.createVaultMarket(l);
    }

    /// An issuer picks the quote token and the oracle asset from the owner's lists only.
    function test_only_listed_quotes_and_assets() public {
        MockERC20 own = new MockERC20("Mine", "MINE", 6);
        TroyMintHook.Listing memory l = _listing("eTSLA");
        l.quote = address(own);
        vm.startPrank(issuer);
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        hook.createVaultMarket(l);
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        hook.createPoolMarket(l, _terms());
        l = _listing("eTSLA");
        l.asset = 999; // a thin asset nobody listed
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        hook.createVaultMarket(l);
        vm.expectRevert(TroyMintHook.NotOwner.selector);
        hook.setQuote(address(own), true);
        vm.expectRevert(TroyMintHook.NotOwner.selector);
        hook.setAsset(999, true);
        vm.stopPrank();

        vm.startPrank(troy);
        hook.setAsset(999, true);
        hook.setQuote(address(own), true);
        vm.stopPrank();
        l.quote = address(own);
        vm.prank(issuer);
        (, address t,) = hook.createVaultMarket(l);
        // delisting stops new markets and leaves open ones alone
        vm.prank(troy);
        hook.setAsset(999, false);
        vm.prank(issuer);
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        hook.createVaultMarket(l);
        assertTrue(hook.vaultOf(t) != address(0));
    }

    function test_creation_checks_terms() public {
        vm.startPrank(issuer);
        TroyMintHook.Listing memory l = _listing("eTSLA");
        l.maxSupply = 0; // a supply cap is required
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.createVaultMarket(l);
        l = _listing("eTSLA");
        l.openBps = 0;
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.createVaultMarket(l);
        l = _listing("eTSLA");
        l.closedBps = 501;
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.createVaultMarket(l);
        l = _listing("eTSLA");
        // the pool's hard limits: coverage 110%..300%, delay 5 minutes..7 days, fee up to 1%
        MintPoolTerms[6] memory bad = [
            MintPoolTerms(10_999, DELAY, FEE),
            MintPoolTerms(30_001, DELAY, FEE),
            MintPoolTerms(11_000, 5 minutes - 1, FEE),
            MintPoolTerms(11_000, 7 days + 1, FEE),
            MintPoolTerms(11_000, DELAY, 101),
            MintPoolTerms(0, 0, 0)
        ];
        for (uint256 i; i < bad.length; i++) {
            vm.expectRevert(TroyMintPool.BadConfig.selector);
            hook.createPoolMarket(l, bad[i]);
        }
        hook.createPoolMarket(l, MintPoolTerms(30_000, 7 days, 100));
        hook.createPoolMarket(l, MintPoolTerms(11_000, 5 minutes, 0));
        vm.stopPrank();
    }

    /// Two markets never share a token or a vault: each creation deploys its own pair.
    function test_every_market_gets_its_own_token_and_vault() public {
        vm.startPrank(issuer);
        (PoolKey memory k1, address t1, address v1) = hook.createVaultMarket(_listing("eNVDA"));
        (PoolKey memory k2, address t2, address v2) = hook.createPoolMarket(_listing("eNVDA"), _terms());
        vm.stopPrank();
        assertTrue(t1 != t2 && t1 != address(env) && t2 != address(env));
        assertTrue(v1 != v2 && v1 != address(vault) && v2 != address(vault));
        assertTrue(PoolId.unwrap(k1.toId()) != PoolId.unwrap(k2.toId()));
        assertEq(hook.vaultOf(t1), v1);
        assertEq(hook.vaultOf(t2), v2);
        assertEq(hook.vaultOf(address(env)), address(vault));
    }

    // --------------------------------------- nothing foreign reaches the books

    /// The factory answers the hook alone: nobody can have it deploy a token or a vault.
    function test_factory_deploys_for_the_hook_only() public {
        TroyMintFactory f = hook.factory();
        address[3] memory callers = [mallory, issuer, troy];
        for (uint256 i; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(TroyMintFactory.NotHook.selector);
            f.deploy("x", "x", address(usdc), NVDA, true, _terms());
            vm.prank(callers[i]);
            vm.expectRevert(TroyMintFactory.NotHook.selector);
            f.deploy("x", "x", address(usdc), NVDA, false, _terms());
        }
    }

    /// The hook has no entry point that takes a token or a vault: the call shapes that used
    /// to carry them reach nothing.
    function test_hook_takes_no_token_or_vault_address() public {
        TroyMintToken t = new TroyMintToken("x", "x", address(hook));
        TroyMintVault v = new TroyMintVault(address(hook), address(usdc));
        PoolKey memory k = _keyFor(address(t), 0, 60);
        bytes[4] memory shapes = [
            abi.encodeWithSignature(
                "register((address,address,uint24,int24,address),address,address,(uint32,uint16,uint16,uint128,uint128,uint128))",
                k, address(v), address(t), NVDA, uint16(20), uint16(80), uint128(0), uint128(0), NO_CAP
            ),
            abi.encodeWithSignature("register(address,address)", address(t), address(v)),
            abi.encodeWithSignature("createVaultMarket(address,address)", address(t), address(v)),
            abi.encodeWithSignature("setVault(address,address)", address(t), address(v))
        ];
        address[3] memory callers = [mallory, issuer, troy];
        for (uint256 c; c < callers.length; c++) {
            for (uint256 i; i < shapes.length; i++) {
                vm.prank(callers[c]);
                (bool ok,) = address(hook).call(shapes[i]);
                assertFalse(ok);
            }
        }
        assertEq(hook.vaultOf(address(t)), address(0));
        assertEq(hook.issuerOf(address(v)), address(0));
        assertFalse(hook.market(k.toId()).set);
    }

    /// A token and a vault built by hand around the real hook are not a market: the pool
    /// cannot be initialised, nothing swaps, and the vault has no issuer to pay.
    function test_hand_built_token_and_vault_are_not_a_market() public {
        vm.startPrank(issuer); // even a listed creator
        TroyMintToken t = new TroyMintToken("Elysium TSLA", "eTSLA", address(hook));
        TroyMintVault v = new TroyMintVault(address(hook), address(usdc));
        usdc.approve(address(v), type(uint256).max);
        vm.stopPrank();
        PoolKey memory k = _keyFor(address(t), 0, 60);
        address[3] memory callers = [mallory, issuer, troy];
        for (uint256 i; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert();
            manager.initialize(k, SQRT_PRICE_1_1);
        }
        t.approve(address(swapRouter), type(uint256).max);
        vm.expectRevert();
        swapRouter.swap(k, _swapParams(address(t), true, true, 100e6), S, "");
        assertEq(t.totalSupply(), 0);
        assertEq(v.issuer(), address(0));
        vm.prank(issuer);
        vm.expectRevert(TroyMintVault.NotIssuer.selector);
        v.withdraw(issuer, 1);
        vm.prank(issuer);
        vm.expectRevert(TroyMintHook.NotRegistered.selector);
        hook.setParams(k, 20, 80, 0, 0, NO_CAP);
        vm.prank(issuer);
        vm.expectRevert(TroyMintHook.NotIssuer.selector);
        hook.setIssuer(k, issuer);
        vm.prank(troy);
        vm.expectRevert(TroyMintHook.NotRegistered.selector);
        hook.setPaused(k, true);
    }

    /// A pool built by hand for a real market's token takes no deposits, and one built on a
    /// stand-in for the hook is unknown to the real one.
    function test_hand_built_pool_takes_no_deposits() public {
        vm.prank(issuer);
        (, address t, address real) = hook.createPoolMarket(_listing("eTSLA"), _terms());
        TroyMintPool twin = new TroyMintPool(address(hook), address(usdc), t, NVDA, _terms(), "Troy Mint eTSLA LP", "tmLP-eTSLA");
        usdc.approve(address(twin), type(uint256).max);
        vm.expectRevert(TroyMintPool.NotMarketVault.selector);
        twin.requestDeposit(1_000e6);
        assertEq(hook.vaultOf(t), real);
        // the hook reports swaps to the market's pool only, and a pool listens to its hook only
        vm.expectRevert(TroyMintPool.NotHook.selector);
        twin.onBuy(1e6, 0);
        vm.expectRevert(TroyMintPool.NotHook.selector);
        TroyMintPool(real).onBuy(1_000_000e6, 0);
        vm.expectRevert(TroyMintPool.NotHook.selector);
        TroyMintPool(real).onSell(1);
        vm.prank(issuer);
        vm.expectRevert(TroyMintPool.NotHook.selector);
        TroyMintPool(real).onBuy(1_000_000e6, 0);
    }

    /// Only the hook initialises a pool on itself: a second key for a market's token, with
    /// another fee or spacing, cannot be opened by anyone, before or after.
    function test_nobody_else_initialises_a_pool_on_the_hook() public {
        PoolKey[3] memory ks = [_keyFor(address(env), 3000, 60), _keyFor(address(env), 0, 10), key];
        address[3] memory callers = [mallory, issuer, troy];
        for (uint256 c; c < callers.length; c++) {
            for (uint256 i; i < ks.length; i++) {
                vm.prank(callers[c]);
                vm.expectRevert();
                manager.initialize(ks[i], SQRT_PRICE_1_1);
            }
        }
        vm.expectRevert();
        swapRouter.swap(ks[0], _swapParams(address(env), true, true, 100e6), S, "");
        assertEq(env.totalSupply(), 0);
    }

    // ------------------------------------------------------ changing the terms

    /// A wider spread or a lower cap waits PARAM_DELAY; anyone puts it into effect afterwards.
    function test_worse_terms_wait_for_the_delay() public {
        PoolId id = key.toId();
        uint256 t0 = block.timestamp;
        vm.prank(issuer);
        uint256 eta = hook.setParams(key, 50, 80, 0, 0, NO_CAP); // open spread 0.2% -> 0.5%
        assertEq(eta, t0 + 1 days);
        assertEq(hook.market(id).openBps, 20);
        (uint16 qOpen,, uint40 qEta,,,) = hook.pendingParams(id);
        assertEq(qOpen, 50);
        assertEq(qEta, eta);
        _buy(10e18, false);
        assertEq(usdc.balanceOf(address(this)), 1_000_000e6 - 1_503e6); // still 0.2%

        vm.expectRevert(TroyMintHook.NotReady.selector);
        hook.applyParams(key);
        vm.warp(eta - 1);
        vm.expectRevert(TroyMintHook.NotReady.selector);
        hook.applyParams(key);
        vm.warp(eta);
        feed.set(NVDA, PX);
        vm.prank(mallory);
        hook.applyParams(key);
        assertEq(hook.market(id).openBps, 50);
        (,, qEta,,,) = hook.pendingParams(id);
        assertEq(qEta, 0);
        vm.expectRevert(TroyMintHook.NotReady.selector);
        hook.applyParams(key);
        uint256 u0 = usdc.balanceOf(address(this));
        _sell(10e18, true);
        assertEq(usdc.balanceOf(address(this)) - u0, 1_492.5e6); // 10 * 150 * 0.995
    }

    function test_each_worse_term_is_delayed_and_each_better_one_is_not() public {
        PoolId id = key.toId();
        vm.startPrank(issuer);
        // start from caps that can move both ways
        assertEq(hook.setParams(key, 20, 80, 0, 0, NO_CAP), 0);
        assertGt(hook.setParams(key, 20, 80, 1_000e6, 5_000e6, 100e18), 0);
        vm.warp(block.timestamp + 1 days);
        hook.applyParams(key);

        // worse in any one term: queued
        assertGt(hook.setParams(key, 21, 80, 1_000e6, 5_000e6, 100e18), 0); // open spread up
        assertGt(hook.setParams(key, 20, 81, 1_000e6, 5_000e6, 100e18), 0); // closed spread up
        assertGt(hook.setParams(key, 20, 80, 999e6, 5_000e6, 100e18), 0);   // swap cap down
        assertGt(hook.setParams(key, 20, 80, 1_000e6, 4_999e6, 100e18), 0); // block cap down
        assertGt(hook.setParams(key, 20, 80, 1_000e6, 5_000e6, 99e18), 0);  // supply cap down
        assertGt(hook.setParams(key, 10, 40, 0, 0, 99e18), 0);              // better but for one term
        TroyMintHook.Market memory m = hook.market(id);
        assertEq(m.openBps, 20);
        assertEq(m.closedBps, 80);
        assertEq(m.maxSwapQuote, 1_000e6);
        assertEq(m.maxBlockQuote, 5_000e6);
        assertEq(m.maxSupply, 100e18);

        // the same or better in every term: at once, and whatever was queued is dropped
        assertEq(hook.setParams(key, 10, 40, 2_000e6, 0, 200e18), 0);
        m = hook.market(id);
        assertEq(m.openBps, 10);
        assertEq(m.closedBps, 40);
        assertEq(m.maxSwapQuote, 2_000e6);
        assertEq(m.maxBlockQuote, 0);
        assertEq(m.maxSupply, 200e18);
        (,, uint40 qEta,,,) = hook.pendingParams(id);
        assertEq(qEta, 0);
        // a cap where there was none is a lower cap
        assertGt(hook.setParams(key, 10, 40, 2_000e6, 1e30, 200e18), 0);
        // asking again restarts the wait
        vm.warp(block.timestamp + 1 days - 1);
        uint256 eta = hook.setParams(key, 10, 40, 2_000e6, 1e29, 200e18);
        assertEq(eta, block.timestamp + 1 days);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(TroyMintHook.NotReady.selector);
        hook.applyParams(key);
        // bounds hold for queued and immediate changes alike
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.setParams(key, 10, 501, 0, 0, 200e18);
        vm.expectRevert(TroyMintHook.BadMarket.selector);
        hook.setParams(key, 10, 40, 0, 0, 0);
        vm.stopPrank();

        address[2] memory others = [mallory, troy];
        for (uint256 i; i < 2; i++) {
            vm.prank(others[i]);
            vm.expectRevert(TroyMintHook.NotIssuer.selector);
            hook.setParams(key, 1, 1, 0, 0, NO_CAP);
        }
    }

    /// Pause is immediate even while a change of terms is waiting.
    function test_pause_is_immediate() public {
        vm.startPrank(issuer);
        hook.setParams(key, 500, 500, 1, 1, 1);
        hook.setPaused(key, true);
        vm.stopPrank();
        assertTrue(hook.market(key.toId()).paused);
        vm.expectRevert();
        _buy(100e6, true);
    }

    /// The issuer hands the market on, only to an address that may create markets.
    function test_issuer_handover() public {
        vm.prank(mallory);
        vm.expectRevert(TroyMintHook.NotIssuer.selector);
        hook.setIssuer(key, mallory);
        vm.prank(troy);
        vm.expectRevert(TroyMintHook.NotIssuer.selector);
        hook.setIssuer(key, troy);
        vm.prank(issuer);
        vm.expectRevert(TroyMintHook.NotAllowed.selector);
        hook.setIssuer(key, mallory);
        address next = makeAddr("next");
        _allow(next);
        vm.prank(issuer);
        hook.setIssuer(key, next);
        assertEq(vault.issuer(), next);
        vm.prank(issuer);
        vm.expectRevert(TroyMintVault.NotIssuer.selector);
        vault.withdraw(issuer, 1);
        vm.prank(issuer);
        vm.expectRevert(TroyMintHook.NotIssuer.selector);
        hook.setParams(key, 20, 80, 0, 0, NO_CAP);
        vm.prank(next);
        vault.withdraw(next, 1e6);
        assertEq(usdc.balanceOf(next), 1e6);
    }
}
