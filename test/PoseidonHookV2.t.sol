// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoseidonHook} from "../src/PoseidonHook.sol";
import {TroyClaims} from "../src/TroyClaims.sol";
import {MockElysiumCore} from "../src/mocks/MockElysiumCore.sol";
import {ICoreRead} from "../src/interfaces/IElysiumCore.sol";

/// Regression tests for the v2 fixes: the opening charge and credit (capture evasion and feed-lag
/// overcharge), the oracle price source, config limits and the timelock on live pools.
/// base = currency0 (the Hyperliquid asset), quote = currency1 (USD); pool starts at $1.
contract PoseidonHookV2Test is Test, Deployers {
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    MockElysiumCore core;
    PoseidonHook hook;
    TroyClaims claims;
    PoolId id;
    uint32 constant HYPE = 159;
    uint160 constant FLAGS = uint160((1 << 13) | (1 << 11) | (1 << 7) | (1 << 6) | (1 << 2));
    address treasury = address(0x7EA5);

    function _cfg() internal pure returns (PoseidonHook.Config memory c) {
        c = PoseidonHook.Config({
            asset: HYPE, baseIs0: true, dec0: 18, dec1: 18,
            baseFee: 3000, maxFee: 100_000, calmBps: 20, slope: 100,
            depthBps: 50, imbalanceBps: 100, sampleSecs: 60, captureBps: 5000,
            openBps: 5000, source: PoseidonHook.PriceSource.Oracle
        });
    }

    function setUp() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        core = new MockElysiumCore();
        _setPrice(1e8);
        core.setDepth(HYPE, 500e8, 500e8);
        address a = address(FLAGS | uint160(0x5707 << 16));
        deployCodeTo("PoseidonHook.sol:PoseidonHook", abi.encode(manager, ICoreRead(address(core)), address(this), treasury, uint16(2000)), a);
        hook = PoseidonHook(a);
        claims = new TroyClaims(manager);
        key = _pool(60, _cfg());
        id = key.toId();
    }

    function _setPrice(uint64 px) internal {
        core.setOracle(HYPE, px);
        core.setMark(HYPE, px);
    }

    function _pool(int24 spacing, PoseidonHook.Config memory c) internal returns (PoolKey memory k) {
        k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, spacing, IHooks(address(hook)));
        hook.setConfig(k, c);
        manager.initialize(k, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(k, ModifyLiquidityParams(-6000, 6000, 1000e18, 0), "");
    }

    function _swapOn(PoolKey memory k, bool zeroForOne, int256 amount) internal {
        swapRouter.swap(
            k,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amount, sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _swap(bool zeroForOne, int256 amount) internal {
        _swapOn(key, zeroForOne, amount);
    }

    function _pending() internal view returns (uint256 p0, uint256 p1) {
        (uint104 a, uint104 b,) = hook.drips(id);
        return (a, b);
    }

    function _troy(Currency c) internal view returns (uint256) {
        return manager.balanceOf(treasury, c.toId());
    }

    /// the hook's claims must always equal what it owes LPs
    function _assertDripBacked() internal view {
        (uint256 p0, uint256 p1) = _pending();
        assertEq(manager.balanceOf(address(hook), currency0.toId()), p0, "claims0 == pending0");
        assertEq(manager.balanceOf(address(hook), currency1.toId()), p1, "claims1 == pending1");
    }

    // ------------------------------------------- M3: evasion by trading before the feed

    /// An informed trader sells before the reference moves. v1 charged the base fee only.
    function test_m3_swapThatOpensTheGapPaysForIt() public {
        uint256 snap = vm.snapshotState();
        // the same swap with the opening charge off (v1 behaviour)
        PoseidonHook.Config memory off = _cfg();
        off.openBps = 0;
        PoolKey memory v1 = _pool(10, off);
        uint256 b0 = currency1.balanceOfSelf();
        _swapOn(v1, true, -10e18);
        uint256 outV1 = currency1.balanceOfSelf() - b0;
        vm.revertToState(snap);

        b0 = currency1.balanceOfSelf();
        _swap(true, -10e18); // moves the pool ~2% below the reference
        uint256 out = currency1.balanceOfSelf() - b0;

        (, int256 gap,) = hook.quoteFee(key, false);
        assertApproxEqAbs(gap, 198, 4, "pool ~2% cheaper than the reference");
        assertEq(int256(hook.credits(id)), gap, "the whole gap is swap-made");
        (, uint256 toLPs) = _pending();
        uint256 charged = toLPs + _troy(currency1);
        // openBps 50% x (gap - 30 bp base) of the output
        assertApproxEqRel(charged, (out + charged) * uint256(gap - 30) * 50 / 1e6, 0.001e18);
        assertApproxEqRel(outV1 - out, charged, 0.001e18, "paid by the swapper, on top of the v1 fee");
        assertApproxEqRel(_troy(currency1), charged / 5, 0.001e18, "Troy keeps cutBps of it, LPs the rest");
        _assertDripBacked();
    }

    /// The other half of the lag: once a swap has paid for the gap, trading the pool back toward a
    /// reference that is merely late costs the base fee. v1 charged the capture here.
    function test_m3_closingASwapMadeGapPaysBaseOnly() public {
        _swap(true, -10e18);
        (uint24 buy, int256 gap,) = hook.quoteFee(key, false);
        assertEq(buy, 3000, "closing a gap a swap opened and paid for");
        assertGt(hook.feeFor(_cfg(), gap, 0, false), 3000, "v1 would have charged the capture");
        // and the swap really pays base only: no cut, no new drip
        uint256 troyBefore = _troy(currency0) + _troy(currency1);
        (, uint256 p1Before) = _pending();
        _swap(false, -5e18);
        assertEq(_troy(currency0) + _troy(currency1), troyBefore);
        (uint256 p0, uint256 p1) = _pending();
        assertEq(p0, 0);
        assertLe(p1, p1Before);
        assertLt(int256(hook.credits(id)), gap, "credit shrinks with the gap");
    }

    function test_m3_referenceCatchesUp_creditGoesWithTheGap() public {
        _swap(true, -10e18);
        uint64 poolNow = hook.poolPx(id, _cfg());
        _setPrice(poolNow); // the feed lands where the trader already moved the pool
        (uint24 buy, int256 gap,) = hook.quoteFee(key, false);
        (uint24 sell,,) = hook.quoteFee(key, true);
        assertEq(gap, 0);
        assertEq(buy, 3000);
        assertEq(sell, 3000);
        // Hyperliquid keeps falling: this gap is Hyperliquid-made, the old credit must not waive it
        _setPrice(poolNow * 98 / 100);
        (sell, gap,) = hook.quoteFee(key, true);
        assertApproxEqAbs(gap, -200, 2);
        assertEq(sell, 3000 + uint24(uint256(-gap) - 30) * 50, "full capture on a Hyperliquid-made gap");
    }

    function test_m3_hyperliquidMoveOnTopOfCredit_onlyTheNewPartIsCharged() public {
        _swap(true, -10e18);
        int256 credit = hook.credits(id);
        _setPrice(1.01e8); // Hyperliquid +1% on top of the swap-made gap
        (uint24 buy, int256 gap,) = hook.quoteFee(key, false);
        assertApproxEqAbs(gap - credit, 100, 3);
        assertEq(buy, 3000 + uint24(uint256(gap - credit)) * 50, "capture on the Hyperliquid part only");
    }

    /// Splitting the opening trade pays the marginal price at each step, exactly as closing does.
    /// Steps small enough to stay under the base fee on their own are still charged.
    function test_m3_splittingTheOpeningTradeDoesNotDodge() public {
        uint256 snap = vm.snapshotState();
        _swap(true, -10e18);
        (, uint256 one) = _pending();
        one += _troy(currency1);
        vm.revertToState(snap);

        uint256 last;
        for (uint256 i; i < 10; ++i) {
            _swap(true, -1e18); // ~20 bp each, below the 30 bp base fee
            (, uint256 p) = _pending();
            uint256 total = p + _troy(currency1);
            if (i >= 2) assertGt(total, last, "every step past the base fee pays");
            last = total;
        }
        assertGt(last, one * 45 / 100, "ten steps pay about half of one swap (the average gap), not nothing");
        assertApproxEqAbs(int256(hook.credits(id)), 198, 4);
    }

    function test_m3_staleFeed_poolMovesAreStillBookedAsCredit() public {
        core.breakReads(true); // no reference: nothing can be charged
        _swap(true, -10e18);
        (uint256 p0, uint256 p1) = _pending();
        assertEq(p0 + p1, 0);
        core.breakReads(false);
        (uint24 buy, int256 gap,) = hook.quoteFee(key, false);
        assertApproxEqAbs(gap, 198, 4);
        assertEq(buy, 3000, "the feed returns: undoing the swap-made gap is not charged");
    }

    function test_m3_exactOut_openingChargeTakenFromInput() public {
        _swap(true, 10e18); // exact output of USD: the charge is on the base paid in
        (uint256 p0, uint256 p1) = _pending();
        assertGt(p0, 0);
        assertEq(p1, 0);
        assertGt(_troy(currency0), 0);
        _assertDripBacked();
    }

    function test_m3_openingChargeStaysUnderMaxFee() public {
        PoseidonHook.Config memory c = _cfg();
        c.maxFee = 5000; // base 0.30% + at most 0.20% of surcharges
        PoolKey memory k = _pool(10, c);
        uint256 b0 = currency1.balanceOfSelf();
        _swapOn(k, true, -50e18);
        uint256 out = currency1.balanceOfSelf() - b0;
        (, uint104 p1,) = hook.drips(k.toId());
        uint256 charged = uint256(p1) + _troy(currency1);
        assertApproxEqRel(charged, (out + charged) * 2000 / 1e6, 0.001e18);
    }

    function test_m3_overshootingArb_paysTheLargerPartOnce() public {
        _setPrice(1.01e8); // Hyperliquid +1%: buying closes the gap and pays the capture
        (uint24 pre,,) = hook.quoteFee(key, false);
        assertEq(pre, 3000 + (100 - 30) * 50);
        _swap(false, -15e18); // closes the 1% and overshoots by ~2%
        (, int256 gap,) = hook.quoteFee(key, true);
        assertLt(gap, -150);
        (uint256 p0,) = _pending();
        assertGt(p0, 0, "the overshoot is charged as an opening");
        assertEq(int256(hook.credits(id)), gap);
        _assertDripBacked();
    }

    // ------------------------------------------------------ M3: the LP drip and JIT

    /// The opening charge reaches LPs over DRIP_SECS. Liquidity added later triggers a settlement
    /// first, so it cannot collect what vested before it joined.
    function test_m3_drip_lateLiquidityGetsNothingVestedBeforeIt() public {
        _swap(true, -10e18);
        (, uint256 pend) = _pending();
        vm.warp(block.timestamp + 600);
        (, uint256 fgBefore) = manager.getFeeGrowthGlobals(id);
        uint256 liqBefore = manager.getLiquidity(id);
        // JIT: a huge narrow position at the current price
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-240, -180, 100_000e18, bytes32(uint256(7))), "");
        (, uint256 fgAfter) = manager.getFeeGrowthGlobals(id);
        (, uint256 left) = _pending();
        assertEq(left, 0, "settled before the new position existed");
        assertApproxEqAbs((fgAfter - fgBefore) * liqBefore / (1 << 128), pend, 1e6, "all of it went to the LPs already there");
        _assertDripBacked();
    }

    function test_m3_drip_jitInTheSameMinuteCatchesOnlyASliver() public {
        _swap(true, -10e18);
        (, uint256 pend) = _pending();
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-240, -180, 100_000e18, bytes32(uint256(7))), "");
        vm.warp(block.timestamp + 6);
        _swap(false, -1e12); // any swap settles the vested part
        (, uint256 left) = _pending();
        assertGt(left, pend * 98 / 100, "6 s into a 600 s drip: at most ~1% released");
    }

    function test_m3_drip_noLiquidityInRange_swapAndAddStillWork() public {
        _swap(true, -10e18);
        vm.warp(block.timestamp + 600);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-6000, 6000, -1000e18, 0), "");
        assertEq(manager.getLiquidity(id), 0);
        // adding to an empty pool must not try to donate to nobody
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-6000, 6000, 10e18, 0), "");
        // drip clock restarts while no liquidity is in range (F-2 fix): let it vest before checking
        vm.warp(block.timestamp + 600);
        _swap(false, -1e15);
        (uint256 p0, uint256 p1) = _pending();
        assertEq(p0 + p1, 0, "paid out once somebody is in range");
    }

    // ------------------------------------------------------------ M4: price source

    function test_m4_oracleIsTheReference_notThePerpMark() public {
        core.setMark(HYPE, 0.97e8); // the perp trades at a 3% discount; the index has not moved
        (uint24 sell, int256 gap,) = hook.quoteFee(key, true);
        assertEq(gap, 0, "gap is measured against the oracle");
        assertEq(sell, 3000);
        core.setOracle(HYPE, 0.98e8);
        (sell, gap,) = hook.quoteFee(key, true);
        assertEq(gap, -200);
        assertEq(sell, 3000 + 8500);
    }

    function test_m4_markSourceStillAvailablePerPool() public {
        PoseidonHook.Config memory c = _cfg();
        c.source = PoseidonHook.PriceSource.Mark;
        PoolKey memory k = _pool(10, c);
        core.setMark(HYPE, 0.98e8);
        (uint24 sell, int256 gap,) = hook.quoteFee(k, true);
        assertEq(gap, -200);
        assertEq(sell, 3000 + 8500);
    }

    function test_m4_noOraclePrice_baseFee_swapWorks() public {
        core.setOracle(HYPE, 0);
        core.setMark(HYPE, 0.9e8); // must not be used as a silent fallback
        (uint24 sell, int256 gap,) = hook.quoteFee(key, true);
        assertEq(gap, 0);
        assertEq(sell, 3000);
        _swap(true, -1e18);
    }

    // --------------------------------------------------- M5: limits and live pools

    function test_m5_hardFeeCeilings() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        PoseidonHook.Config memory c = _cfg();
        c.maxFee = 100_001; // v1 allowed up to 49.99%
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setConfig(k, c);
        c = _cfg();
        c.baseFee = 10_001;
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setConfig(k, c);
        c = _cfg();
        c.openBps = 9001;
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setConfig(k, c);
        c = _cfg();
        c.sampleSecs = 2 days;
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setConfig(k, c);
        c.sampleSecs = 60;
        c.maxFee = 100_000;
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setTemplate(_withMaxFee(c, 200_000));
    }

    function _withMaxFee(PoseidonHook.Config memory c, uint24 f) internal pure returns (PoseidonHook.Config memory) {
        c.maxFee = f;
        return c;
    }

    function test_m5_decimalsAreReadFromTheToken() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        PoseidonHook.Config memory c = _cfg();
        c.dec1 = 6; // the token says 18: v1 took the owner's word and mispriced by 1e12
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setConfig(k, c);
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setToken(Currency.unwrap(currency0), PoseidonHook.TokenInfo({asset: HYPE, dec: 8, listed: true, usd: false}));
        // an address with no decimals() cannot be configured at all
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setToken(address(0xDEAD), PoseidonHook.TokenInfo({asset: HYPE, dec: 18, listed: true, usd: false}));
        // native HYPE is 18
        MockERC20 usd = new MockERC20("USD", "USD", 6);
        PoolKey memory n = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(usd)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        c = _cfg();
        c.dec1 = 6;
        hook.setConfig(n, c);
        c.dec0 = 6;
        vm.expectRevert(PoseidonHook.BadConfig.selector);
        hook.setConfig(n, c);
    }

    function test_m5_livePool_identityCanNeverChange() public {
        PoseidonHook.Config memory c = _cfg();
        c.asset = 7;
        vm.expectRevert(PoseidonHook.PoolIsLive.selector);
        hook.setConfig(key, c);
        c = _cfg();
        c.baseIs0 = false;
        vm.expectRevert(PoseidonHook.PoolIsLive.selector);
        hook.setConfig(key, c);
    }

    function test_m5_livePool_raisingFeesWaitsForTheDelay() public {
        PoseidonHook.Config memory c = _cfg();
        c.baseFee = 9000;
        hook.setConfig(key, c);
        assertEq(hook.configs(id).baseFee, 3000, "not applied");
        assertEq(hook.pendingConfigs(id).baseFee, 9000);
        (uint24 fee,,) = hook.quoteFee(key, true);
        assertEq(fee, 3000);

        vm.expectRevert(PoseidonHook.TooEarly.selector);
        hook.applyConfig(key);
        vm.warp(block.timestamp + 1 days);
        vm.prank(address(0xBEEF)); // anyone
        hook.applyConfig(key);
        assertEq(hook.configs(id).baseFee, 9000);
        assertEq(hook.pendingConfigAt(id), 0);
        vm.expectRevert(PoseidonHook.NothingScheduled.selector);
        hook.applyConfig(key);
    }

    function test_m5_livePool_everyFeeRaisingFieldIsDelayed() public {
        PoseidonHook.Config memory c = _cfg();
        c.maxFee = 100_000 - 1;
        c.slope = 50;
        c.captureBps = 4000;
        c.openBps = 4000;
        c.calmBps = 30;
        hook.setConfig(key, c); // only lowers: applies at once
        assertEq(hook.configs(id).captureBps, 4000);
        assertEq(hook.pendingConfigAt(id), 0);

        PoseidonHook.Config memory base = hook.configs(id);
        for (uint256 i; i < 9; ++i) {
            c = hook.configs(id);
            if (i == 0) c.maxFee += 1;
            if (i == 1) c.slope += 1;
            if (i == 2) c.captureBps += 1;
            if (i == 3) c.openBps += 1;
            if (i == 4) c.calmBps -= 1;
            if (i == 5) c.imbalanceBps += 1;
            if (i == 6) c.source = PoseidonHook.PriceSource.Mark;
            if (i == 7) c.openBps = 0; // turning the credit off makes closers pay again
            if (i == 8) c.sampleSecs += 1;
            hook.setConfig(key, c);
            assertGt(hook.pendingConfigAt(id), 0, "scheduled");
            assertEq(keccak256(abi.encode(hook.configs(id))), keccak256(abi.encode(base)), "live config untouched");
            hook.cancelConfig(key);
            assertEq(hook.pendingConfigAt(id), 0);
        }
    }

    function test_m5_onlyOwnerSchedulesAndCancels() public {
        PoseidonHook.Config memory c = _cfg();
        c.baseFee = 9000;
        hook.setConfig(key, c);
        vm.prank(address(0xBEEF));
        vm.expectRevert(PoseidonHook.NotOwner.selector);
        hook.cancelConfig(key);
        vm.prank(address(0xBEEF));
        vm.expectRevert(PoseidonHook.NotOwner.selector);
        hook.setConfig(key, c);
    }

    // ------------------------------------------------------ redeeming the 6909 claims

    function test_claims_treasuryWalletRedeemsItsCut() public {
        _swap(true, -10e18);
        uint256 amount = _troy(currency1);
        assertGt(amount, 0);
        address token = Currency.unwrap(currency1);

        // no approval: the helper cannot touch the claims
        vm.prank(treasury);
        vm.expectRevert();
        claims.redeem(currency1, amount, treasury);

        vm.prank(treasury);
        manager.approve(address(claims), currency1.toId(), amount);
        // the approval only works for the holder: a stranger burns nothing but their own claims
        vm.prank(address(0xBAD));
        vm.expectRevert();
        claims.redeem(currency1, amount, address(0xBAD));

        vm.prank(treasury);
        assertEq(claims.redeemAll(currency1, treasury), amount);
        assertEq(MockERC20(token).balanceOf(treasury), amount);
        assertEq(_troy(currency1), 0);
        assertEq(MockERC20(token).balanceOf(address(claims)), 0);
    }

    function test_claims_operatorApprovalAndZeroAmount() public {
        _swap(true, -10e18);
        uint256 amount = _troy(currency1);
        vm.startPrank(treasury);
        manager.setOperator(address(claims), true);
        claims.redeem(currency1, amount / 2, address(0xCAFE));
        vm.expectRevert(TroyClaims.ZeroAmount.selector);
        claims.redeem(currency1, 0, treasury);
        vm.stopPrank();
        assertEq(MockERC20(Currency.unwrap(currency1)).balanceOf(address(0xCAFE)), amount / 2);
        vm.expectRevert(TroyClaims.NotPoolManager.selector);
        claims.unlockCallback("");
    }
}
