// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TroyLiquidityZ, TroyLiquidityZap} from "../src/TroyLiquidityZ.sol";

/// Offline tests for the one-signature zap on a local PoolManager: native HYPE as currency0, a
/// mock token as currency1, a hookless full-range-seeded pool (tickSpacing 200, like TROY's).
contract TroyLiquidityZTest is Test, Deployers {
    using StateLibrary for IPoolManager;

    MockERC20 token;
    PoolKey pkey;
    TroyLiquidityZap zapper;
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
        zapper = new TroyLiquidityZap(manager, pkey);
        vm.deal(user, 100 ether);
        vm.deal(stranger, 100 ether);
    }

    function _sp() internal view returns (uint160 s) {
        (s,,,) = manager.getSlot0(pkey.toId());
    }

    function _posL(address w) internal view returns (uint128) {
        return manager.getPositionLiquidity(pkey.toId(), Position.calculatePositionKey(w, LO, HI, bytes32(0)));
    }

    function _zap(uint256 amt) internal returns (TroyLiquidityZ w, uint128 L, uint256 out) {
        uint160 sp = _sp();
        vm.prank(user);
        address a;
        (a, L, out) = zapper.zap{value: amt}(sp, BAND, 0, block.timestamp + 60);
        w = TroyLiquidityZ(payable(a));
    }

    // ---------------------------------------------------------------- happy path

    function test_zap_happyPath() public {
        address predicted = zapper.nextWallet(user);
        uint128 poolL0 = manager.getLiquidity(pkey.toId());
        uint256 h0 = user.balance;
        (TroyLiquidityZ w, uint128 L, uint256 out) = _zap(1 ether);
        assertEq(address(w), predicted, "CREATE2 address known before signing");
        assertEq(w.owner(), user);
        assertEq(w.factory(), address(zapper));
        assertGt(L, 0);
        assertGt(out, 0);
        assertEq(_posL(address(w)), L, "position held by the wallet");
        assertEq(manager.getLiquidity(pkey.toId()), poolL0 + L);
        assertEq(zapper.created(user), 1);
        // at most dust spent beyond the position: refund + position value ~ 1 HYPE less fees
        assertGt(h0 - user.balance, 0.99 ether);
        assertLe(h0 - user.balance, 1 ether);
    }

    function test_zap_dustRefundedToOwner() public {
        uint256 t0 = token.balanceOf(user);
        (TroyLiquidityZ w,,) = _zap(1 ether);
        assertEq(address(w).balance, 0, "no idle HYPE in the wallet");
        assertEq(token.balanceOf(address(w)), 0, "no idle TROY in the wallet");
        assertGt(token.balanceOf(user) - t0, 0, "TROY dust went to the owner");
        assertEq(address(zapper).balance, 0, "factory holds nothing");
        assertEq(token.balanceOf(address(zapper)), 0);
    }

    function test_twoZaps_twoWallets() public {
        (TroyLiquidityZ a,,) = _zap(1 ether);
        (TroyLiquidityZ b,,) = _zap(1 ether);
        assertTrue(address(a) != address(b));
        assertEq(zapper.walletAt(user, 0), address(a));
        assertEq(zapper.walletAt(user, 1), address(b));
    }

    // ---------------------------------------------------------------- afterwards: owner only

    function test_onlyOwnerExitsAndWithdraws() public {
        (TroyLiquidityZ w, uint128 L,) = _zap(1 ether);
        address[3] memory others = [stranger, address(zapper), address(this)];
        for (uint256 i; i < 3; i++) {
            vm.startPrank(others[i]);
            vm.expectRevert(TroyLiquidityZ.NotOwner.selector);
            w.exit(pkey);
            vm.expectRevert(TroyLiquidityZ.NotOwner.selector);
            w.withdraw(address(0), 1);
            vm.expectRevert(TroyLiquidityZ.NotOwner.selector);
            w.modify(pkey, LO, HI, -int256(uint256(L)));
            vm.expectRevert(TroyLiquidityZ.NotOwner.selector);
            w.swap(pkey, true, 1, 0);
            vm.stopPrank();
        }
        vm.expectRevert(TroyLiquidityZ.NotPM.selector);
        w.unlockCallback("");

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
        (TroyLiquidityZ w,,) = _zap(1 ether);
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

    // ---------------------------------------------------------------- zap access

    function test_zap_strangerCannotCallWalletZap() public {
        uint160 sp0 = _sp();
        (TroyLiquidityZ w,,) = _zap(1 ether);
        vm.prank(stranger);
        vm.expectRevert(TroyLiquidityZ.NotFactory.selector);
        w.zap(pkey, sp0, BAND, 0);
        vm.prank(user); // not even the owner
        vm.expectRevert(TroyLiquidityZ.NotFactory.selector);
        w.zap(pkey, sp0, BAND, 0);
    }

    /// The factory itself cannot zap a wallet again (it has no code path; even forced, the
    /// one-time flag is spent).
    function test_zap_factoryCannotZapTwice() public {
        uint160 sp0 = _sp();
        (TroyLiquidityZ w,,) = _zap(1 ether);
        vm.deal(address(w), 1 ether);
        vm.prank(address(zapper));
        vm.expectRevert(TroyLiquidityZ.ZapClosed.selector);
        w.zap(pkey, sp0, BAND, 0);
    }

    /// A wallet made by someone else's code and zapped in a later transaction is refused:
    /// the one-time flag lives in transient storage and dies with the creation transaction.
    /// (Foundry ends the transaction after each top-level call from a test.)
    function test_zap_onlyInCreationTx() public {
        uint160 sp0 = _sp();
        TroyLiquidityZ w = new TroyLiquidityZ{value: 1 ether}(manager, user);
        vm.expectRevert(TroyLiquidityZ.ZapClosed.selector);
        w.zap(pkey, sp0, BAND, 0);
        assertEq(address(w).balance, 1 ether, "untouched; the owner can withdraw");
        vm.prank(user);
        w.withdraw(address(0), 1 ether);
    }

    /// Even the creator, inside the creation transaction, gets exactly one zap.
    function test_zap_onceOnly_inCreationTx() public {
        DoubleZapper d = new DoubleZapper();
        uint160 sp0 = _sp();
        vm.expectRevert(TroyLiquidityZ.ZapClosed.selector);
        d.run{value: 2 ether}(manager, pkey, sp0, user);
    }

    /// Another factory (or anyone) cannot zap a wallet made by this factory.
    function test_zap_otherFactoryCannotZapThisWallet() public {
        uint160 sp0 = _sp();
        TroyLiquidityZap other = new TroyLiquidityZap(manager, pkey);
        (TroyLiquidityZ w,,) = _zap(1 ether);
        vm.prank(address(other));
        vm.expectRevert(TroyLiquidityZ.NotFactory.selector);
        w.zap(pkey, sp0, BAND, 0);
    }

    // ---------------------------------------------------------------- guards: all-or-nothing

    function test_revert_zeroValue() public {
        uint160 sp0 = _sp();
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZap.ZeroValue.selector);
        zapper.zap(sp0, BAND, 0, block.timestamp + 60);
    }

    function test_revert_expired() public {
        uint160 sp0 = _sp();
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZap.Expired.selector);
        zapper.zap{value: 1 ether}(sp0, BAND, 0, block.timestamp - 1);
    }

    function test_revert_minOut() public {
        uint160 sp0 = _sp();
        uint256 h0 = user.balance;
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ.Slippage.selector);
        zapper.zap{value: 1 ether}(sp0, BAND, type(uint256).max, block.timestamp + 60);
        assertEq(user.balance, h0, "nothing spent");
        assertEq(zapper.created(user), 0, "counter rolled back too");
    }

    function test_revert_priceOutsideBand() public {
        uint160 ref = _sp();
        // someone buys TROY between the click and the zap: price moves ~4%
        swap(pkey, true, -int256(40 ether), "");
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ.PriceMoved.selector);
        zapper.zap{value: 1 ether}(ref, BAND, 0, block.timestamp + 60);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ.PriceMoved.selector);
        zapper.zap{value: 1 ether}(0, BAND, 0, block.timestamp + 60);
    }

    /// The band is on price (sqrtP^2), as the app's gapPct: 1.4% passes, 1.6% fails, both sides.
    function test_priceBandEdges() public {
        uint160 sp = _sp();
        // price = ref * (1 + x)  <=>  ref = sp / sqrt(1 + x)
        uint160 refUp14 = uint160(uint256(sp) * 1e9 / 1_006_976_670); // sqrt(1.014)
        uint160 refUp16 = uint160(uint256(sp) * 1e9 / 1_007_968_253); // sqrt(1.016)
        uint160 refDn14 = uint160(uint256(sp) * 1e9 / 992_975_327);   // sqrt(0.986)
        uint160 refDn16 = uint160(uint256(sp) * 1e9 / 991_967_741);   // sqrt(0.984)
        uint256 snap = vm.snapshotState();
        vm.prank(user);
        zapper.zap{value: 0.1 ether}(refUp14, BAND, 0, block.timestamp + 60);
        vm.revertToState(snap);
        vm.prank(user);
        zapper.zap{value: 0.1 ether}(refDn14, BAND, 0, block.timestamp + 60);
        vm.revertToState(snap);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ.PriceMoved.selector);
        zapper.zap{value: 0.1 ether}(refUp16, BAND, 0, block.timestamp + 60);
        vm.prank(user);
        vm.expectRevert(TroyLiquidityZ.PriceMoved.selector);
        zapper.zap{value: 0.1 ether}(refDn16, BAND, 0, block.timestamp + 60);
    }

    function test_factoryRefusesNonHypePool() public {
        PoolKey memory bad = PoolKey(Currency.wrap(address(token)), Currency.wrap(address(0xdead)), 3000, 60, IHooks(address(0)));
        vm.expectRevert(bytes("HYPE pools only"));
        new TroyLiquidityZap(manager, bad);
    }
}

/// Creates a wallet and tries to zap it twice in the same transaction.
contract DoubleZapper {
    function run(IPoolManager pm, PoolKey calldata k, uint160 ref, address owner) external payable {
        TroyLiquidityZ w = new TroyLiquidityZ{value: msg.value}(pm, owner);
        w.zap(k, ref, 150, 0);
        w.zap(k, ref, 150, 0);
    }
}
