// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IERC20Minimal} from "v4-core/src/interfaces/external/IERC20Minimal.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

import {TroyLiquidityZ2, TroyLiquidityZap2} from "../../src/TroyLiquidityZ2.sol";

/// v2 zap + one-call collect / compound against live Elysium: the real PoolManager and TROY's main
/// pool (Montra hook, dynamic fee). Fees come from swaps a trader makes through the pool in the fork.
/// Run: forge test --match-path test/fork/TroyLiquidityZ2.fork.t.sol --out out-zap2 --cache-path cache-zap2 \
///        --fork-url https://rpc.elysium.kinetiq.xyz -vv
contract TroyLiquidityZ2Fork is Test {
    using StateLibrary for IPoolManager;

    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    bytes32 constant POOL_ID = 0x24063109d94aeb152bf89c14a6f5a2e98a4a8b7e3270f6fc012692f77065169f;
    int24 constant LO = -887200;
    int24 constant HI = 887200;
    uint16 constant BAND = 150; // app MAX_REF_MOVE 1.5%
    uint256 constant AMT = 0.05 ether;

    address user = makeAddr("user");
    address trader = makeAddr("trader");
    PoolKey key;
    TroyLiquidityZap2 zapper;
    PoolSwapTest router;

    function setUp() public {
        require(block.chainid == 99901, "run with --fork-url https://rpc.elysium.kinetiq.xyz");
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(TROY), 8388608, 200, IHooks(MONTRA_HOOK));
        zapper = new TroyLiquidityZap2(PM, key);
        router = new PoolSwapTest(PM);
        vm.deal(user, 10 ether);
        vm.deal(trader, 100 ether);
        deal(TROY, trader, 1_000_000e18);
        vm.prank(trader);
        IERC20Minimal(TROY).approve(address(router), type(uint256).max);
    }

    function _sp() internal view returns (uint160 s) {
        (s,,,) = PM.getSlot0(key.toId());
    }

    function _posL(address w) internal view returns (uint128) {
        return PM.getPositionLiquidity(key.toId(), Position.calculatePositionKey(w, LO, HI, bytes32(0)));
    }

    function _owed(address w) internal view returns (uint256 f0, uint256 f1) {
        (uint128 L, uint256 last0, uint256 last1) = PM.getPositionInfo(key.toId(), w, LO, HI, bytes32(0));
        (uint256 in0, uint256 in1) = PM.getFeeGrowthInside(key.toId(), LO, HI);
        unchecked {
            f0 = FullMath.mulDiv(in0 - last0, L, FixedPoint128.Q128);
            f1 = FullMath.mulDiv(in1 - last1, L, FixedPoint128.Q128);
        }
    }

    function _zap() internal returns (TroyLiquidityZ2 w, uint128 L, uint256 out) {
        uint160 ref = _sp();
        vm.prank(user);
        address a;
        (a, L, out) = zapper.zap{value: AMT}(ref, BAND, 0, block.timestamp + 300);
        w = TroyLiquidityZ2(payable(a));
    }

    /// a trader buys TROY with `hype` and sells back `troy` through the live pool
    function _trade(uint256 hype, uint256 troy) internal {
        PoolSwapTest.TestSettings memory ts = PoolSwapTest.TestSettings(false, false);
        vm.startPrank(trader);
        router.swap{value: hype}(key, SwapParams(true, -int256(hype), TickMath.MIN_SQRT_PRICE + 1), ts, "");
        router.swap(key, SwapParams(false, -int256(troy), TickMath.MAX_SQRT_PRICE - 1), ts, "");
        vm.stopPrank();
    }

    function _troyFor(uint256 hype) internal view returns (uint256) {
        uint256 sp = _sp();
        return FullMath.mulDiv(FullMath.mulDiv(hype, sp, 1 << 96), sp, 1 << 96);
    }

    function test_fork_keyMatchesLivePool() public view {
        assertEq(PoolId.unwrap(key.toId()), POOL_ID, "key hashes to the app's POOL_ID");
        assertEq(keccak256(abi.encode(zapper.poolKey())), keccak256(abi.encode(key)));
        assertGt(_sp(), 0, "pool initialised");
        assertGt(PM.getLiquidity(key.toId()), 0, "pool has liquidity");
    }

    function test_fork_zap_fees_collect_thenExit() public {
        uint128 poolL0 = PM.getLiquidity(key.toId());
        (TroyLiquidityZ2 w, uint128 L, uint256 bought) = _zap();
        assertEq(address(w), zapper.walletAt(user, 0));
        assertEq(w.version(), 2);
        assertEq(address(w).balance, 0);
        assertEq(IERC20Minimal(TROY).balanceOf(address(w)), 0);
        console.log("pool liquidity before zap", poolL0);
        console.log("wallet liquidity", L);

        // zero fees: collect does not revert, sends nothing
        vm.prank(user);
        (uint256 z0, uint256 z1) = w.collect();
        assertEq(z0 + z1, 0, "nothing accrued yet");

        _trade(1 ether, _troyFor(1 ether));
        (uint256 f0, uint256 f1) = _owed(address(w));
        console.log("owed HYPE fees (wei)", f0);
        console.log("owed TROY fees (wei)", f1);
        assertGt(f0, 0, "HYPE fees accrued");
        assertGt(f1, 0, "TROY fees accrued");

        // strangers and the factory cannot collect or compound
        vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
        w.collect();
        vm.prank(address(zapper));
        vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
        w.collect();
        uint160 sp = _sp();
        vm.prank(trader);
        vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
        w.compound(sp, BAND, 0);

        uint256 h0 = user.balance;
        uint256 t0 = IERC20Minimal(TROY).balanceOf(user);
        vm.prank(user);
        uint256 g = gasleft();
        (uint256 ho, uint256 to) = w.collect();
        g -= gasleft();
        console.log("collect execution gas (live pool, excl. 21k base):", g);
        console.log("collected HYPE (wei)", ho);
        console.log("collected TROY (wei)", to);
        assertEq(ho, f0, "all HYPE fees, one call");
        assertEq(to, f1, "all TROY fees, one call");
        assertEq(user.balance - h0, ho);
        assertEq(IERC20Minimal(TROY).balanceOf(user) - t0, to);
        assertEq(address(w).balance, 0, "no idle HYPE");
        assertEq(IERC20Minimal(TROY).balanceOf(address(w)), 0, "no idle TROY");
        assertEq(_posL(address(w)), L, "position stays");

        _exitAndCheck(w, poolL0, bought);
    }

    /// exit still returns everything
    function _exitAndCheck(TroyLiquidityZ2 w, uint128 poolL0, uint256 bought) internal {
        uint256 h1 = user.balance;
        uint256 t1 = IERC20Minimal(TROY).balanceOf(user);
        vm.prank(user);
        w.exit(key);
        assertEq(_posL(address(w)), 0, "position removed");
        assertEq(PM.getLiquidity(key.toId()), poolL0, "pool back to before");
        console.log("exit: HYPE back", user.balance - h1);
        console.log("exit: TROY back", IERC20Minimal(TROY).balanceOf(user) - t1);
        assertGt(user.balance - h1, AMT * 40 / 100, "about half the HYPE back");
        assertGt(IERC20Minimal(TROY).balanceOf(user) - t1, bought * 85 / 100, "about the TROY bought back");
        assertEq(address(w).balance, 0);
        assertEq(IERC20Minimal(TROY).balanceOf(address(w)), 0);
    }

    function test_fork_compound() public {
        (TroyLiquidityZ2 w, uint128 L,) = _zap();
        _trade(2 ether, _troyFor(2 ether));
        uint160 sp = _sp();

        // the page simulates first, then sends with 1% slippage on the simulated swap output
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        (, uint256 simOut) = w.compound(sp, BAND, 0);
        vm.revertToState(snap);

        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        w.compound(uint160(uint256(sp) * 1010 / 1000), BAND, 0);

        vm.prank(user);
        uint256 g = gasleft();
        (uint128 dL, uint256 out) = w.compound(sp, BAND, simOut * 99 / 100);
        g -= gasleft();
        console.log("compound execution gas (live pool, excl. 21k base):", g);
        console.log("compound liquidity added", dL);
        console.log("compound swap out", out);
        assertGt(dL, 0, "liquidity increased");
        assertEq(_posL(address(w)), L + dL);
        assertEq(address(w).balance, 0, "no idle HYPE");
        assertEq(IERC20Minimal(TROY).balanceOf(address(w)), 0, "no idle TROY");
    }

    function test_fork_codeSizes() public view {
        console.log("TroyLiquidityZ2 initcode bytes:  ", type(TroyLiquidityZ2).creationCode.length);
        console.log("TroyLiquidityZap2 runtime bytes:", address(zapper).code.length);
    }
}
