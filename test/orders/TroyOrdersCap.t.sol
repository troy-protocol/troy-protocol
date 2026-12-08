// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {TroyOrders} from "../../src/orders/TroyOrders.sol";
import {OrdersBase} from "./OrdersBase.sol";

/// Guarded launch: the owner's per-order input cap (`maxOrderIn`), per input token.
contract TroyOrdersCapTest is OrdersBase {
    event MaxOrderInSet(address indexed token, uint256 cap);

    function test_cap_defaultIsUncapped() public {
        assertEq(orders.maxOrderIn(NATIVE), 0);
        uint256 id = _placeStopHype(5000 ether, 60e18);
        assertEq(uint8(orders.getOrder(id).status), uint8(TroyOrders.Status.Open));
    }

    function test_cap_onlyOwner() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        orders.setMaxOrderIn(NATIVE, 1 ether);
    }

    function test_cap_nativeAtCapOkAboveReverts() public {
        vm.expectEmit(true, false, false, true, address(orders));
        emit MaxOrderInSet(NATIVE, 10 ether);
        vm.prank(admin);
        orders.setMaxOrderIn(NATIVE, 10 ether);

        _placeStopHype(10 ether, 60e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TroyOrders.AboveCap.selector, 10 ether + 1, 10 ether));
        orders.place{value: 10 ether + 1}(
            _params(kUsdc, true, TroyOrders.Kind.STOP_LOSS, 10 ether + 1, 60e18, oracleSrc, hypeUsdc)
        );
        assertEq(orders.escrowed(NATIVE), 10 ether);
        assertEq(orders.nextId(), 2);
    }

    function test_cap_isPerInputToken() public {
        vm.prank(admin);
        orders.setMaxOrderIn(address(usdc), 100e6);
        // HYPE input is not capped by the USDC cap
        _placeStopHype(500 ether, 60e18);
        // USDC input is
        _placeBuyHype(TroyOrders.Kind.LIMIT_BUY, 100e6, 60e18);
        vm.prank(alice);
        vm.expectPartialRevert(TroyOrders.AboveCap.selector);
        orders.place(_params(kUsdc, false, TroyOrders.Kind.LIMIT_BUY, 100e6 + 1, 60e18, oracleSrc, hypeUsdc));
    }

    function test_cap_doesNotTouchOpenOrders() public {
        uint256 big = _placeStopHype(50 ether, 60e18);
        vm.prank(admin);
        orders.setMaxOrderIn(NATIVE, 1 ether);

        // the open order above the new cap still fills when triggered
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        vm.prank(keeper);
        orders.execute(big);
        assertEq(uint8(orders.getOrder(big).status), uint8(TroyOrders.Status.Filled));

        // and one placed before the cap can always be cancelled
        vm.prank(admin);
        orders.setMaxOrderIn(NATIVE, 0);
        uint256 id = _placeStopHype(50 ether, 50e18);
        vm.prank(admin);
        orders.setMaxOrderIn(NATIVE, 1 ether);
        uint256 b0 = alice.balance;
        vm.prank(alice);
        orders.cancel(id);
        assertEq(alice.balance - b0, 50 ether);
    }

    function test_cap_zeroRemovesIt() public {
        vm.startPrank(admin);
        orders.setMaxOrderIn(NATIVE, 1 ether);
        orders.setMaxOrderIn(NATIVE, 0);
        vm.stopPrank();
        _placeStopHype(100 ether, 60e18);
    }
}
