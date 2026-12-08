// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";

import {PoseidonHook} from "../src/PoseidonHook.sol";
import {MockElysiumCore} from "../src/mocks/MockElysiumCore.sol";
import {ICoreRead} from "../src/interfaces/IElysiumCore.sol";

/// Two drip findings from an internal audit (F-1 stale clock, F-2 vesting with no liquidity in range),
/// reproduced on PoseidonHook's opening-charge drip. Both tests failed before the fix.
/// base = currency0, USD = currency1, pool at $1, 1000e18 liquidity in +-6000 ticks.
contract PoseidonDripAuditTest is Test, Deployers {
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    MockElysiumCore core;
    PoseidonHook hook;
    PoolId id;
    uint32 constant HYPE = 159;
    uint160 constant FLAGS = uint160((1 << 13) | (1 << 11) | (1 << 7) | (1 << 6) | (1 << 2));
    address constant ATTACKER = address(0xA77AC);

    function _cfg() internal pure returns (PoseidonHook.Config memory c) {
        c = PoseidonHook.Config({
            asset: HYPE, baseIs0: true, dec0: 18, dec1: 18,
            baseFee: 3000, maxFee: 100_000, calmBps: 20, slope: 100,
            depthBps: 50, imbalanceBps: 100, sampleSecs: 60, captureBps: 5000,
            openBps: 5000, source: PoseidonHook.PriceSource.Oracle
        });
    }

    function setUp() public {
        vm.warp(1_000_000);
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        core = new MockElysiumCore();
        core.setOracle(HYPE, 1e8);
        core.setMark(HYPE, 1e8);
        core.setDepth(HYPE, 500e8, 500e8);
        address a = address(FLAGS | uint160(0x5707 << 16));
        deployCodeTo(
            "PoseidonHook.sol:PoseidonHook",
            abi.encode(manager, ICoreRead(address(core)), address(this), address(0x7EA5), uint16(2000)),
            a
        );
        hook = PoseidonHook(a);
        key = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(address(hook)));
        hook.setConfig(key, _cfg());
        manager.initialize(key, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-6000, 6000, 1000e18, 0), "");
        id = key.toId();

        MockERC20(Currency.unwrap(currency0)).transfer(ATTACKER, 1e24);
        MockERC20(Currency.unwrap(currency1)).transfer(ATTACKER, 1e24);
        vm.startPrank(ATTACKER);
        MockERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency0)).approve(address(modifyLiquidityRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swapTo(bool zeroForOne, int256 amount, uint160 limit) internal {
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amount, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _swap(bool zeroForOne, int256 amount) internal {
        _swapTo(zeroForOne, amount, zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT);
    }

    function _pending() internal view returns (uint256 p0, uint256 p1) {
        (uint104 a, uint104 b,) = hook.drips(id);
        return (a, b);
    }

    /// F-1 (stale drip clock). A flush that rounds to zero (a 1-wei remainder, the normal end of
    /// every drip) returned without moving the clock. A new opening charge booked on top kept that
    /// old clock, so in ONE block a just-in-time LP could add liquidity, let a victim's swap book
    /// its charge, poke a flush and take most of the fresh charge.
    function test_F1_staleDripClock_JITCannotTakeFreshCharge() public {
        _swap(true, -10e18); // opens a ~2% gap: books an opening charge (currency1)
        // let it drip down to a 1-wei remainder; tiny buys narrow the gap (no new charge) and flush
        for (uint256 i; i < 12; ++i) {
            (uint256 a, uint256 b) = _pending();
            if (a + b == 1) break;
            vm.warp(block.timestamp + 599);
            _swap(false, -1e9);
        }
        (uint256 p0, uint256 p1) = _pending();
        assertEq(p0 + p1, 1, "one wei left pending");
        vm.warp(block.timestamp + 590); // 1 * 590 / 600 = 0: the remainder cannot flush, clock goes stale

        // one block: JIT LP adds 4x the pool, a victim opens the gap further, JIT pokes a flush
        vm.prank(ATTACKER);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-6000, 6000, 4000e18, 0), "");
        (, uint256 before) = _pending();
        _swap(true, -50e18);
        (, uint256 booked) = _pending();
        uint256 charge = booked - before;
        assertGt(charge, 1e16, "the victim paid a real opening charge");
        vm.prank(ATTACKER);
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: -1e6, sqrtPriceLimitX96: MAX_PRICE_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        (, uint256 left) = _pending();
        assertGe(left, charge, "nothing of a charge vests in the block that booked it");
    }

    /// F-2 (vesting with nobody in range). A swap that pushed the price past all liquidity left
    /// its charge vesting to nobody; a dust position placed at the new price later took all of it.
    function test_F2_nothingVestsWhileNoLiquidityInRange() public {
        _swapTo(true, -10_000e18, TickMath.getSqrtPriceAtTick(-6600));
        assertEq(manager.getLiquidity(id), 0, "price sits past all liquidity");
        (, uint256 before) = _pending();
        assertGt(before, 0, "the swap booked an opening charge");
        vm.warp(block.timestamp + 600);

        vm.startPrank(ATTACKER);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-6660, -6540, 1e12, 0), "");
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: -1000, sqrtPriceLimitX96: MAX_PRICE_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
        (, uint256 left) = _pending();
        assertEq(left, before, "a dust position added after the fact collects nothing at once");
    }

    /// test/PoseidonHookV2.t.sol test_m3_drip_noLiquidityInRange_swapAndAddStillWork with the
    /// post-fix expectation: the LP leaves without a flush (no beforeRemoveLiquidity hook), a new
    /// LP joins an empty range. Add and swap still work; the drip restarts when the newcomer
    /// arrives and pays out over DRIP_SECS instead of in the block it joined.
    function test_zeroLiquidity_addAndSwapWork_payoutRestartsWithNewcomer() public {
        _swap(true, -10e18);
        vm.warp(block.timestamp + 600);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-6000, 6000, -1000e18, 0), "");
        assertEq(manager.getLiquidity(id), 0);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-6000, 6000, 10e18, 0), "");
        _swap(false, -1e15);
        (uint256 p0, uint256 p1) = _pending();
        assertGt(p0 + p1, 0, "nothing paid in the block the newcomer joined");
        vm.warp(block.timestamp + 600);
        _swap(false, -1e15);
        (p0, p1) = _pending();
        assertEq(p0 + p1, 0, "paid out once somebody has been in range for DRIP_SECS");
    }

    /// After the fix the drip still pays: the in-range LP gets the whole charge over DRIP_SECS,
    /// and claims stay equal to pending.
    function test_dripStillVestsOverDripSecs() public {
        _swap(true, -10e18);
        (, uint256 p) = _pending();
        assertGt(p, 0);
        vm.warp(block.timestamp + 300);
        _swap(false, -1e9);
        (, uint256 half) = _pending();
        assertApproxEqAbs(half, p - p * 300 / 600, 2, "half vested after half the period");
        vm.warp(block.timestamp + 600);
        _swap(false, -1e9);
        (uint256 a, uint256 b) = _pending();
        assertEq(a + b, 0, "all vested");
        assertEq(manager.balanceOf(address(hook), currency1.toId()), 0, "claims == pending");
    }
}
