// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";

import {OrdersBase} from "../OrdersBase.sol";
import {TroyHiddenOrders} from "../../../src/orders/TroyHiddenOrders.sol";
import {IPriceSource} from "../../../src/orders/IPriceSource.sol";

/// OrdersBase's local Elysium (PoolManager, HYPE/USDC on a mock Troy Oracle, HYPE/MEME on a real
/// PriceHistory TWAP) plus a TroyHiddenOrders wired the same way as TroyOrders.
abstract contract HiddenBase is OrdersBase {
    TroyHiddenOrders hidden;
    address bob = makeAddr("bob");
    uint256 saltNonce;

    uint8 constant STOP = 0;
    uint8 constant LIMIT = 1;
    uint8 constant DIP = 2;

    bytes constant CIPHERTEXT = hex"01c0ffee";

    function setUp() public virtual override {
        super.setUp();
        hidden = new TroyHiddenOrders(manager, admin, treasury);
        vm.startPrank(admin);
        hidden.setKeeper(keeper, true);
        hidden.setSource(oracleSrc, true);
        hidden.setSource(twapSrc, true);
        vm.stopPrank();

        vm.deal(bob, 10_000 ether);
        usdc.mint(bob, 1e12);
        meme.mint(bob, 1e24);
        address[2] memory users = [alice, bob];
        for (uint256 i; i < 2; i++) {
            vm.startPrank(users[i]);
            usdc.approve(address(hidden), type(uint256).max);
            meme.approve(address(hidden), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ------------------------------------------------------------- helpers

    function _pp(PoolKey memory k, bool z, uint128 amt, IPriceSource src, bytes32 sp)
        internal
        view
        returns (TroyHiddenOrders.PlaceParams memory)
    {
        return TroyHiddenOrders.PlaceParams({
            key: k,
            zeroForOne: z,
            amountIn: amt,
            source: src,
            sourceParams: sp,
            maxPriceAge: 60,
            expiry: uint40(block.timestamp + 7 days)
        });
    }

    /// A fresh secret with a unique non-zero salt (stand-in for the app's CSPRNG).
    function _sec(uint256 trig, uint8 kind, uint16 slip) internal returns (TroyHiddenOrders.Reveal memory) {
        return TroyHiddenOrders.Reveal(trig, kind, slip, keccak256(abi.encode("salt", ++saltNonce)));
    }

    function _commit(address who, TroyHiddenOrders.PlaceParams memory p, TroyHiddenOrders.Reveal memory r)
        internal
        view
        returns (bytes32)
    {
        return hidden.commitmentOf(who, p, r);
    }

    function _place(address who, TroyHiddenOrders.PlaceParams memory p, TroyHiddenOrders.Reveal memory r)
        internal
        returns (uint256 id)
    {
        bool native = (p.zeroForOne ? p.key.currency0 : p.key.currency1).isAddressZero();
        bytes32 c = _commit(who, p, r);
        vm.prank(who);
        id = hidden.place{value: native ? p.amountIn : 0}(p, c, CIPHERTEXT);
    }

    /// Alice: hidden order escrowing native HYPE in HYPE/USDC on Troy Oracle.
    function _hypeOrder(uint128 amt, uint256 trig, uint8 kind) internal returns (uint256 id, TroyHiddenOrders.Reveal memory r) {
        r = _sec(trig, kind, 100);
        id = _place(alice, _pp(kUsdc, true, amt, oracleSrc, hypeUsdc), r);
    }

    /// Alice: hidden order escrowing USDC in HYPE/USDC on Troy Oracle.
    function _usdcOrder(uint128 amt, uint256 trig, uint8 kind) internal returns (uint256 id, TroyHiddenOrders.Reveal memory r) {
        r = _sec(trig, kind, 100);
        id = _place(alice, _pp(kUsdc, false, amt, oracleSrc, hypeUsdc), r);
    }

    function _fill(uint256 id, TroyHiddenOrders.Reveal memory r) internal returns (uint256) {
        vm.prank(keeper);
        return hidden.execute(id, r, 0);
    }

    /// HYPE at `cents` on Troy Oracle and in the pool.
    function _hypeAt(uint256 cents) internal {
        feed.set(HYPE, uint64(cents * 1e6));
        _moveUsdc(cents);
    }

    function _status(uint256 id) internal view returns (TroyHiddenOrders.Status) {
        return hidden.getOrder(id).status;
    }
}
