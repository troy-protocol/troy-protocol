// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {FeeTakingHook} from "v4-core/src/test/FeeTakingHook.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {OrdersBase, FeeToken} from "./OrdersBase.sol";
import {TroyOrders} from "../../src/orders/TroyOrders.sol";
import {IPriceSource} from "../../src/orders/IPriceSource.sol";
import {OracleSource} from "../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../src/orders/PoolTwapSource.sol";

/// v4-core's fee-taking test hook, able to receive native HYPE.
contract SkimHook is FeeTakingHook {
    constructor(IPoolManager m) FeeTakingHook(m) {}

    receive() external payable {}
}

contract TroyOrdersTest is OrdersBase {
    // ===================================================== stop-loss (oracle)

    function test_stopLoss_firesOnlyWhenOracleCrosses_nativeIn() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        assertEq(address(orders).balance, 10 ether);
        assertEq(orders.escrowed(NATIVE), 10 ether);

        // above the trigger: no fill
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.NotTriggered.selector, 65e18, 60e18));
        orders.execute(id);
        (bool ready,,) = orders.check(id);
        assertFalse(ready);

        // HYPE falls to $59 on Hyperliquid and in the pool
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        (ready,,) = orders.check(id);
        assertTrue(ready);

        uint256 u0 = usdc.balanceOf(alice);
        vm.prank(keeper);
        uint256 out = orders.execute(id);
        assertEq(usdc.balanceOf(alice) - u0, out);
        // ~590 USDC less pool fee 0.3% and protocol fee 0.1%
        assertApproxEqRel(out, 590e6, 0.006e18);
        uint256 fee = usdc.balanceOf(treasury);
        assertApproxEqAbs(fee, (out + fee) * 10 / 10_000, 1);
        assertEq(address(orders).balance, 0);
        assertEq(orders.escrowed(NATIVE), 0);
        assertEq(uint8(orders.getOrder(id).status), uint8(TroyOrders.Status.Filled));

        // cannot fill twice
        vm.prank(keeper);
        vm.expectRevert(TroyOrders.NotOpen.selector);
        orders.execute(id);
    }

    /// A stop selling currency1 (USDC) fires when the currency1-per-currency0 price RISES
    /// (USDC got cheaper in HYPE terms).
    function test_stopLoss_currency1Side_firesAbove() public {
        vm.prank(alice);
        uint256 id = orders.place(_params(kUsdc, false, TroyOrders.Kind.STOP_LOSS, 1000e6, 70e18, oracleSrc, hypeUsdc));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.NotTriggered.selector, 65e18, 70e18));
        orders.execute(id);

        feed.set(HYPE, 71e8);
        _moveUsdc(7100);
        uint256 h0 = alice.balance;
        vm.prank(keeper);
        uint256 out = orders.execute(id);
        assertEq(alice.balance - h0, out);
        assertApproxEqRel(out, uint256(1000e18) / 71, 0.006e18);
    }

    /// The thin pool wicks to $40 but Hyperliquid holds $65: the stop must NOT fire.
    function test_poolWick_oracleHolds_stopDoesNotFire() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        _moveUsdc(4000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.NotTriggered.selector, 65e18, 60e18));
        orders.execute(id);
        assertEq(address(orders).balance, 10 ether);
    }

    // ================================================ limit buy and dip bid

    function test_limitBuy_firesOnlyAtOrBelowTrigger_nativeOut() public {
        uint256 id = _placeBuyHype(TroyOrders.Kind.LIMIT_BUY, 1000e6, 63e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.NotTriggered.selector, 65e18, 63e18));
        orders.execute(id);

        feed.set(HYPE, 62e8);
        _moveUsdc(6200);
        uint256 h0 = alice.balance;
        vm.prank(keeper);
        uint256 out = orders.execute(id);
        assertEq(alice.balance - h0, out);
        assertApproxEqRel(out, uint256(1000e18) / 62, 0.006e18);
        assertGt(treasury.balance, 0); // fee in the output token, native HYPE
        assertEq(usdc.balanceOf(address(orders)), 0);
    }

    /// A limit buy placed above the market fills at once (it is a plain limit).
    function test_limitBuy_aboveMarket_fillsNow() public {
        uint256 id = _placeBuyHype(TroyOrders.Kind.LIMIT_BUY, 1000e6, 70e18);
        vm.prank(keeper);
        orders.execute(id);
        assertEq(uint8(orders.getOrder(id).status), uint8(TroyOrders.Status.Filled));
    }

    function test_dipBid_mustRestBelow_thenFires() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.AlreadyTriggered.selector, 65e18, 66e18));
        orders.place(_params(kUsdc, false, TroyOrders.Kind.DIP_BID, 1000e6, 66e18, oracleSrc, hypeUsdc));

        uint256 id = _placeBuyHype(TroyOrders.Kind.DIP_BID, 1000e6, 55e18);
        feed.set(HYPE, 58e8);
        _moveUsdc(5800);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.NotTriggered.selector, 58e18, 55e18));
        orders.execute(id);

        feed.set(HYPE, 5450e6);
        _moveUsdc(5450);
        uint256 h0 = alice.balance;
        vm.prank(keeper);
        orders.execute(id);
        assertApproxEqRel(alice.balance - h0, uint256(1000e18) * 100 / 5450, 0.006e18);
    }

    // ============================================================ staleness

    function test_stalePrice_feedExpired_rejected() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        vm.warp(block.timestamp + 31); // past the feed's own 30 s maxAge
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(OracleSource.NoPrice.selector, HYPE));
        orders.execute(id);
        (bool ready,,) = orders.check(id);
        assertFalse(ready);
    }

    function test_stalePrice_olderThanOrderMaxAge_rejected() public {
        TroyOrders.PlaceParams memory p = _params(kUsdc, true, TroyOrders.Kind.STOP_LOSS, 10 ether, 60e18, oracleSrc, hypeUsdc);
        p.maxPriceAge = 10;
        vm.prank(alice);
        uint256 id = orders.place{value: 10 ether}(p);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        uint256 at = block.timestamp;
        vm.warp(at + 11);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.StalePrice.selector, at));
        orders.execute(id);
    }

    // ============================================================ slippage

    /// Oracle says $59 but the pool crashed to $50: filling would get ~15% less than the
    /// oracle-implied output, beyond the 1% the owner allowed.
    function test_slippage_poolFarBelowOracle_reverts() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        feed.set(HYPE, 59e8);
        _moveUsdc(5000);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.BelowMinOut.selector);
        orders.execute(id);
        assertEq(address(orders).balance, 10 ether);
        assertEq(uint8(orders.getOrder(id).status), uint8(TroyOrders.Status.Open));
    }

    // ======================================================= cancel, expiry

    function test_cancel_refundsNativeAndErc20_ownerOnly() public {
        uint256 a = _placeStopHype(10 ether, 60e18);
        uint256 b = _placeBuyHype(TroyOrders.Kind.LIMIT_BUY, 1000e6, 60e18);
        uint256 h0 = alice.balance;
        uint256 u0 = usdc.balanceOf(alice);

        vm.prank(attacker);
        vm.expectRevert(TroyOrders.NotOrderOwner.selector);
        orders.cancel(a);
        vm.prank(admin);
        vm.expectRevert(TroyOrders.NotOrderOwner.selector);
        orders.cancel(b);

        vm.startPrank(alice);
        orders.cancel(a);
        orders.cancel(b);
        vm.expectRevert(TroyOrders.NotOpen.selector);
        orders.cancel(a);
        vm.stopPrank();

        assertEq(alice.balance - h0, 10 ether);
        assertEq(usdc.balanceOf(alice) - u0, 1000e6);
        assertEq(address(orders).balance, 0);
        assertEq(usdc.balanceOf(address(orders)), 0);

        vm.prank(keeper);
        vm.expectRevert(TroyOrders.NotOpen.selector);
        orders.execute(a);
    }

    /// Cancel works even with the oracle dead and the source delisted.
    function test_cancel_worksWithDeadOracleAndDelistedSource() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        vm.warp(block.timestamp + 1 days);
        vm.prank(admin);
        orders.setSource(oracleSrc, false);
        uint256 h0 = alice.balance;
        vm.prank(alice);
        orders.cancel(id);
        assertEq(alice.balance - h0, 10 ether);
    }

    function test_expiry_blocksFill_anyoneRefundsToOwner() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        vm.prank(attacker);
        vm.expectRevert(TroyOrders.NotExpired.selector);
        orders.refundExpired(id);

        vm.warp(block.timestamp + 7 days + 1);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        vm.prank(keeper);
        vm.expectRevert(TroyOrders.Expired.selector);
        orders.execute(id);

        uint256 h0 = alice.balance;
        uint256 x0 = attacker.balance;
        vm.prank(attacker);
        orders.refundExpired(id);
        assertEq(alice.balance - h0, 10 ether);
        assertEq(attacker.balance, x0);
        assertEq(uint8(orders.getOrder(id).status), uint8(TroyOrders.Status.Expired));
    }

    // ================================================================ keeper

    function test_onlyKeeperOrOwnerExecutes() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);

        vm.prank(attacker);
        vm.expectRevert(TroyOrders.NotKeeper.selector);
        orders.execute(id);
        // the contract owner is not a keeper either
        vm.prank(admin);
        vm.expectRevert(TroyOrders.NotKeeper.selector);
        orders.execute(id);
        // the order's owner can always fill her own order (liveness without keepers)
        vm.prank(alice);
        orders.execute(id);
    }

    function test_keeperCannotRedirectFunds() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);

        uint256 kH = keeper.balance;
        uint256 kU = usdc.balanceOf(keeper);
        uint256 aU = usdc.balanceOf(alice);
        vm.startPrank(keeper);
        vm.expectRevert(TroyOrders.NotOrderOwner.selector);
        orders.cancel(id);
        vm.expectRevert(TroyOrders.NotPM.selector);
        orders.unlockCallback(abi.encode(kUsdc, true, uint256(10 ether), keeper, keeper, uint16(0)));
        orders.execute(id);
        vm.stopPrank();

        assertEq(keeper.balance, kH);
        assertEq(usdc.balanceOf(keeper), kU);
        assertGt(usdc.balanceOf(alice), aU);
        assertEq(address(orders).balance, 0);
        assertEq(usdc.balanceOf(address(orders)), 0);
    }

    /// The PoolManager calling back outside an execute (another locker) is refused too.
    function test_unlockCallback_onlyDuringExecute() public {
        vm.prank(address(manager));
        vm.expectRevert(TroyOrders.NotPM.selector);
        orders.unlockCallback(abi.encode(kUsdc, true, uint256(1 ether), attacker, attacker, uint16(0)));
    }

    // =================================================================== fee

    function test_fee_capAndOwnerOnly() public {
        assertEq(orders.feeBps(), 10);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        orders.setFeeBps(5);
        vm.startPrank(admin);
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.setFeeBps(51);
        orders.setFeeBps(50);
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.setFeeRecipient(address(0));
        vm.stopPrank();
        assertEq(orders.feeBps(), 50);
    }

    /// The fee is snapshotted at placement: raising it later does not touch open orders.
    function test_fee_snapshotAtPlacement() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        vm.prank(admin);
        orders.setFeeBps(50);
        assertEq(orders.getOrder(id).feeBps, 10);

        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        vm.prank(keeper);
        uint256 out = orders.execute(id);
        uint256 fee = usdc.balanceOf(treasury);
        assertEq(fee, (out + fee) * 10 / 10_000);
    }

    function test_fee_zero() public {
        vm.prank(admin);
        orders.setFeeBps(0);
        uint256 id = _placeStopHype(10 ether, 60e18);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        vm.prank(keeper);
        orders.execute(id);
        assertEq(usdc.balanceOf(treasury), 0);
    }

    // ============================================================ placement

    function test_place_rejectsBadParams() public {
        TroyOrders.PlaceParams memory p = _params(kUsdc, true, TroyOrders.Kind.STOP_LOSS, 10 ether, 60e18, oracleSrc, hypeUsdc);
        vm.startPrank(alice);
        // wrong value
        vm.expectRevert(TroyOrders.BadAmount.selector);
        orders.place{value: 9 ether}(p);
        // value on an ERC20 order
        TroyOrders.PlaceParams memory q = _params(kUsdc, false, TroyOrders.Kind.LIMIT_BUY, 1000e6, 60e18, oracleSrc, hypeUsdc);
        vm.expectRevert(TroyOrders.BadAmount.selector);
        orders.place{value: 1}(q);
        // slippage above the cap
        p.maxSlippageBps = 3001;
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.place{value: 10 ether}(p);
        p.maxSlippageBps = 100;
        // price age above the cap
        p.maxPriceAge = 301;
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.place{value: 10 ether}(p);
        p.maxPriceAge = 60;
        // already expired
        p.expiry = uint40(block.timestamp);
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.place{value: 10 ether}(p);
        p.expiry = uint40(block.timestamp + 1 days);
        // zero amount
        p.amountIn = 0;
        vm.expectRevert(TroyOrders.BadAmount.selector);
        orders.place(p);
        p.amountIn = 10 ether;
        // source not on the allowlist
        p.source = IPriceSource(address(new OracleSource(feed)));
        vm.expectRevert(TroyOrders.SourceNotAllowed.selector);
        orders.place{value: 10 ether}(p);
        vm.stopPrank();
    }

    function test_place_rejectsFeeOnTransferToken() public {
        FeeToken fot = new FeeToken();
        fot.mint(alice, 1e24);
        PoolKey memory k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(address(fot)), 3000, 60, kUsdc.hooks);
        vm.startPrank(alice);
        fot.approve(address(orders), type(uint256).max);
        vm.expectRevert(TroyOrders.FeeOnTransfer.selector);
        orders.place(_params(k, false, TroyOrders.Kind.LIMIT_BUY, 1e18, 1e18, oracleSrc, hypeUsdc));
        vm.stopPrank();
    }

    // ======================================================== memecoin TWAP

    /// MEME stop (sell MEME for HYPE) on the pool's own 10-minute TWAP. MEME is currency1, so the
    /// stop fires when MEME-per-HYPE rises to 1200 (MEME fell 1/6.).
    function _placeMemeStop() internal returns (uint256 id) {
        _pokeFor(TWAP_WINDOW + 60, 30);
        TroyOrders.PlaceParams memory p =
            _params(kMeme, false, TroyOrders.Kind.STOP_LOSS, 100_000e18, 1200e18, twapSrc, memeFeed);
        p.maxSlippageBps = 300;
        vm.prank(alice);
        id = orders.place(p);
    }

    function test_twap_wickDoesNotFireStop() public {
        uint256 id = _placeMemeStop();
        // someone dumps MEME so the pool reads 2000 MEME per HYPE for 30 s, then it bounces
        _moveTo(kMeme, _sqrt(2000, 1));
        history.poke(memeFeed);
        vm.warp(block.timestamp + 30);
        history.poke(memeFeed);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.NotTriggered.selector);
        orders.execute(id);
        _moveTo(kMeme, _sqrt(1000, 1));
        history.poke(memeFeed);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.NotTriggered.selector);
        orders.execute(id);
    }

    function test_twap_sustainedDropFiresStop() public {
        uint256 id = _placeMemeStop();
        _moveTo(kMeme, _sqrt(1300, 1));
        _pokeFor(TWAP_WINDOW + 300, 30);
        (bool ready, uint256 px,) = orders.check(id);
        assertTrue(ready);
        assertApproxEqRel(px, 1300e18, 0.001e18);

        uint256 h0 = alice.balance;
        vm.prank(keeper);
        uint256 out = orders.execute(id);
        assertEq(alice.balance - h0, out);
        assertApproxEqRel(out, uint256(100_000e18) / 1300, 0.02e18); // pool fee + ~1% impact
    }

    function test_twap_staleFeedRejected() public {
        uint256 id = _placeMemeStop();
        _moveTo(kMeme, _sqrt(1300, 1));
        _pokeFor(TWAP_WINDOW + 300, 30);
        uint256 last = block.timestamp;
        vm.warp(last + 61); // nobody poked for longer than the adapter's maxGap (60 s)
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(PoolTwapSource.SparseHistory.selector, last, last + 61));
        orders.execute(id);
    }

    function test_twap_olderThanOrderMaxAge_rejected() public {
        _pokeFor(TWAP_WINDOW + 60, 30);
        TroyOrders.PlaceParams memory p =
            _params(kMeme, false, TroyOrders.Kind.STOP_LOSS, 100_000e18, 900e18, twapSrc, memeFeed);
        p.maxPriceAge = 20; // tighter than the adapter's own gap rule
        vm.prank(alice);
        uint256 id = orders.place(p);
        uint256 last = block.timestamp;
        vm.warp(last + 21);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.StalePrice.selector, last));
        orders.execute(id);
    }

    function test_twap_feedOfAnotherPool_rejected() public {
        _pokeFor(TWAP_WINDOW + 60, 30);
        vm.prank(alice);
        vm.expectRevert(PoolTwapSource.WrongPool.selector);
        orders.place(_params(kUsdc, false, TroyOrders.Kind.DIP_BID, 1000e6, 50e18, twapSrc, memeFeed));
    }

    // ===================================================== third-party hooks

    /// A pool whose hook (like another launchpad's) skims 1.23% of every swap's output via
    /// afterSwap-returns-delta. The order sees the hook-adjusted delta and still settles exactly.
    function _hookedPool() internal returns (PoolKey memory k) {
        uint160 flags = Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
            | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG;
        address hook = address(flags | (uint160(0x7777) << 144));
        vm.etch(hook, address(new SkimHook(manager)).code);
        k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(address(usdc)), 3000, 60, IHooks(hook));
        manager.initialize(k, _sqrt(59e6, 1e18));
        modifyLiquidityRouter.modifyLiquidity{value: 2_000_000 ether}(
            k, ModifyLiquidityParams(-887220, 887220, 1e18, 0), ""
        );
    }

    function test_hookedPool_fillsWhenSlippageCoversHookFee() public {
        PoolKey memory k = _hookedPool();
        TroyOrders.PlaceParams memory p = _params(k, true, TroyOrders.Kind.STOP_LOSS, 10 ether, 60e18, oracleSrc, hypeUsdc);
        p.maxSlippageBps = 200;
        vm.prank(alice);
        uint256 id = orders.place{value: 10 ether}(p);
        feed.set(HYPE, 59e8);
        uint256 u0 = usdc.balanceOf(alice);
        vm.prank(keeper);
        uint256 out = orders.execute(id);
        assertEq(usdc.balanceOf(alice) - u0, out);
        // 590 less pool fee 0.3%, hook 1.23%, protocol 0.1%
        assertApproxEqRel(out, 590e6 * (10_000 - 30 - 123 - 10) / 10_000, 0.002e18);
        assertEq(address(orders).balance, 0);
    }

    function test_hookedPool_hookFeeBeyondSlippage_reverts() public {
        PoolKey memory k = _hookedPool();
        vm.prank(alice);
        uint256 id = orders.place{value: 10 ether}(
            _params(k, true, TroyOrders.Kind.STOP_LOSS, 10 ether, 60e18, oracleSrc, hypeUsdc)
        );
        feed.set(HYPE, 59e8);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.BelowMinOut.selector);
        orders.execute(id);
    }

    // ============================================================ invariants

    /// Escrow always equals the contract's holdings across mixed place/cancel/fill.
    function test_escrowMatchesBalances() public {
        uint256 a = _placeStopHype(10 ether, 60e18);
        _placeStopHype(5 ether, 50e18);
        uint256 c = _placeBuyHype(TroyOrders.Kind.LIMIT_BUY, 1000e6, 62e18);
        _placeBuyHype(TroyOrders.Kind.DIP_BID, 2000e6, 40e18);
        vm.prank(alice);
        orders.cancel(c);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        vm.prank(keeper);
        orders.execute(a);
        assertEq(orders.escrowed(NATIVE), 5 ether);
        assertEq(address(orders).balance, 5 ether);
        assertEq(orders.escrowed(address(usdc)), 2000e6);
        assertEq(usdc.balanceOf(address(orders)), 2000e6);
    }

    /// Trigger direction for every kind/side, against the source price only.
    function testFuzz_triggerDirection(uint8 kindRaw, bool z, uint64 trigUsd, uint64 pxUsd) public {
        TroyOrders.Kind kind = TroyOrders.Kind(bound(kindRaw, 0, 1));
        trigUsd = uint64(bound(trigUsd, 1e6, 1e12)); // $0.01 .. $10k (1e8)
        pxUsd = uint64(bound(pxUsd, 1e6, 1e12));
        uint128 amt = z ? 1 ether : 100e6;
        vm.prank(alice);
        uint256 id = orders.place{value: z ? amt : 0}(
            _params(kUsdc, z, kind, amt, uint256(trigUsd) * 1e10, oracleSrc, hypeUsdc)
        );
        feed.set(HYPE, pxUsd);
        (bool ready,,) = orders.check(id);
        bool below = (kind == TroyOrders.Kind.STOP_LOSS) == z;
        assertEq(ready, below ? pxUsd <= trigUsd : pxUsd >= trigUsd);
    }
}
