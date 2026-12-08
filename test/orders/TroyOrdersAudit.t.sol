// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {BaseTestHooks} from "v4-core/src/test/BaseTestHooks.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {OrdersBase} from "./OrdersBase.sol";
import {TroyOrders} from "../../src/orders/TroyOrders.sol";
import {IPriceSource} from "../../src/orders/IPriceSource.sol";
import {OracleSource} from "../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../src/orders/PoolTwapSource.sol";

/// A source the test sets by hand (always fresh).
contract FixedSource is IPriceSource {
    uint256 public px;

    function set(uint256 p) external {
        px = p;
    }

    function price(PoolKey calldata, bytes32) external view returns (uint256, uint256) {
        return (px, block.timestamp);
    }
}

/// USDC-style blacklist.
contract BlacklistToken is MockERC20 {
    mapping(address => bool) public blocked;

    constructor() MockERC20("BL", "BL", 6) {}

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!blocked[msg.sender] && !blocked[to], "blacklisted");
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        require(!blocked[from] && !blocked[to], "blacklisted");
        return super.transferFrom(from, to, amount);
    }
}

/// USDT-style: transfer / transferFrom / approve return nothing once `quiet` is on.
contract NoReturnToken is MockERC20 {
    bool public quiet;

    constructor() MockERC20("NRT", "NRT", 6) {}

    function setQuiet(bool q) external {
        quiet = q;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        super.transfer(to, amount);
        _ret();
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        super.transferFrom(from, to, amount);
        _ret();
        return true;
    }

    function _ret() internal view {
        if (quiet) {
            assembly {
                return(0, 0)
            }
        }
    }
}

/// A token that calls back into TroyOrders while it is being pulled in `place`.
contract ReentrantToken is MockERC20 {
    TroyOrders public target;
    uint256 public victimId;
    bool public sawGuard; // every re-entry attempt was refused

    constructor() MockERC20("RE", "RE", 18) {}

    function arm(TroyOrders t, uint256 id) external {
        target = t;
        victimId = id;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (address(target) != address(0)) {
            bool allRefused = true;
            try target.execute(victimId) {
                allRefused = false;
            } catch {}
            try target.refundExpired(victimId) {
                allRefused = false;
            } catch {}
            try target.unlockCallback("") {
                allRefused = false;
            } catch {}
            sawGuard = allRefused;
        }
        return super.transferFrom(from, to, amount);
    }
}

/// An order owner that is a contract and tries to re-enter when it is paid native HYPE.
contract ReentrantOwner {
    TroyOrders public orders;
    uint256 public other;
    bool public attempted;
    bool public refused;

    constructor(TroyOrders o) {
        orders = o;
    }

    function place(TroyOrders.PlaceParams calldata p) external payable returns (uint256) {
        return orders.place{value: msg.value}(p);
    }

    function setOther(uint256 id) external {
        other = id;
    }

    function cancel(uint256 id) external {
        orders.cancel(id);
    }

    receive() external payable {
        if (other != 0) {
            attempted = true;
            try orders.cancel(other) {}
            catch {
                refused = true;
            }
        }
    }
}

/// A third-party hook that tries to re-enter TroyOrders in the middle of the order's swap.
contract ReenterHook is BaseTestHooks {
    TroyOrders public orders;
    uint256 public other;
    uint256 public attempts;
    uint256 public refusals;

    function arm(TroyOrders o, uint256 id) external {
        orders = o;
        other = id;
    }

    function beforeSwap(address, PoolKey calldata, SwapParams calldata, bytes calldata)
        external
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (address(orders) != address(0)) {
            attempts = 3;
            try orders.execute(other) {}
            catch {
                refusals++;
            }
            try orders.refundExpired(other) {}
            catch {
                refusals++;
            }
            try orders.unlockCallback(abi.encode(uint256(1))) {}
            catch {
                refusals++;
            }
        }
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(0, 0), 0);
    }
}

/// A launchpad-style hook that keeps 2% of the INPUT through beforeSwap-returns-delta.
contract InputSkimHook is BaseTestHooks {
    IPoolManager immutable manager;

    constructor(IPoolManager m) {
        manager = m;
    }

    receive() external payable {}

    function beforeSwap(address, PoolKey calldata key, SwapParams calldata p, bytes calldata)
        external
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        uint256 amt = uint256(-p.amountSpecified) / 50;
        manager.take(p.zeroForOne ? key.currency0 : key.currency1, address(this), amt);
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(int128(int256(amt)), 0), 0);
    }
}

contract TroyOrdersAuditTest is OrdersBase {
    using StateLibrary for IPoolManager;

    FixedSource fixedSrc;

    function setUp() public override {
        super.setUp();
        fixedSrc = new FixedSource();
        vm.prank(admin);
        orders.setSource(fixedSrc, true);
    }

    // ------------------------------------------------------------- helpers

    function _erc20Pool(address a, address b, uint160 sqrtP, int256 liq, IHooks hook) internal returns (PoolKey memory k) {
        require(a < b, "order");
        MockERC20(a).approve(address(modifyLiquidityRouter), type(uint256).max);
        MockERC20(b).approve(address(modifyLiquidityRouter), type(uint256).max);
        MockERC20(a).approve(address(swapRouter), type(uint256).max);
        MockERC20(b).approve(address(swapRouter), type(uint256).max);
        k = PoolKey(Currency.wrap(a), Currency.wrap(b), 3000, 60, hook);
        manager.initialize(k, sqrtP);
        modifyLiquidityRouter.modifyLiquidity(k, ModifyLiquidityParams(-887220, 887220, liq, 0), "");
    }

    function _nativePool(address token, uint160 sqrtP, int256 liq, IHooks hook) internal returns (PoolKey memory k) {
        k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(token), 3000, 60, hook);
        manager.initialize(k, sqrtP);
        modifyLiquidityRouter.modifyLiquidity{value: 2_000_000 ether}(k, ModifyLiquidityParams(-887220, 887220, liq, 0), "");
    }

    function _memeStop(bytes32 feedId, PoolTwapSource src) internal returns (uint256 id) {
        TroyOrders.PlaceParams memory p = _params(kMeme, false, TroyOrders.Kind.STOP_LOSS, 100_000e18, 1200e18, src, feedId);
        p.maxSlippageBps = 3000;
        p.maxPriceAge = 300;
        vm.prank(alice);
        id = orders.place(p);
    }

    // =========================================================== H-1
    // PriceHistory holds a sample until the next poke. A feed that slept (no open orders on the
    // pool, so no keeper poked it) reads its last sample for the whole window, and one poke makes
    // it "fresh". The stop below must not fire on a two-hour-old dip.

    function test_audit_H1_dormantFeed_onePokeDoesNotFireStop() public {
        // a dip to 1300 MEME/HYPE, recorded densely
        _moveTo(kMeme, _sqrt(1300, 1));
        _pokeFor(TWAP_WINDOW + 60, 30);
        // price recovers; nobody pokes for two hours
        _moveTo(kMeme, _sqrt(1000, 1));
        vm.warp(block.timestamp + 2 hours);
        uint256 id = _memeStop(memeFeed, twapSrc);
        // anyone pokes once: the newest observation is now, the window is still the old dip
        history.poke(memeFeed);
        (bool ready,,) = orders.check(id);
        assertFalse(ready, "stop fired on a stale window");
        vm.prank(keeper);
        vm.expectPartialRevert(PoolTwapSource.SparseHistory.selector);
        orders.execute(id);

        // once the window is densely covered again the source answers, at the real price
        _pokeFor(TWAP_WINDOW + 300, 30);
        (ready,,) = orders.check(id);
        assertFalse(ready);
        assertApproxEqRel(orders.priceOf(id), 1000e18, 0.01e18);
    }

    // =========================================================== H-2
    // On an uncapped feed, swap-poke-swap-back in one transaction records any price for free
    // (swap fees only) and it is held until the next poke. The adapter must refuse such feeds.

    function test_audit_H2_uncappedFeed_refused() public {
        bytes32 raw = history.createPoolFeed(kMeme, 200);
        _pokeFor(TWAP_WINDOW + 60, 30);
        // the attack: one transaction, price ends where it started
        vm.warp(block.timestamp + 30);
        _moveTo(kMeme, _sqrt(4000, 1));
        history.poke(raw);
        _moveTo(kMeme, _sqrt(1000, 1));
        vm.warp(block.timestamp + 55);
        vm.expectRevert(PoolTwapSource.FeedNotCapped.selector);
        twapSrc.price(kMeme, raw);
        // and an order on it can never be filled
        uint256 id = _memeStop(raw, twapSrc);
        (bool ready,,) = orders.check(id);
        assertFalse(ready);
    }

    function test_audit_H2_feedConfigBounds() public {
        // cap wider than the adapter allows
        bytes32 wide = history.createPoolFeedWith(kMeme, 10, 501, 200);
        // interval longer than maxGap: could never be dense enough
        bytes32 slow = history.createPoolFeedWith(kMeme, 120, 100, 200);
        // interval so short that walking the window could be made expensive
        bytes32 dense = history.createPoolFeedWith(kMeme, 1, 100, 200);
        _pokeFor(TWAP_WINDOW + 60, 30);
        vm.expectRevert(PoolTwapSource.FeedNotCapped.selector);
        twapSrc.price(kMeme, wide);
        vm.expectRevert(PoolTwapSource.BadInterval.selector);
        twapSrc.price(kMeme, slow);
        vm.expectRevert(PoolTwapSource.BadInterval.selector);
        twapSrc.price(kMeme, dense);
    }

    // =========================================================== M-1
    // execute() is sent through a public mempool. Anyone can push the pool to the edge of the
    // order's slippage band in front of it and take the difference. The keeper's own floor
    // (what it just quoted) closes that room.

    function _sandwichSetup() internal returns (uint256 id) {
        TroyOrders.PlaceParams memory p = _params(kUsdc, true, TroyOrders.Kind.STOP_LOSS, 10 ether, 60e18, oracleSrc, hypeUsdc);
        p.maxSlippageBps = 500;
        vm.prank(alice);
        id = orders.place{value: 10 ether}(p);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
    }

    function test_audit_M1_keeperFloor_blocksSandwich() public {
        uint256 id = _sandwichSetup();
        uint256 quoted = 10 * 59e6 * 9950 / 10_000; // what the keeper simulated, less 0.5%
        // front-run: pool pushed 4% down, still inside the order's own 5% band
        _moveUsdc(5664);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.BelowMinOut.selector);
        orders.execute(id, quoted);
        // without the floor the same fill goes through and the owner eats the 4%
        vm.prank(keeper);
        uint256 out = orders.execute(id);
        assertLt(out, quoted);
    }

    function test_audit_M1_keeperFloor_honestFillPasses_andCannotLowerMinOut() public {
        uint256 id = _sandwichSetup();
        // a floor below the order's own minOut changes nothing: the order's bound still holds
        _moveUsdc(5000);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.BelowMinOut.selector);
        orders.execute(id, 1);
        _moveUsdc(5900);
        uint256 u0 = usdc.balanceOf(alice);
        vm.prank(keeper);
        uint256 out = orders.execute(id, 10 * 59e6 * 9950 / 10_000);
        assertEq(usdc.balanceOf(alice) - u0, out);
    }

    // =========================================================== L-1
    // check() promises never to revert; an extreme price x decimals gap overflowed in _fairOut.

    function test_audit_L1_check_neverReverts_extremePrice() public {
        MockERC20 a = new MockERC20("A", "A", 0);
        MockERC20 b = new MockERC20("B", "B", 36);
        if (address(a) > address(b)) (a, b) = (new MockERC20("A", "A", 0), a); // keep a = 0 decimals...
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        PoolKey memory k = PoolKey(Currency.wrap(address(t0)), Currency.wrap(address(t1)), 3000, 60, IHooks(address(0)));
        for (uint256 side; side < 2; ++side) {
            bool z = side == 0;
            MockERC20 tin = z ? t0 : t1;
            tin.mint(alice, 1e30);
            vm.startPrank(alice);
            tin.approve(address(orders), type(uint256).max);
            uint256 id = orders.place(_params(k, z, TroyOrders.Kind.STOP_LOSS, 1e30, z ? type(uint256).max : 1, fixedSrc, 0));
            vm.stopPrank();
            fixedSrc.set(1e60);
            orders.check(id);
            fixedSrc.set(type(uint256).max);
            orders.check(id);
            fixedSrc.set(1);
            orders.check(id);
        }
    }

    function testFuzz_audit_L1_check_neverReverts(uint8 d0, uint8 d1, uint256 px, uint128 amt, bool z, uint8 kindRaw) public {
        d0 = uint8(bound(d0, 0, 36));
        d1 = uint8(bound(d1, 0, 36));
        px = bound(px, 1, type(uint256).max);
        amt = uint128(bound(amt, 1, uint128(type(int128).max)));
        MockERC20 a = new MockERC20("A", "A", d0);
        MockERC20 b = new MockERC20("B", "B", d1);
        PoolKey memory k = PoolKey(Currency.wrap(address(a)), Currency.wrap(address(b)), 3000, 60, IHooks(address(0)));
        MockERC20 tin = z ? a : b;
        tin.mint(alice, amt);
        vm.startPrank(alice);
        tin.approve(address(orders), amt);
        uint256 id = orders.place(_params(k, z, TroyOrders.Kind(bound(kindRaw, 0, 1)), amt, 1e18, fixedSrc, 0));
        vm.stopPrank();
        fixedSrc.set(px);
        orders.check(id);
    }

    // =========================================================== L-2
    // An owner the input token has blacklisted (or a contract that cannot receive HYPE) could
    // never get the escrow back. cancelTo lets the owner name another address.

    function test_audit_L2_cancelTo_blacklistedOwner() public {
        BlacklistToken bl = new BlacklistToken();
        bl.mint(alice, 1000e6);
        PoolKey memory k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(address(bl)), 3000, 60, IHooks(address(0)));
        vm.startPrank(alice);
        bl.approve(address(orders), type(uint256).max);
        uint256 id = orders.place(_params(k, false, TroyOrders.Kind.LIMIT_BUY, 1000e6, 50e18, oracleSrc, hypeUsdc));
        vm.stopPrank();
        bl.setBlocked(alice, true);
        vm.prank(alice);
        vm.expectRevert("blacklisted");
        orders.cancel(id);

        address safe = makeAddr("safe");
        vm.prank(attacker);
        vm.expectRevert(TroyOrders.NotOrderOwner.selector);
        orders.cancelTo(id, attacker);
        vm.prank(alice);
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.cancelTo(id, address(0));
        vm.prank(alice);
        orders.cancelTo(id, safe);
        assertEq(bl.balanceOf(safe), 1000e6);
        assertEq(orders.escrowed(address(bl)), 0);
        vm.prank(alice);
        vm.expectRevert(TroyOrders.NotOpen.selector);
        orders.cancelTo(id, safe);
    }

    function test_audit_L2_cancelTo_ownerCannotReceiveNative() public {
        ReentrantOwner o = new ReentrantOwner(orders);
        uint256 id = o.place{value: 3 ether}(_params(kUsdc, true, TroyOrders.Kind.STOP_LOSS, 3 ether, 60e18, oracleSrc, hypeUsdc));
        uint256 id2 = o.place{value: 1 ether}(_params(kUsdc, true, TroyOrders.Kind.STOP_LOSS, 1 ether, 60e18, oracleSrc, hypeUsdc));
        o.setOther(id2);
        // its receive() tries to cancel the other order mid-refund: refused, refund still lands
        o.cancel(id);
        assertTrue(o.attempted());
        assertTrue(o.refused());
        assertEq(address(o).balance, 3 ether);
        assertEq(orders.escrowed(NATIVE), 1 ether);
    }

    // ================================================== checked, no issue

    function test_audit_reentrantInputToken_cannotTouchOtherOrders() public {
        uint256 victim = _placeStopHype(10 ether, 60e18);
        feed.set(HYPE, 59e8); // the victim's order is fillable, so a re-entrant execute would do damage
        ReentrantToken re = new ReentrantToken();
        re.mint(attacker, 1e24);
        re.arm(orders, victim);
        PoolKey memory k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(address(re)), 3000, 60, IHooks(address(0)));
        vm.startPrank(attacker);
        re.approve(address(orders), type(uint256).max);
        orders.place(_params(k, false, TroyOrders.Kind.LIMIT_BUY, 1e18, 1e18, fixedSrc, 0));
        vm.stopPrank();
        assertTrue(re.sawGuard());
        assertEq(uint8(orders.getOrder(victim).status), uint8(TroyOrders.Status.Open));
        assertEq(address(orders).balance, 10 ether);
    }

    function test_audit_hookCannotReenterDuringFill() public {
        uint256 other = _placeStopHype(5 ether, 60e18);
        address hook = address(uint160(Hooks.BEFORE_SWAP_FLAG) | (uint160(0x5151) << 144));
        vm.etch(hook, address(new ReenterHook()).code);
        PoolKey memory k = _nativePool(address(usdc), _sqrt(59e6, 1e18), 1e18, IHooks(hook));
        vm.prank(alice);
        uint256 id = orders.place{value: 10 ether}(_params(k, true, TroyOrders.Kind.STOP_LOSS, 10 ether, 60e18, oracleSrc, hypeUsdc));
        feed.set(HYPE, 59e8);
        ReenterHook(hook).arm(orders, other);
        vm.prank(keeper);
        orders.execute(id);
        assertEq(ReenterHook(hook).attempts(), 3);
        assertEq(ReenterHook(hook).refusals(), 3);
        assertEq(uint8(orders.getOrder(other).status), uint8(TroyOrders.Status.Open));
        assertEq(address(orders).balance, 5 ether);
    }

    function test_audit_hookThatReverts_fillFails_cancelWorks() public {
        // BaseTestHooks reverts in every callback: a hook that refuses foreign routers
        address hook = address(uint160(Hooks.BEFORE_SWAP_FLAG) | (uint160(0x5252) << 144));
        vm.etch(hook, address(new RefusingHook()).code);
        PoolKey memory k = _nativePool(address(usdc), _sqrt(59e6, 1e18), 1e18, IHooks(hook));
        vm.prank(alice);
        uint256 id = orders.place{value: 10 ether}(_params(k, true, TroyOrders.Kind.STOP_LOSS, 10 ether, 60e18, oracleSrc, hypeUsdc));
        feed.set(HYPE, 59e8);
        vm.prank(keeper);
        vm.expectRevert();
        orders.execute(id);
        uint256 b0 = alice.balance;
        vm.prank(alice);
        orders.cancel(id);
        assertEq(alice.balance - b0, 10 ether);
    }

    function test_audit_hookTakingInputSideFee_settlesExactly() public {
        uint160 flags = Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
        address hook = address(flags | (uint160(0x5353) << 144));
        vm.etch(hook, address(new InputSkimHook(manager)).code);
        // immutables live in code, so etching the deployed code keeps `manager`
        PoolKey memory k = _nativePool(address(usdc), _sqrt(59e6, 1e18), 1e18, IHooks(hook));
        // both directions: native in, then ERC20 in
        TroyOrders.PlaceParams memory p = _params(k, true, TroyOrders.Kind.STOP_LOSS, 10 ether, 60e18, oracleSrc, hypeUsdc);
        p.maxSlippageBps = 300;
        vm.prank(alice);
        uint256 id = orders.place{value: 10 ether}(p);
        TroyOrders.PlaceParams memory q = _params(k, false, TroyOrders.Kind.LIMIT_BUY, 590e6, 60e18, oracleSrc, hypeUsdc);
        q.maxSlippageBps = 300;
        vm.prank(alice);
        uint256 id2 = orders.place(q);
        feed.set(HYPE, 59e8);
        vm.startPrank(keeper);
        uint256 out = orders.execute(id);
        uint256 out2 = orders.execute(id2);
        vm.stopPrank();
        // 2% hook + 0.3% pool + 0.1% protocol
        assertApproxEqRel(out, 590e6 * (10_000 - 200 - 30 - 10) / 10_000, 0.002e18);
        assertApproxEqRel(out2, 10 ether * uint256(10_000 - 200 - 30 - 10) / 10_000, 0.002e18);
        assertEq(address(orders).balance, 0);
        assertEq(usdc.balanceOf(address(orders)), 0);
        assertEq(hook.balance, 0.2 ether);
    }

    function test_audit_noReturnValueToken_inAndOut() public {
        NoReturnToken nrt = new NoReturnToken();
        nrt.mint(address(this), 1e30);
        nrt.approve(address(modifyLiquidityRouter), type(uint256).max);
        PoolKey memory k = _nativePool(address(nrt), _sqrt(65e6, 1e18), 1e18, IHooks(address(0)));
        nrt.setQuiet(true);
        nrt.mint(alice, 10_000e6);
        vm.startPrank(alice);
        (bool ok,) = address(nrt).call(abi.encodeWithSignature("approve(address,uint256)", address(orders), type(uint256).max));
        assertTrue(ok);
        // token in (pull, escrow, settle to the PoolManager) and refund
        uint256 buy = orders.place(_params(k, false, TroyOrders.Kind.LIMIT_BUY, 650e6, 66e18, oracleSrc, hypeUsdc));
        uint256 c = orders.place(_params(k, false, TroyOrders.Kind.LIMIT_BUY, 100e6, 10e18, oracleSrc, hypeUsdc));
        orders.cancel(c);
        // token out (take from the PoolManager to owner and fee recipient)
        uint256 sell = orders.place{value: 1 ether}(_params(k, true, TroyOrders.Kind.STOP_LOSS, 1 ether, 66e18, oracleSrc, hypeUsdc));
        vm.stopPrank();
        uint256 h0 = alice.balance;
        uint256 n0 = nrt.balanceOf(alice);
        vm.startPrank(keeper);
        uint256 gotHype = orders.execute(buy);
        uint256 gotNrt = orders.execute(sell);
        vm.stopPrank();
        assertEq(alice.balance - h0, gotHype);
        assertEq(nrt.balanceOf(alice) - n0, gotNrt);
        assertGt(nrt.balanceOf(treasury), 0);
        assertEq(nrt.balanceOf(address(orders)), 0);
    }

    function test_audit_decimals_0_and_30_fairOutAndFill() public {
        MockERC20 a = new MockERC20("ZERO", "ZERO", 0);
        MockERC20 b = new MockERC20("BIG", "BIG", 30);
        while (address(b) < address(a)) b = new MockERC20("BIG", "BIG", 30);
        a.mint(address(this), 1e12);
        b.mint(address(this), 1e45);
        // 1 whole ZERO = 2 whole BIG  ->  raw price 2e30
        PoolKey memory k = _erc20Pool(address(a), address(b), uint160(Math.sqrt(2e30 * 2 ** 128) << 32), 1.5e21, IHooks(address(0)));
        fixedSrc.set(2e18);
        a.mint(alice, 1000);
        b.mint(alice, 2000e30);
        vm.startPrank(alice);
        a.approve(address(orders), type(uint256).max);
        b.approve(address(orders), type(uint256).max);
        uint256 s = orders.place(_params(k, true, TroyOrders.Kind.STOP_LOSS, 1000, 2e18, fixedSrc, 0));
        uint256 l = orders.place(_params(k, false, TroyOrders.Kind.LIMIT_BUY, 2000e30, 2e18, fixedSrc, 0));
        vm.stopPrank();
        (, , uint256 minS) = orders.check(s);
        (, , uint256 minL) = orders.check(l);
        assertEq(minS, 2000e30 * 99 / 100);
        assertEq(minL, 990);
        vm.startPrank(keeper);
        uint256 outS = orders.execute(s);
        uint256 outL = orders.execute(l);
        vm.stopPrank();
        assertApproxEqRel(outS, 2000e30, 0.01e18);
        assertApproxEqRel(outL, 1000, 0.01e18);
    }

    function test_audit_decimalsAbove36_orMissing_refused() public {
        MockERC20 big = new MockERC20("X", "X", 37);
        PoolKey memory k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(address(big)), 3000, 60, IHooks(address(0)));
        vm.startPrank(alice);
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.place{value: 1 ether}(_params(k, true, TroyOrders.Kind.STOP_LOSS, 1 ether, 1e18, fixedSrc, 0));
        // an address with no code as the other currency
        k.currency1 = Currency.wrap(address(0xBEEF));
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.place{value: 1 ether}(_params(k, true, TroyOrders.Kind.STOP_LOSS, 1 ether, 1e18, fixedSrc, 0));
        vm.stopPrank();
    }

    function test_audit_partialFill_reverts_escrowIntact() public {
        // liquidity only in a narrow band: the pool cannot absorb the whole order
        PoolKey memory k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(address(usdc)), 500, 10, IHooks(address(0)));
        manager.initialize(k, _sqrt(59e6, 1e18));
        (, int24 tick,,) = manager.getSlot0(k.toId());
        int24 lo = (tick / 10) * 10 - 100;
        modifyLiquidityRouter.modifyLiquidity{value: 100 ether}(k, ModifyLiquidityParams(lo, lo + 200, 1e12, 0), "");
        TroyOrders.PlaceParams memory p = _params(k, true, TroyOrders.Kind.STOP_LOSS, 1000 ether, 60e18, oracleSrc, hypeUsdc);
        p.maxSlippageBps = 3000;
        vm.prank(alice);
        uint256 id = orders.place{value: 1000 ether}(p);
        feed.set(HYPE, 59e8);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyOrders.PartialFill.selector);
        orders.execute(id);
        assertEq(address(orders).balance, 1000 ether);
        assertEq(uint8(orders.getOrder(id).status), uint8(TroyOrders.Status.Open));
    }

    function test_audit_expiryBoundary() public {
        uint256 id = _placeStopHype(1 ether, 60e18);
        uint256 id2 = _placeStopHype(1 ether, 60e18);
        uint40 exp = orders.getOrder(id).expiry;
        vm.warp(exp);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        // at the expiry second: still fillable, not yet refundable
        vm.expectRevert(TroyOrders.NotExpired.selector);
        orders.refundExpired(id);
        vm.prank(keeper);
        orders.execute(id);
        // one second later: refundable, not fillable; a filled order is neither
        vm.warp(uint256(exp) + 1);
        feed.set(HYPE, 59e8);
        vm.prank(keeper);
        vm.expectRevert(TroyOrders.Expired.selector);
        orders.execute(id2);
        vm.expectRevert(TroyOrders.NotOpen.selector);
        orders.refundExpired(id);
        orders.refundExpired(id2);
        vm.expectRevert(TroyOrders.NotOpen.selector);
        orders.refundExpired(id2);
        assertEq(address(orders).balance, 0);
    }

    function test_audit_twoOwnersSameToken_fillSpendsOnlyItsOwnEscrow() public {
        address bob = makeAddr("bob");
        usdc.mint(bob, 5000e6);
        vm.startPrank(bob);
        usdc.approve(address(orders), type(uint256).max);
        uint256 b = orders.place(_params(kUsdc, false, TroyOrders.Kind.LIMIT_BUY, 5000e6, 50e18, oracleSrc, hypeUsdc));
        vm.stopPrank();
        uint256 a = _placeBuyHype(TroyOrders.Kind.LIMIT_BUY, 1000e6, 66e18);
        // a stranger donates tokens and HYPE cannot be force-fed through a function: accounting holds
        usdc.mint(address(orders), 77e6);
        vm.prank(keeper);
        orders.execute(a);
        assertEq(orders.escrowed(address(usdc)), 5000e6);
        assertEq(usdc.balanceOf(address(orders)), 5000e6 + 77e6);
        // ids are sequential, never reused, and a closed order cannot be replayed
        assertEq(b + 1, a);
        vm.prank(keeper);
        vm.expectRevert(TroyOrders.NotOpen.selector);
        orders.execute(a);
        vm.prank(alice);
        vm.expectRevert(TroyOrders.NotOpen.selector);
        orders.cancel(a);
        vm.prank(alice);
        vm.expectRevert(TroyOrders.NotOrderOwner.selector);
        orders.cancel(b);
    }

    function test_audit_adminCannotTouchOpenOrders() public {
        uint256 id = _placeStopHype(10 ether, 60e18);
        vm.startPrank(admin);
        orders.setFeeBps(50);
        orders.setSource(oracleSrc, false);
        orders.setKeeper(keeper, false);
        orders.setFeeRecipient(attacker);
        vm.expectRevert(TroyOrders.BadParams.selector);
        orders.setFeeBps(51);
        vm.expectRevert(TroyOrders.NotOrderOwner.selector);
        orders.cancel(id);
        vm.stopPrank();
        // the order keeps its 10 bps and its source; with no keeper left the owner fills it
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        uint256 f0 = usdc.balanceOf(attacker);
        vm.prank(alice);
        uint256 out = orders.execute(id);
        uint256 fee = usdc.balanceOf(attacker) - f0;
        assertApproxEqAbs(fee, (out + fee) * 10 / 10_000, 1);
    }

    function test_audit_nativeValueOnWrappedOrder_andWrongSideValue_refused() public {
        // an ERC20 (WHYPE-style) input never accepts msg.value, in either direction
        MockERC20 whype = new MockERC20("WHYPE", "WHYPE", 18);
        whype.mint(alice, 10 ether);
        (address c0, address c1) = address(whype) < address(usdc) ? (address(whype), address(usdc)) : (address(usdc), address(whype));
        PoolKey memory k = PoolKey(Currency.wrap(c0), Currency.wrap(c1), 3000, 60, IHooks(address(0)));
        bool z = c0 == address(whype);
        vm.startPrank(alice);
        whype.approve(address(orders), type(uint256).max);
        vm.expectRevert(TroyOrders.BadAmount.selector);
        orders.place{value: 1 ether}(_params(k, z, TroyOrders.Kind.STOP_LOSS, 1 ether, 60e18, fixedSrc, 0));
        orders.place(_params(k, z, TroyOrders.Kind.STOP_LOSS, 1 ether, 60e18, fixedSrc, 0));
        vm.stopPrank();
        assertEq(orders.escrowed(address(whype)), 1 ether);
        assertEq(orders.escrowed(NATIVE), 0);
        // plain sends are refused: the contract has no receive()
        vm.prank(alice);
        (bool ok,) = address(orders).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function test_audit_oracleSource_paramValidation() public {
        bytes32 unknownKind = oracleSrc.encode(3, HYPE, 2, 0);
        bytes32 stableWithAsset = oracleSrc.encode(2, 5, 2, 0);
        bytes32 neverPushed = oracleSrc.encode(1, 4242, 2, 0);
        vm.expectRevert(OracleSource.BadParams.selector);
        oracleSrc.price(kUsdc, bytes32(uint256(1) << 80)); // junk above the two legs
        vm.expectRevert(OracleSource.BadParams.selector);
        oracleSrc.price(kUsdc, unknownKind);
        vm.expectRevert(OracleSource.BadParams.selector);
        oracleSrc.price(kUsdc, stableWithAsset);
        vm.expectRevert(abi.encodeWithSelector(OracleSource.NoPrice.selector, uint32(4242)));
        oracleSrc.price(kUsdc, neverPushed);
        // inverted legs give the inverse price, 1e18-scaled
        (uint256 inv,) = oracleSrc.price(kUsdc, oracleSrc.encode(2, 0, 1, HYPE));
        assertEq(inv, uint256(1e18) * 1e8 / 65e8);
        // two feed legs: freshness is the older one
        feed.set(1, 100_000e8);
        vm.warp(block.timestamp + 10);
        feed.set(HYPE, 65e8);
        (uint256 cross, uint256 at) = oracleSrc.price(kUsdc, oracleSrc.encode(1, 1, 1, HYPE));
        assertEq(cross, uint256(100_000e18) / 65);
        assertEq(at, block.timestamp - 10);
    }
}

/// Every callback reverts (BaseTestHooks default): stands in for a hook that refuses our swaps.
contract RefusingHook is BaseTestHooks {}
