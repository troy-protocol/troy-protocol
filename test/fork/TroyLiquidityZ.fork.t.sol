// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IERC20Minimal} from "v4-core/src/interfaces/external/IERC20Minimal.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {LiquidityAmounts} from "v4-core/test/utils/LiquidityAmounts.sol";

import {TroyLiquidity} from "../../src/TroyLiquidity.sol";
import {TroyLiquidityZ, TroyLiquidityZap} from "../../src/TroyLiquidityZ.sol";

/// The one-signature zap against live Elysium: the real PoolManager and TROY's main pool
/// (Montra hook, dynamic fee). Also replays today's 3-signature flow for a gas comparison.
/// Run: forge test --match-path test/fork/TroyLiquidityZ.fork.t.sol --fork-url https://rpc.elysium.kinetiq.xyz -vv
contract TroyLiquidityZFork is Test {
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
    PoolKey key;
    TroyLiquidityZap zapper;

    function setUp() public {
        require(block.chainid == 99901, "run with --fork-url https://rpc.elysium.kinetiq.xyz");
        key = PoolKey(Currency.wrap(address(0)), Currency.wrap(TROY), 8388608, 200, IHooks(MONTRA_HOOK));
        zapper = new TroyLiquidityZap(PM, key);
        vm.deal(user, 10 ether);
    }

    function _sp() internal view returns (uint160 s) {
        (s,,,) = PM.getSlot0(key.toId());
    }

    function _posL(address w) internal view returns (uint128) {
        return PM.getPositionLiquidity(key.toId(), Position.calculatePositionKey(w, LO, HI, bytes32(0)));
    }

    function test_fork_keyMatchesLivePool() public view {
        assertEq(PoolId.unwrap(key.toId()), POOL_ID, "key hashes to the app's POOL_ID");
        assertGt(_sp(), 0, "pool initialised");
        assertGt(PM.getLiquidity(key.toId()), 0, "pool has liquidity");
    }

    function test_fork_oneCallZap_thenExit() public {
        uint160 ref = _sp();
        uint128 poolL0 = PM.getLiquidity(key.toId());
        address predicted = zapper.nextWallet(user);
        uint256 h0 = user.balance;

        // simulate first (as the page would), then send with 1% slippage on the simulated output
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        (,, uint256 simOut) = zapper.zap{value: AMT}(ref, BAND, 0, block.timestamp + 300);
        vm.revertToState(snap);

        vm.prank(user);
        uint256 g = gasleft();
        (address w, uint128 L, uint256 out) = zapper.zap{value: AMT}(ref, BAND, simOut * 99 / 100, block.timestamp + 300);
        g -= gasleft();
        console.log("zap execution gas (excl. 21k base + calldata):", g);
        console.log("liquidity", L);
        console.log("TROY bought", out);

        assertEq(w, predicted);
        assertEq(TroyLiquidityZ(payable(w)).owner(), user);
        assertGt(L, 0, "live position");
        assertEq(_posL(w), L);
        assertEq(PM.getLiquidity(key.toId()), poolL0 + L);
        assertEq(w.balance, 0, "no idle HYPE");
        assertEq(IERC20Minimal(TROY).balanceOf(w), 0, "no idle TROY");
        console.log("HYPE refunded as dust (wei)", user.balance - (h0 - AMT));
        console.log("TROY refunded as dust", IERC20Minimal(TROY).balanceOf(user));

        // nobody but the owner can take it out
        vm.expectRevert(TroyLiquidityZ.NotOwner.selector);
        TroyLiquidityZ(payable(w)).exit(key);
        vm.prank(address(zapper));
        vm.expectRevert(TroyLiquidityZ.NotOwner.selector);
        TroyLiquidityZ(payable(w)).exit(key);

        uint256 h1 = user.balance;
        uint256 t1 = IERC20Minimal(TROY).balanceOf(user);
        vm.prank(user);
        TroyLiquidityZ(payable(w)).exit(key);
        assertEq(_posL(w), 0, "position removed");
        assertEq(PM.getLiquidity(key.toId()), poolL0, "pool back to before");
        uint256 hBack = user.balance - h1;
        uint256 tBack = IERC20Minimal(TROY).balanceOf(user) - t1;
        console.log("exit: HYPE back", hBack);
        console.log("exit: TROY back", tBack);
        assertGt(hBack, AMT * 45 / 100, "about half the HYPE back as HYPE");
        assertGt(tBack, out * 95 / 100, "about the TROY bought back");
        assertEq(w.balance, 0);
    }

    function test_fork_priceMoved_reverts() public {
        uint160 ref = uint160(uint256(_sp()) * 1010 / 1000); // ~2% price gap
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ.PriceMoved.selector);
        zapper.zap{value: AMT}(ref, BAND, 0, block.timestamp + 300);
    }

    function test_fork_minOut_reverts() public {
        uint160 ref = _sp();
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ.Slippage.selector);
        zapper.zap{value: AMT}(ref, BAND, type(uint256).max, block.timestamp + 300);
    }

    /// Today's flow (troymain.js open + finish): deploy+fund, swap half, modify. Execution gas of
    /// each step, for the comparison; intrinsic gas is added in the report.
    function test_fork_gas_todayThreeTxs() public {
        vm.startPrank(user);
        uint256 g = gasleft();
        TroyLiquidity w = new TroyLiquidity{value: AMT}(PM, user);
        uint256 g1 = g - gasleft();
        g = gasleft();
        w.swap(key, true, AMT / 2, 0);
        uint256 g2 = g - gasleft();
        uint256 h = address(w).balance;
        uint256 t = IERC20Minimal(TROY).balanceOf(address(w));
        uint128 L = LiquidityAmounts.getLiquidityForAmounts(_sp(), TickMath.getSqrtPriceAtTick(LO), TickMath.getSqrtPriceAtTick(HI), h, t);
        L = uint128(uint256(L) * 995 / 1000);
        g = gasleft();
        w.modify(key, LO, HI, int256(uint256(L)));
        uint256 g3 = g - gasleft();
        vm.stopPrank();
        console.log("today sig1 deploy execution gas:", g1);
        console.log("today sig2 swap execution gas:  ", g2);
        console.log("today sig3 modify execution gas:", g3);
        console.log("TroyLiquidity runtime bytes:", address(w).code.length);
        assertGt(_posL(address(w)), 0);
    }

    function test_fork_codeSizes() public view {
        console.log("TroyLiquidityZ initcode bytes: ", type(TroyLiquidityZ).creationCode.length);
        console.log("TroyLiquidityZap runtime bytes:", address(zapper).code.length);
        console.log("TroyLiquidity initcode bytes:  ", type(TroyLiquidity).creationCode.length);
    }
}
