// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

import {TroyOrders} from "../../../src/orders/TroyOrders.sol";
import {IPriceSource} from "../../../src/orders/IPriceSource.sol";
import {OracleSource, ITroyFeed} from "../../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../../src/orders/PoolTwapSource.sol";
import {PriceHistory} from "../../../src/oracle/PriceHistory.sol";
import {MockHyperCoreReader} from "../../../src/oracle/MockHyperCoreReader.sol";

/// @notice Troy Orders on a fork of Elysium mainnet (chain 99901), pinned to a block where the
///         deployed Troy Oracle feed is fresh. TroyOrders, the two adapters and PriceHistory are
///         deployed on the fork; the PoolManager, the pools, their hooks, the tokens and the
///         PoseidonFeed are the live ones.
///
///         export ELYSIUM_RPC_URL=...   (never committed; the tests skip without it)
///         forge test --out out-orders --cache-path cache-orders --match-path 'test/orders/fork/*' -vv
contract TroyOrdersFork is Test {
    using StateLibrary for IPoolManager;

    uint256 constant FORK_BLOCK = 20_041_970;

    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a; // 18 dec
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65; // 6 dec
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address constant HERMES = 0x2378c8F9c005c3F46545779E6219f37A4F9220c0;
    address constant FEED = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22; // Troy Oracle (PoseidonFeed)
    uint32 constant HYPE_ASSET = 159;
    uint32 constant WINDOW = 600;

    TroyOrders orders;
    OracleSource oracleSrc;
    PoolTwapSource twapSrc;
    PriceHistory history;

    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");

    PoolKey montraTroy; // Montra's own TROY/HYPE pool, dynamic fee, Montra hook
    PoolKey hermesTroy; // Troy's Hermes sister pool of the same pair
    PoolKey hypeUsdc; // hookless HYPE/USDC 0.30%

    function setUp() public {
        string memory rpc = vm.envOr("ELYSIUM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, FORK_BLOCK);

        montraTroy = PoolKey(Currency.wrap(address(0)), Currency.wrap(TROY), 8388608, 200, IHooks(MONTRA_HOOK));
        hermesTroy = PoolKey(Currency.wrap(address(0)), Currency.wrap(TROY), 3000, 60, IHooks(HERMES));
        hypeUsdc = PoolKey(Currency.wrap(address(0)), Currency.wrap(USDC), 3000, 60, IHooks(address(0)));

        history = new PriceHistory(new MockHyperCoreReader(), PM, 60);
        oracleSrc = new OracleSource(ITroyFeed(FEED));
        twapSrc = new PoolTwapSource(history, WINDOW, 60);
        orders = new TroyOrders(PM, admin, treasury);
        vm.startPrank(admin);
        orders.setKeeper(keeper, true);
        orders.setSource(oracleSrc, true);
        orders.setSource(twapSrc, true);
        vm.stopPrank();

        vm.deal(alice, 1000 ether);
        deal(TROY, alice, 10_000_000 ether);
        deal(USDC, alice, 100_000e6);
        vm.startPrank(alice);
        IERC20(TROY).approve(address(orders), type(uint256).max);
        IERC20(USDC).approve(address(orders), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------- helpers

    function _params(PoolKey memory k, bool z, TroyOrders.Kind kind, uint128 amt, uint256 trig, IPriceSource src, bytes32 sp, uint16 slip)
        internal
        view
        returns (TroyOrders.PlaceParams memory)
    {
        return TroyOrders.PlaceParams({
            key: k,
            zeroForOne: z,
            kind: kind,
            amountIn: amt,
            triggerPx: trig,
            source: src,
            sourceParams: sp,
            maxSlippageBps: slip,
            maxPriceAge: 60,
            expiry: uint40(block.timestamp + 7 days)
        });
    }

    /// A capped feed for `k`, poked every 30 s across a full window (the pool does not move on a fork).
    function _feedFor(PoolKey memory k) internal returns (bytes32 id) {
        id = history.createPoolFeedWith(k, 10, 500, 64);
        for (uint256 t; t < WINDOW + 60; t += 30) {
            vm.warp(block.timestamp + 30);
            history.poke(id);
        }
    }

    function _exec(uint256 id) internal returns (uint256 out, uint256 gasUsed) {
        vm.prank(keeper);
        uint256 g = gasleft();
        out = orders.execute(id);
        gasUsed = g - gasleft();
    }

    function _report(string memory what, uint256 id, uint256 out, uint256 gasUsed, uint256 fair) internal pure {
        console.log(what);
        console.log("  order id / execute gas:", id, gasUsed);
        console.log("  owner got / source-fair:", out, fair);
        // negative = the pool paid more than the source price implies
        console.log("  shortfall vs source, bps (pool fee + hook + 10 bps protocol + impact):");
        console.logInt((int256(fair) - int256(out)) * 10_000 / int256(fair));
    }

    struct Run {
        bytes32 feedId;
        uint256 px;
        uint128 troyIn;
        uint256 idle;
        uint256 stop;
        uint256 buy;
    }

    function _placeThree(PoolKey memory k, uint128 hypeIn, uint16 slip) internal returns (Run memory r) {
        r.feedId = _feedFor(k);
        (r.px,) = twapSrc.price(k, r.feedId); // TROY per HYPE, 1e18
        r.troyIn = uint128(uint256(hypeIn) * r.px / 1e18);
        vm.startPrank(alice);
        // not triggered: a stop that needs TROY another 10% cheaper
        r.idle = orders.place(_params(k, false, TroyOrders.Kind.STOP_LOSS, r.troyIn, r.px * 110 / 100, twapSrc, r.feedId, slip));
        // stop-loss: TROY is currency1, so "TROY fell" = TROY-per-HYPE at or above the trigger
        r.stop = orders.place(_params(k, false, TroyOrders.Kind.STOP_LOSS, r.troyIn, r.px * 99 / 100, twapSrc, r.feedId, slip));
        // limit buy of TROY with native HYPE: fires when a HYPE buys at least `trigger` TROY
        r.buy = orders.place{value: hypeIn}(
            _params(k, true, TroyOrders.Kind.LIMIT_BUY, hypeIn, r.px * 99 / 100, twapSrc, r.feedId, slip)
        );
        vm.stopPrank();
    }

    /// Stop-loss (sell TROY) and limit buy (buy TROY) in a TROY/HYPE pool, priced by its TWAP.
    function _stopAndBuy(string memory name, PoolKey memory k, uint128 hypeIn, uint16 slip) internal {
        Run memory r = _placeThree(k, hypeIn, slip);
        console.log(name, "TWAP TROY per HYPE:", r.px / 1e18);

        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.NotTriggered.selector);
        orders.execute(r.idle);

        uint256 h0 = alice.balance;
        uint256 feeH0 = treasury.balance;
        (uint256 out, uint256 gasUsed) = _exec(r.stop);
        assertEq(alice.balance - h0, out, "stop: HYPE to the owner");
        assertApproxEqAbs(treasury.balance - feeH0, out * 10 / 9990, 1, "stop: 10 bps protocol fee");
        _report(string.concat(name, " STOP_LOSS sell TROY -> HYPE"), r.stop, out, gasUsed, hypeIn);

        uint256 t0 = IERC20(TROY).balanceOf(alice);
        (out, gasUsed) = _exec(r.buy);
        assertEq(IERC20(TROY).balanceOf(alice) - t0, out, "buy: TROY to the owner");
        _report(string.concat(name, " LIMIT_BUY HYPE -> TROY"), r.buy, out, gasUsed, r.troyIn);

        // the contract holds exactly the one order still open
        assertEq(address(orders).balance, 0);
        assertEq(IERC20(TROY).balanceOf(address(orders)), r.troyIn);
        assertEq(orders.escrowed(TROY), r.troyIn);
        vm.prank(alice);
        orders.cancel(r.idle);
        assertEq(IERC20(TROY).balanceOf(address(orders)), 0);
    }

    // =============================================================== tests

    /// The open question: does Montra's hook let a contract that is not Montra's router swap
    /// straight through the PoolManager? Tried first with v4-core's plain test router.
    function test_fork_montra_acceptsDirectPoolManagerSwaps() public {
        PoolSwapTest router = new PoolSwapTest(PM);
        vm.deal(address(this), 10 ether);
        uint256 t0 = IERC20(TROY).balanceOf(address(this));
        router.swap{value: 0.2 ether}(
            montraTroy, SwapParams(true, -0.2 ether, TickMath.MIN_SQRT_PRICE + 1), PoolSwapTest.TestSettings(false, false), ""
        );
        uint256 got = IERC20(TROY).balanceOf(address(this)) - t0;
        assertGt(got, 0);
        IERC20(TROY).approve(address(router), got);
        uint256 h0 = address(this).balance;
        router.swap(montraTroy, SwapParams(false, -int256(got), TickMath.MAX_SQRT_PRICE - 1), PoolSwapTest.TestSettings(false, false), "");
        uint256 back = address(this).balance - h0;
        console.log("Montra hook, direct PoolManager swap from a foreign contract: buy ok, sell ok");
        console.log("  0.2 HYPE -> TROY -> HYPE round trip returned (wei):", back);
        console.log("  round-trip cost bps (two swaps):", (0.2 ether - back) * 10_000 / 0.2 ether);
        assertGt(back, 0.15 ether);
    }

    receive() external payable {}

    function test_fork_montraPool_stopLoss_and_limitBuy() public {
        _stopAndBuy("MONTRA", montraTroy, 0.5 ether, 500);
    }

    function test_fork_hermesPool_stopLoss_and_limitBuy() public {
        _stopAndBuy("HERMES", hermesTroy, 0.1 ether, 500);
    }

    function _assertNoUpdatedAt() internal view {
        (bool has,) = FEED.staticcall(abi.encodeWithSignature("updatedAt(uint32)", HYPE_ASSET));
        assertFalse(has, "deployed feed gained updatedAt");
    }

    /// HYPE stop and HYPE limit buy on the hookless HYPE/USDC pool, priced by the DEPLOYED Troy
    /// Oracle feed (real Hyperliquid HYPE price, pushed onchain).
    function test_fork_troyOracle_hypeStop_and_limitBuy() public {
        bytes32 sp = oracleSrc.encode(1, HYPE_ASSET, 2, 0);
        (uint256 px, uint256 at) = oracleSrc.price(hypeUsdc, sp);
        console.log("Troy Oracle HYPE, 1e8 / age s:", px / 1e10, block.timestamp - at);
        assertEq(px, uint256(ITroyFeed(FEED).oraclePx(HYPE_ASSET)) * 1e10);
        assertGt(px, 10e18);
        assertLt(px, 500e18);
        assertLe(block.timestamp - at, 30);

        // Audit H-3: the deployed feed has no updatedAt(uint32); the adapter reads ticks() instead
        _assertNoUpdatedAt();

        vm.startPrank(alice);
        uint256 idle = orders.place{value: 1 ether}(_params(hypeUsdc, true, TroyOrders.Kind.STOP_LOSS, 1 ether, px * 90 / 100, oracleSrc, sp, 200));
        uint256 stop = orders.place{value: 1 ether}(_params(hypeUsdc, true, TroyOrders.Kind.STOP_LOSS, 1 ether, px * 101 / 100, oracleSrc, sp, 200));
        uint128 usdcIn = uint128(px / 1e12); // one HYPE's worth
        uint256 buy = orders.place(_params(hypeUsdc, false, TroyOrders.Kind.LIMIT_BUY, usdcIn, px * 101 / 100, oracleSrc, sp, 200));
        // a dip bid above the market is refused at placement
        vm.expectPartialRevert(TroyOrders.AlreadyTriggered.selector);
        orders.place(_params(hypeUsdc, false, TroyOrders.Kind.DIP_BID, usdcIn, px * 101 / 100, oracleSrc, sp, 200));
        vm.stopPrank();

        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.NotTriggered.selector);
        orders.execute(idle);

        uint256 u0 = IERC20(USDC).balanceOf(alice);
        (uint256 outU, uint256 gasStop) = _exec(stop);
        assertEq(IERC20(USDC).balanceOf(alice) - u0, outU);
        assertGt(IERC20(USDC).balanceOf(treasury), 0);
        _report("ORACLE STOP_LOSS sell 1 HYPE -> USDC", stop, outU, gasStop, px / 1e12);

        uint256 h0 = alice.balance;
        (uint256 outH, uint256 gasBuy) = _exec(buy);
        assertEq(alice.balance - h0, outH);
        _report("ORACLE LIMIT_BUY USDC -> HYPE", buy, outH, gasBuy, 1 ether);

        // the pusher stops: after the feed's own 30 s the order cannot be filled, only cancelled
        vm.warp(block.timestamp + 31);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(OracleSource.NoPrice.selector, HYPE_ASSET));
        orders.execute(idle);
        (bool ready,,) = orders.check(idle);
        assertFalse(ready);
        uint256 b0 = alice.balance;
        vm.prank(alice);
        orders.cancel(idle);
        assertEq(alice.balance - b0, 1 ether);
        assertEq(address(orders).balance, 0);
    }
}
