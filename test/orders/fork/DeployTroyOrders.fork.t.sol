// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

import {TroyOrders} from "../../../src/orders/TroyOrders.sol";
import {IPriceSource} from "../../../src/orders/IPriceSource.sol";
import {OracleSource, ITroyFeed} from "../../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../../src/orders/PoolTwapSource.sol";
import {PriceHistory} from "../../../src/oracle/PriceHistory.sol";
import {DeployTroyOrders} from "../../../script/orders/DeployTroyOrders.s.sol";
import {CreateOrderFeeds} from "../../../script/orders/CreateOrderFeeds.s.sol";

/// @notice The mainnet deployment rehearsed on a fork of CURRENT Elysium mainnet: both scripts run
///         as the deployer (broadcast cheatcodes act as the deployer here), against the live
///         PoolManager, PoseidonFeed, PriceHistory, pools and hooks. Then, end to end, with the
///         keeper wallet filling through `execute(id, minOutFloor)` after a simulation:
///           - a HYPE stop-loss priced by Troy Oracle (hookless HYPE/USDC 0.30%),
///           - a TROY dip bid priced by the TWAP of the Hermes v2 TROY pool,
///           - a TROY limit buy in Montra's TROY pool (TWAP), ~3% a side all-in,
///         each with one resting order that is cancelled for a full refund.
///
///         export ELYSIUM_RPC_URL=...   (never committed; the tests skip without it)
///         forge test --out out-orders --cache-path cache-orders --match-path test/orders/fork/DeployTroyOrders.fork.t.sol -vv
contract DeployTroyOrdersFork is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant FEED = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22;
    PriceHistory constant HISTORY = PriceHistory(0x48De455540928f19e152cC15136Da9B1F666BD63);
    address constant DEPLOYER = 0xc975eaAD1412338AA882506C39114B82c00654eD;
    address constant KEEPER = 0x339066429e076CD40E4e59fD1A2624181f65c37D;
    address constant FEE_RECIPIENT = 0xb6FDded98A8315c02f58918e29c4F39972C546D9;
    address constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    uint32 constant HYPE_ASSET = 159;

    TroyOrders orders;
    OracleSource oracleSrc;
    PoolTwapSource twapSrc;
    bytes32[] feeds;
    uint256 deployerNonce0;

    PoolKey hypeUsdc;
    PoolKey hermesTroy;
    PoolKey montraTroy;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        string memory rpc = vm.envOr("ELYSIUM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        // the pusher writes every ~28 s and the feed reads 0 after 30 s: step back to a fresh block
        for (uint256 i; i < 60 && ITroyFeed(FEED).oraclePx(HYPE_ASSET) == 0; i++) {
            vm.rollFork(block.number - 1);
        }
        require(ITroyFeed(FEED).oraclePx(HYPE_ASSET) != 0, "no fresh Troy Oracle block found");

        deployerNonce0 = vm.getNonce(DEPLOYER);
        DeployTroyOrders.Deployed memory d = new DeployTroyOrders().run();
        (orders, oracleSrc, twapSrc) = (d.orders, d.oracle, d.twap);
        feeds = new CreateOrderFeeds().run();

        hypeUsdc = PoolKey(Currency.wrap(address(0)), Currency.wrap(USDC), 3000, 60, IHooks(address(0)));
        (PoolKey[] memory k,) = new CreateOrderFeeds().pools();
        hermesTroy = k[0];
        montraTroy = k[1];

        vm.deal(alice, 1000 ether);
        deal(USDC, alice, 100_000e6);
        deal(TROY, alice, 10_000_000 ether);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(orders), type(uint256).max);
        IERC20(TROY).approve(address(orders), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------- helpers

    function _p(PoolKey memory k, bool z, TroyOrders.Kind kind, uint128 amt, uint256 trig, IPriceSource src, bytes32 sp, uint16 slip)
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

    /// The keeper bot's fill: `check`, simulate `execute(id)` from the keeper, roll back, then fill
    /// with the simulated output less 10 bps as `minOutFloor` (audit M-1).
    function _keeperFill(uint256 id) internal returns (uint256 out, uint256 gasUsed) {
        (bool ready,, uint256 minOut) = orders.check(id);
        assertTrue(ready, "keeper: not ready");
        uint256 snap = vm.snapshotState();
        vm.prank(KEEPER, KEEPER);
        uint256 sim = orders.execute(id);
        vm.revertToState(snap);
        uint256 floor = sim * 9990 / 10_000;
        assertGe(floor, minOut, "floor above the order's own minOut");
        vm.prank(KEEPER, KEEPER);
        uint256 g = gasleft();
        out = orders.execute(id, floor);
        gasUsed = g - gasleft();
        assertEq(out, sim, "nothing moved between simulation and fill");
    }

    /// The keeper's feed loop: one pokeMany of every order feed each 30 s, for `secs` seconds.
    function _poke(uint256 secs) internal returns (uint256 lastGas) {
        for (uint256 t; t < secs; t += 30) {
            vm.warp(block.timestamp + 30);
            vm.prank(KEEPER, KEEPER);
            uint256 g = gasleft();
            HISTORY.pokeMany(feeds);
            lastGas = g - gasleft();
        }
    }

    function _bps(uint256 fair, uint256 out) internal pure returns (int256) {
        return (int256(fair) - int256(out)) * 10_000 / int256(fair);
    }

    // =============================================================== tests

    function test_fork_deployState() public view {
        assertEq(orders.owner(), DEPLOYER);
        assertEq(orders.feeBps(), 10);
        assertEq(orders.feeRecipient(), FEE_RECIPIENT);
        assertTrue(orders.isKeeper(KEEPER));
        assertTrue(orders.isSource(oracleSrc));
        assertTrue(orders.isSource(twapSrc));
        assertEq(address(twapSrc.history()), address(HISTORY));
        assertEq(twapSrc.window(), 600);
        assertEq(twapSrc.maxGap(), 60);
        assertEq(orders.maxOrderIn(address(0)), 25 ether);
        assertEq(orders.maxOrderIn(USDC), 1500e6);
        assertEq(orders.maxOrderIn(TROY), 4_000_000 ether);
        // the three contracts are the deployer's next three nonces
        assertEq(address(orders), vm.computeCreateAddress(DEPLOYER, deployerNonce0));
        assertEq(address(oracleSrc), vm.computeCreateAddress(DEPLOYER, deployerNonce0 + 1));
        assertEq(address(twapSrc), vm.computeCreateAddress(DEPLOYER, deployerNonce0 + 2));
        console.log("deployer nonce at deploy:", deployerNonce0);
        console.log("TroyOrders / OracleSource / PoolTwapSource:");
        console.log(address(orders), address(oracleSrc), address(twapSrc));
        for (uint256 i; i < feeds.length; i++) {
            PriceHistory.Feed memory f = HISTORY.getFeed(feeds[i]);
            assertEq(f.maxTickMove, 500);
            assertEq(f.minInterval, 10);
            assertGe(f.cardinalityNext, 128);
        }
    }

    /// HYPE stop-loss on Troy Oracle, plus the guarded-launch cap and a cancel.
    function test_fork_hypeStop_oracle() public {
        bytes32 sp = oracleSrc.encode(1, HYPE_ASSET, 2, 0);
        (uint256 px, uint256 at) = oracleSrc.price(hypeUsdc, sp);
        console.log("block / Troy Oracle HYPE (cents) / age s:", block.number, px / 1e16, block.timestamp - at);

        vm.startPrank(alice);
        uint256 idle = orders.place{value: 1 ether}(_p(hypeUsdc, true, TroyOrders.Kind.STOP_LOSS, 1 ether, px * 90 / 100, oracleSrc, sp, 200));
        uint256 stop = orders.place{value: 1 ether}(_p(hypeUsdc, true, TroyOrders.Kind.STOP_LOSS, 1 ether, px * 101 / 100, oracleSrc, sp, 200));
        // guarded launch: 25 HYPE per order
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.AboveCap.selector, 26 ether, 25 ether));
        orders.place{value: 26 ether}(_p(hypeUsdc, true, TroyOrders.Kind.STOP_LOSS, 26 ether, px * 90 / 100, oracleSrc, sp, 200));
        vm.stopPrank();

        (bool ready,,) = orders.check(idle);
        assertFalse(ready);

        uint256 u0 = IERC20(USDC).balanceOf(alice);
        uint256 f0 = IERC20(USDC).balanceOf(FEE_RECIPIENT);
        (uint256 out, uint256 g) = _keeperFill(stop);
        assertEq(IERC20(USDC).balanceOf(alice) - u0, out);
        assertGt(IERC20(USDC).balanceOf(FEE_RECIPIENT) - f0, 0, "fee to the burn wallet");
        console.log("ORACLE STOP sell 1 HYPE: USDC out (1e6) / execute gas:", out, g);
        console.log("  shortfall vs Troy Oracle, bps:");
        console.logInt(_bps(px / 1e12, out));

        uint256 h0 = alice.balance;
        vm.prank(alice);
        orders.cancel(idle);
        assertEq(alice.balance - h0, 1 ether);
        assertEq(address(orders).balance, 0);
        assertEq(orders.escrowed(address(0)), 0);
    }

    /// TROY dip bid on the Hermes v2 TROY pool's 10-minute TWAP: rests, the pool dips, it fills.
    function test_fork_troyDipBid_hermesTwap() public {
        // a fresh feed refuses to answer until it has a full window of dense history
        vm.expectRevert();
        twapSrc.price(hermesTroy, feeds[0]);
        uint256 pokeGas = _poke(660);
        console.log("keeper pokeMany(5 feeds) gas:", pokeGas);

        (uint256 px,) = twapSrc.price(hermesTroy, feeds[0]); // TROY per HYPE, 1e18
        console.log("Hermes TROY TWAP, TROY per HYPE:", px / 1e18);

        vm.startPrank(alice);
        // buying TROY = fires when a HYPE buys MORE TROY: a bid at or above the market is refused
        vm.expectPartialRevert(TroyOrders.AlreadyTriggered.selector);
        orders.place{value: 0.2 ether}(_p(hermesTroy, true, TroyOrders.Kind.DIP_BID, 0.2 ether, px * 99 / 100, twapSrc, feeds[0], 300));
        uint256 dip = orders.place{value: 0.2 ether}(_p(hermesTroy, true, TroyOrders.Kind.DIP_BID, 0.2 ether, px * 102 / 100, twapSrc, feeds[0], 300));
        uint256 deep = orders.place{value: 0.2 ether}(_p(hermesTroy, true, TroyOrders.Kind.DIP_BID, 0.2 ether, px * 150 / 100, twapSrc, feeds[0], 300));
        vm.stopPrank();

        // TROY dips ~6% in the pool (someone sells), and stays there for a window
        PoolSwapTest router = new PoolSwapTest(PM);
        deal(TROY, bob, 1e30);
        vm.startPrank(bob);
        IERC20(TROY).approve(address(router), type(uint256).max);
        (uint160 sp0,,,) = PM.getSlot0(hermesTroy.toId());
        router.swap(hermesTroy, SwapParams(false, -1e29, uint160(uint256(sp0) * 103 / 100)), PoolSwapTest.TestSettings(false, false), "");
        vm.stopPrank();
        (bool ready,,) = orders.check(dip);
        assertFalse(ready, "one swap does not move a 10-minute TWAP");
        _poke(660);
        (uint256 px2,) = twapSrc.price(hermesTroy, feeds[0]);
        console.log("after the dip, TWAP TROY per HYPE:", px2 / 1e18);

        uint256 t0 = IERC20(TROY).balanceOf(alice);
        uint256 f0 = FEE_RECIPIENT.balance;
        (uint256 out, uint256 g) = _keeperFill(dip);
        assertEq(IERC20(TROY).balanceOf(alice) - t0, out);
        assertEq(FEE_RECIPIENT.balance, f0, "fee is taken in the output token (TROY)");
        console.log("TWAP DIP_BID 0.2 HYPE -> TROY: out / execute gas:", out / 1e18, g);
        console.log("  shortfall vs TWAP, bps:");
        console.logInt(_bps(uint256(0.2 ether) * px2 / 1e18, out));

        (ready,,) = orders.check(deep);
        assertFalse(ready);
        uint256 h0 = alice.balance;
        vm.prank(alice);
        orders.cancel(deep);
        assertEq(alice.balance - h0, 0.2 ether);
        assertEq(address(orders).balance, 0);
    }

    /// TROY limit buy in Montra's own TROY pool (Montra hook, ~3% a side) on its TWAP.
    function test_fork_troyLimitBuy_montraTwap() public {
        _poke(660);
        (uint256 px,) = twapSrc.price(montraTroy, feeds[1]);
        console.log("Montra TROY TWAP, TROY per HYPE:", px / 1e18);

        vm.startPrank(alice);
        uint256 tight = orders.place{value: 0.3 ether}(_p(montraTroy, true, TroyOrders.Kind.LIMIT_BUY, 0.3 ether, px * 99 / 100, twapSrc, feeds[1], 200));
        uint256 buy = orders.place{value: 0.3 ether}(_p(montraTroy, true, TroyOrders.Kind.LIMIT_BUY, 0.3 ether, px * 99 / 100, twapSrc, feeds[1], 500));
        uint256 idle = orders.place{value: 0.3 ether}(_p(montraTroy, true, TroyOrders.Kind.LIMIT_BUY, 0.3 ether, px * 120 / 100, twapSrc, feeds[1], 500));
        vm.stopPrank();

        // 2% slippage cannot cover Montra's ~3% fee: the fill reverts, the order stays open
        vm.prank(KEEPER, KEEPER);
        vm.expectPartialRevert(TroyOrders.BelowMinOut.selector);
        orders.execute(tight);

        uint256 t0 = IERC20(TROY).balanceOf(alice);
        (uint256 out, uint256 g) = _keeperFill(buy);
        assertEq(IERC20(TROY).balanceOf(alice) - t0, out);
        console.log("MONTRA LIMIT_BUY 0.3 HYPE -> TROY: out / execute gas:", out / 1e18, g);
        console.log("  shortfall vs TWAP, bps:");
        console.logInt(_bps(uint256(0.3 ether) * px / 1e18, out));

        uint256 h0 = alice.balance;
        vm.startPrank(alice);
        orders.cancel(idle);
        orders.cancel(tight);
        vm.stopPrank();
        assertEq(alice.balance - h0, 0.6 ether);
        assertEq(address(orders).balance, 0);
        assertEq(orders.escrowed(address(0)), 0);
    }
}
