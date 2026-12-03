// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TroyLiquidityZ, TroyLiquidityZap} from "../src/TroyLiquidityZ.sol";
import {TroyLiquidityZ2, TroyLiquidityZap2} from "../src/TroyLiquidityZ2.sol";

/// Offline tests for the v2 one-signature zap (collect + compound) on a local PoolManager: native
/// HYPE as currency0, a mock token as currency1, a hookless full-range-seeded pool (tickSpacing 200).
contract TroyLiquidityZ2Test is Test, Deployers {
    using StateLibrary for IPoolManager;

    MockERC20 token;
    PoolKey pkey;
    TroyLiquidityZap2 zapper;
    address user = makeAddr("user");
    address stranger = makeAddr("stranger");
    int24 constant LO = -887200;
    int24 constant HI = 887200;
    uint16 constant BAND = 150; // 1.5%, the app's MAX_REF_MOVE

    function setUp() public {
        deployFreshManagerAndRouters();
        token = new MockERC20("TROY", "TROY", 18);
        token.mint(address(this), 10_000_000e18);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);
        token.approve(address(swapRouter), type(uint256).max);
        vm.deal(address(this), 100_000 ether);
        pkey = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(token)), 5000, 200, IHooks(address(0)));
        manager.initialize(pkey, SQRT_PRICE_1_4); // 4 TROY per HYPE
        modifyLiquidityRouter.modifyLiquidity{value: 2_000 ether}(pkey, ModifyLiquidityParams(LO, HI, 1_000e18, 0), "");
        zapper = new TroyLiquidityZap2(manager, pkey);
        vm.deal(user, 100 ether);
        vm.deal(stranger, 100 ether);
    }

    function _sp() internal view returns (uint160 s) {
        (s,,,) = manager.getSlot0(pkey.toId());
    }

    function _posL(address w) internal view returns (uint128) {
        return manager.getPositionLiquidity(pkey.toId(), Position.calculatePositionKey(w, LO, HI, bytes32(0)));
    }

    function _zap(uint256 amt) internal returns (TroyLiquidityZ2 w, uint128 L, uint256 out) {
        uint160 sp = _sp();
        vm.prank(user);
        address a;
        (a, L, out) = zapper.zap{value: amt}(sp, BAND, 0, block.timestamp + 60);
        w = TroyLiquidityZ2(payable(a));
    }

    /// fees the position has accrued (what modify(0) will pay out)
    function _owed(address w) internal view returns (uint256 f0, uint256 f1) {
        (uint128 L, uint256 last0, uint256 last1) = manager.getPositionInfo(pkey.toId(), w, LO, HI, bytes32(0));
        (uint256 in0, uint256 in1) = manager.getFeeGrowthInside(pkey.toId(), LO, HI);
        unchecked {
            f0 = FullMath.mulDiv(in0 - last0, L, FixedPoint128.Q128);
            f1 = FullMath.mulDiv(in1 - last1, L, FixedPoint128.Q128);
        }
    }

    /// trade volume through the pool from the test contract: HYPE fees on buys, TROY fees on sells
    function _volume(uint256 hypeIn, uint256 troyIn) internal {
        if (hypeIn > 0) swap(pkey, true, -int256(hypeIn), "");
        if (troyIn > 0) swap(pkey, false, -int256(troyIn), "");
    }

    // ---------------------------------------------------------------- v1 compatibility

    /// The app's calldata for the owner functions and the factory keeps working unchanged.
    function test_selectorsMatchV1() public pure {
        assertEq(TroyLiquidityZ2.swap.selector, TroyLiquidityZ.swap.selector);
        assertEq(TroyLiquidityZ2.modify.selector, TroyLiquidityZ.modify.selector);
        assertEq(TroyLiquidityZ2.exit.selector, TroyLiquidityZ.exit.selector);
        assertEq(TroyLiquidityZ2.withdraw.selector, TroyLiquidityZ.withdraw.selector);
        assertEq(TroyLiquidityZap2.zap.selector, TroyLiquidityZap.zap.selector);
        assertEq(TroyLiquidityZap2.nextWallet.selector, TroyLiquidityZap.nextWallet.selector);
        assertEq(TroyLiquidityZap2.walletAt.selector, TroyLiquidityZap.walletAt.selector);
        // the ones the app pins in troymain.js
        assertEq(TroyLiquidityZ2.swap.selector, bytes4(0x07fc7ae3));
        assertEq(TroyLiquidityZ2.modify.selector, bytes4(0xad776847));
        assertEq(TroyLiquidityZ2.withdraw.selector, bytes4(0xf3fef3a3));
        assertEq(TroyLiquidityZ2.exit.selector, bytes4(0xa2c46246));
        assertEq(TroyLiquidityZap2.zap.selector, bytes4(0xecc5ec15));
    }

    function test_versionAndKey() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        assertEq(w.version(), 2);
        assertEq(zapper.version(), 2);
        assertEq(keccak256(abi.encode(w.poolKey())), keccak256(abi.encode(pkey)));
    }

    // ---------------------------------------------------------------- happy path (as v1)

    function test_zap_happyPath() public {
        address predicted = zapper.nextWallet(user);
        uint128 poolL0 = manager.getLiquidity(pkey.toId());
        uint256 h0 = user.balance;
        (TroyLiquidityZ2 w, uint128 L, uint256 out) = _zap(1 ether);
        assertEq(address(w), predicted, "CREATE2 address known before signing");
        assertEq(w.owner(), user);
        assertEq(w.factory(), address(zapper));
        assertGt(L, 0);
        assertGt(out, 0);
        assertEq(_posL(address(w)), L, "position held by the wallet");
        assertEq(manager.getLiquidity(pkey.toId()), poolL0 + L);
        assertEq(zapper.created(user), 1);
        assertGt(h0 - user.balance, 0.99 ether);
        assertLe(h0 - user.balance, 1 ether);
    }

    function test_zap_dustRefundedToOwner() public {
        uint256 t0 = token.balanceOf(user);
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        assertEq(address(w).balance, 0, "no idle HYPE in the wallet");
        assertEq(token.balanceOf(address(w)), 0, "no idle TROY in the wallet");
        assertGt(token.balanceOf(user) - t0, 0, "TROY dust went to the owner");
        assertEq(address(zapper).balance, 0, "factory holds nothing");
        assertEq(token.balanceOf(address(zapper)), 0);
    }

    function test_twoZaps_twoWallets() public {
        (TroyLiquidityZ2 a,,) = _zap(1 ether);
        (TroyLiquidityZ2 b,,) = _zap(1 ether);
        assertTrue(address(a) != address(b));
        assertEq(zapper.walletAt(user, 0), address(a));
        assertEq(zapper.walletAt(user, 1), address(b));
    }

    // ---------------------------------------------------------------- afterwards: owner only

    function test_onlyOwner_everything() public {
        (TroyLiquidityZ2 w, uint128 L,) = _zap(1 ether);
        _volume(10 ether, 40e18);
        uint160 sp = _sp();
        address[3] memory others = [stranger, address(zapper), address(this)];
        for (uint256 i; i < 3; i++) {
            vm.startPrank(others[i]);
            vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
            w.exit(pkey);
            vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
            w.withdraw(address(0), 1);
            vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
            w.modify(pkey, LO, HI, -int256(uint256(L)));
            vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
            w.swap(pkey, true, 1, 0);
            vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
            w.collect();
            vm.expectRevert(TroyLiquidityZ2.NotOwner.selector);
            w.compound(sp, BAND, 0);
            vm.stopPrank();
        }
        vm.expectRevert(TroyLiquidityZ2.NotPM.selector);
        w.unlockCallback("");
        // nothing moved
        assertEq(_posL(address(w)), L);
    }

    function test_ownerExits() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        uint256 h0 = user.balance;
        uint256 t0 = token.balanceOf(user);
        vm.prank(user);
        w.exit(pkey);
        assertEq(_posL(address(w)), 0, "position removed");
        assertGt(user.balance - h0, 0.49 ether, "HYPE back");
        assertGt(token.balanceOf(user) - t0, 0, "TROY back");
        assertEq(address(w).balance, 0);
        assertEq(token.balanceOf(address(w)), 0);
    }

    function test_ownerWithdrawsStrayFunds() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        vm.deal(address(w), 0.3 ether);
        token.transfer(address(w), 5e18);
        uint256 h0 = user.balance;
        vm.startPrank(user);
        w.withdraw(address(0), 0.3 ether);
        w.withdraw(address(token), 5e18);
        vm.stopPrank();
        assertEq(user.balance - h0, 0.3 ether);
        assertEq(token.balanceOf(address(w)), 0);
    }

    /// The v1 multi-step collect path (modify 0 then withdraw) still works on v2.
    function test_v1CollectPathStillWorks() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        _volume(10 ether, 0);
        (uint256 f0,) = _owed(address(w));
        vm.startPrank(user);
        w.modify(pkey, LO, HI, 0);
        assertEq(address(w).balance, f0);
        w.withdraw(address(0), f0);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- collect

    function test_collect_sendsFeesToOwnerInOneCall() public {
        (TroyLiquidityZ2 w, uint128 L,) = _zap(1 ether);
        _volume(20 ether, 80e18);
        (uint256 f0, uint256 f1) = _owed(address(w));
        assertGt(f0, 0);
        assertGt(f1, 0);
        uint256 h0 = user.balance;
        uint256 t0 = token.balanceOf(user);
        vm.expectEmit(address(w));
        emit TroyLiquidityZ2.Collected(f0, f1);
        vm.prank(user);
        uint256 g = gasleft();
        (uint256 ho, uint256 to) = w.collect();
        g -= gasleft();
        console.log("collect execution gas (local pool):", g);
        assertEq(ho, f0, "all HYPE fees");
        assertEq(to, f1, "all TROY fees");
        assertEq(user.balance - h0, f0);
        assertEq(token.balanceOf(user) - t0, f1);
        assertEq(address(w).balance, 0, "no idle HYPE");
        assertEq(token.balanceOf(address(w)), 0, "no idle TROY");
        assertEq(_posL(address(w)), L, "position stays in the pool");
        (f0, f1) = _owed(address(w));
        assertEq(f0 + f1, 0, "nothing left to collect");
    }

    function test_collect_zeroFees_doesNotRevert() public {
        (TroyLiquidityZ2 w, uint128 L,) = _zap(1 ether);
        uint256 h0 = user.balance;
        vm.prank(user);
        (uint256 ho, uint256 to) = w.collect();
        assertEq(ho, 0);
        assertEq(to, 0);
        assertEq(user.balance, h0);
        assertEq(_posL(address(w)), L);
    }

    /// With no position (after exit) collect is a plain sweep: no zero-delta modify on an empty
    /// position (which v4 refuses).
    function test_collect_afterExit_sweepsIdle() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        vm.prank(user);
        w.exit(pkey);
        vm.deal(address(w), 0.2 ether);
        token.transfer(address(w), 3e18);
        uint256 h0 = user.balance;
        vm.prank(user);
        (uint256 ho, uint256 to) = w.collect();
        assertEq(ho, 0.2 ether);
        assertEq(to, 3e18);
        assertEq(user.balance - h0, 0.2 ether);
        assertEq(address(w).balance, 0);
        assertEq(token.balanceOf(address(w)), 0);
    }

    function test_collect_includesStrayFunds() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        _volume(10 ether, 0);
        (uint256 f0,) = _owed(address(w));
        vm.deal(address(w), 0.1 ether);
        vm.prank(user);
        (uint256 ho,) = w.collect();
        assertEq(ho, f0 + 0.1 ether);
        assertEq(address(w).balance, 0);
    }

    // ---------------------------------------------------------------- compound

    function test_compound_increasesLiquidity_bothSidesFees() public {
        (TroyLiquidityZ2 w, uint128 L0,) = _zap(1 ether);
        _volume(20 ether, 80e18);
        uint256 h0 = user.balance;
        uint256 t0 = token.balanceOf(user);
        uint160 sp = _sp();
        vm.prank(user);
        uint256 g = gasleft();
        (uint128 dL,) = w.compound(sp, BAND, 0);
        g -= gasleft();
        console.log("compound execution gas (local pool):", g);
        assertGt(dL, 0);
        assertEq(_posL(address(w)), L0 + dL, "added to the same position");
        assertEq(address(w).balance, 0, "no idle HYPE");
        assertEq(token.balanceOf(address(w)), 0, "no idle TROY");
        assertGe(user.balance, h0, "dust (if any) to owner, nothing taken");
        assertGe(token.balanceOf(user), t0);
        (uint256 f0, uint256 f1) = _owed(address(w));
        assertEq(f0 + f1, 0, "fees consumed");
    }

    /// Only HYPE fees (buys only): compound swaps the HYPE excess into TROY.
    function test_compound_hypeHeavy_swapsHypeIn() public {
        (TroyLiquidityZ2 w, uint128 L0,) = _zap(1 ether);
        _volume(30 ether, 0);
        (uint256 f0, uint256 f1) = _owed(address(w));
        assertGt(f0, 0);
        assertEq(f1, 0);
        uint160 sp = _sp();
        uint256 t0 = token.balanceOf(user);
        vm.prank(user);
        (uint128 dL, uint256 out) = w.compound(sp, BAND, 0);
        assertGt(out, 0, "bought TROY");
        assertGt(dL, 0);
        assertEq(_posL(address(w)), L0 + dL);
        // rebalanced: little of the bought TROY comes back as dust
        assertLe(token.balanceOf(user) - t0, out / 50, "little TROY left over");
        assertEq(address(w).balance, 0);
        assertEq(token.balanceOf(address(w)), 0);
    }

    /// Only TROY fees (sells only): compound swaps the TROY excess into HYPE.
    function test_compound_tokenHeavy_swapsTokenIn() public {
        (TroyLiquidityZ2 w, uint128 L0,) = _zap(1 ether);
        _volume(0, 120e18);
        (uint256 f0, uint256 f1) = _owed(address(w));
        assertEq(f0, 0);
        assertGt(f1, 0);
        uint160 sp = _sp();
        uint256 h0 = user.balance;
        vm.prank(user);
        (uint128 dL, uint256 out) = w.compound(sp, BAND, 0);
        assertGt(out, 0, "bought HYPE");
        assertGt(dL, 0);
        assertEq(_posL(address(w)), L0 + dL);
        assertLe(user.balance - h0, out / 50, "little HYPE left over");
        assertEq(address(w).balance, 0);
        assertEq(token.balanceOf(address(w)), 0);
    }

    function test_compound_minOut_reverts() public {
        (TroyLiquidityZ2 w, uint128 L0,) = _zap(1 ether);
        _volume(20 ether, 0);
        uint160 sp = _sp();
        // simulate, then demand more than the simulation gave
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        (, uint256 simOut) = w.compound(sp, BAND, 0);
        vm.revertToState(snap);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.Slippage.selector);
        w.compound(sp, BAND, simOut + 1);
        // with the simulated output it passes
        vm.prank(user);
        w.compound(sp, BAND, simOut * 99 / 100);
        assertGt(_posL(address(w)), L0);
    }

    function test_compound_priceOutsideBand_reverts() public {
        (TroyLiquidityZ2 w, uint128 L0,) = _zap(1 ether);
        _volume(5 ether, 0);
        uint160 ref = _sp();
        _volume(40 ether, 0); // price moves ~4% after the user looked
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        w.compound(ref, BAND, 0);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        w.compound(0, BAND, 0);
        assertEq(_posL(address(w)), L0, "untouched");
    }

    function test_compound_bandEdges() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        _volume(10 ether, 40e18);
        uint160 sp = _sp();
        uint160 refUp14 = uint160(uint256(sp) * 1e9 / 1_006_976_670); // sqrt(1.014)
        uint160 refUp16 = uint160(uint256(sp) * 1e9 / 1_007_968_253); // sqrt(1.016)
        uint160 refDn14 = uint160(uint256(sp) * 1e9 / 992_975_327);   // sqrt(0.986)
        uint160 refDn16 = uint160(uint256(sp) * 1e9 / 991_967_741);   // sqrt(0.984)
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        w.compound(refUp14, BAND, 0);
        vm.revertToState(snap);
        vm.prank(user);
        w.compound(refDn14, BAND, 0);
        vm.revertToState(snap);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        w.compound(refUp16, BAND, 0);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        w.compound(refDn16, BAND, 0);
    }

    function test_compound_noFees_reverts() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        uint160 sp = _sp();
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.NothingToCompound.selector);
        w.compound(sp, BAND, 0);
    }

    /// collect then exit: everything back, nothing stays
    function test_collectThenExit_returnsEverything() public {
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        _volume(20 ether, 80e18);
        vm.startPrank(user);
        w.collect();
        w.exit(pkey);
        vm.stopPrank();
        assertEq(_posL(address(w)), 0);
        assertEq(address(w).balance, 0);
        assertEq(token.balanceOf(address(w)), 0);
    }

    // ---------------------------------------------------------------- zap access (as v1)

    function test_zap_strangerCannotCallWalletZap() public {
        uint160 sp0 = _sp();
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        vm.prank(stranger);
        vm.expectRevert(TroyLiquidityZ2.NotFactory.selector);
        w.zap(sp0, BAND, 0);
        vm.prank(user); // not even the owner
        vm.expectRevert(TroyLiquidityZ2.NotFactory.selector);
        w.zap(sp0, BAND, 0);
    }

    function test_zap_factoryCannotZapTwice() public {
        uint160 sp0 = _sp();
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        vm.deal(address(w), 1 ether);
        vm.prank(address(zapper));
        vm.expectRevert(TroyLiquidityZ2.ZapClosed.selector);
        w.zap(sp0, BAND, 0);
    }

    function test_zap_onlyInCreationTx() public {
        uint160 sp0 = _sp();
        TroyLiquidityZ2 w = new TroyLiquidityZ2{value: 1 ether}(manager, user, pkey);
        vm.expectRevert(TroyLiquidityZ2.ZapClosed.selector);
        w.zap(sp0, BAND, 0);
        assertEq(address(w).balance, 1 ether, "untouched; the owner can withdraw");
        vm.prank(user);
        w.withdraw(address(0), 1 ether);
    }

    function test_zap_onceOnly_inCreationTx() public {
        DoubleZapper2 d = new DoubleZapper2();
        uint160 sp0 = _sp();
        vm.expectRevert(TroyLiquidityZ2.ZapClosed.selector);
        d.run{value: 2 ether}(manager, pkey, sp0, user);
    }

    function test_zap_otherFactoryCannotZapThisWallet() public {
        uint160 sp0 = _sp();
        TroyLiquidityZap2 other = new TroyLiquidityZap2(manager, pkey);
        (TroyLiquidityZ2 w,,) = _zap(1 ether);
        vm.prank(address(other));
        vm.expectRevert(TroyLiquidityZ2.NotFactory.selector);
        w.zap(sp0, BAND, 0);
    }

    // ---------------------------------------------------------------- guards: all-or-nothing (as v1)

    function test_revert_zeroValue() public {
        uint160 sp0 = _sp();
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZap2.ZeroValue.selector);
        zapper.zap(sp0, BAND, 0, block.timestamp + 60);
    }

    function test_revert_expired() public {
        uint160 sp0 = _sp();
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZap2.Expired.selector);
        zapper.zap{value: 1 ether}(sp0, BAND, 0, block.timestamp - 1);
    }

    function test_revert_minOut() public {
        uint160 sp0 = _sp();
        uint256 h0 = user.balance;
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.Slippage.selector);
        zapper.zap{value: 1 ether}(sp0, BAND, type(uint256).max, block.timestamp + 60);
        assertEq(user.balance, h0, "nothing spent");
        assertEq(zapper.created(user), 0, "counter rolled back too");
    }

    function test_revert_priceOutsideBand() public {
        uint160 ref = _sp();
        swap(pkey, true, -int256(40 ether), "");
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        zapper.zap{value: 1 ether}(ref, BAND, 0, block.timestamp + 60);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        zapper.zap{value: 1 ether}(0, BAND, 0, block.timestamp + 60);
    }

    function test_priceBandEdges() public {
        uint160 sp = _sp();
        uint160 refUp14 = uint160(uint256(sp) * 1e9 / 1_006_976_670);
        uint160 refUp16 = uint160(uint256(sp) * 1e9 / 1_007_968_253);
        uint160 refDn14 = uint160(uint256(sp) * 1e9 / 992_975_327);
        uint160 refDn16 = uint160(uint256(sp) * 1e9 / 991_967_741);
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        zapper.zap{value: 0.1 ether}(refUp14, BAND, 0, block.timestamp + 60);
        vm.revertToState(snap);
        vm.prank(user);
        zapper.zap{value: 0.1 ether}(refDn14, BAND, 0, block.timestamp + 60);
        vm.revertToState(snap);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        zapper.zap{value: 0.1 ether}(refUp16, BAND, 0, block.timestamp + 60);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ2.PriceMoved.selector);
        zapper.zap{value: 0.1 ether}(refDn16, BAND, 0, block.timestamp + 60);
    }

    function test_factoryRefusesNonHypePool() public {
        PoolKey memory bad = PoolKey(Currency.wrap(address(token)), Currency.wrap(address(0xdead)), 3000, 60, IHooks(address(0)));
        vm.expectRevert(bytes("HYPE pools only"));
        new TroyLiquidityZap2(manager, bad);
        vm.expectRevert(TroyLiquidityZ2.NotHypePool.selector);
        new TroyLiquidityZ2(manager, user, bad);
    }
}

/// Creates a v2 wallet and tries to zap it twice in the same transaction.
contract DoubleZapper2 {
    function run(IPoolManager pm, PoolKey calldata k, uint160 ref, address owner) external payable {
        TroyLiquidityZ2 w = new TroyLiquidityZ2{value: msg.value}(pm, owner, k);
        w.zap(ref, 150, 0);
        w.zap(ref, 150, 0);
    }
}
