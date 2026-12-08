// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {BaseTestHooks} from "v4-core/src/test/BaseTestHooks.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {HiddenBase} from "./HiddenBase.sol";
import {FeeToken} from "../OrdersBase.sol";
import {FixedSource} from "../TroyOrdersAudit.t.sol";
import {TroyHiddenOrders} from "../../../src/orders/TroyHiddenOrders.sol";
import {TroyOrders} from "../../../src/orders/TroyOrders.sol";
import {IPriceSource} from "../../../src/orders/IPriceSource.sol";
import {OracleSource} from "../../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../../src/orders/PoolTwapSource.sol";

/// Input token that tries every entry point of TroyHiddenOrders while it is pulled in `place`.
contract ReentrantHiddenToken is MockERC20 {
    TroyHiddenOrders public target;
    uint256 public victimId;
    TroyHiddenOrders.Reveal public rv;
    bool public allRefused;

    constructor() MockERC20("RE", "RE", 18) {}

    function arm(TroyHiddenOrders t, uint256 id, TroyHiddenOrders.Reveal memory r) external {
        (target, victimId, rv) = (t, id, r);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (address(target) != address(0)) {
            bool ok = true;
            try target.execute(victimId, rv, 0) {
                ok = false;
            } catch {}
            try target.refundExpired(victimId) {
                ok = false;
            } catch {}
            try target.cancel(victimId) {
                ok = false;
            } catch {}
            try target.unlockCallback("") {
                ok = false;
            } catch {}
            allRefused = ok;
        }
        return super.transferFrom(from, to, amount);
    }
}

/// A third-party hook that tries to re-enter in the middle of a hidden order's swap.
contract ReenterHiddenHook is BaseTestHooks {
    TroyHiddenOrders public orders;
    uint256 public other;
    TroyHiddenOrders.Reveal public rv;
    uint256 public refusals;

    function arm(TroyHiddenOrders o, uint256 id, TroyHiddenOrders.Reveal memory r) external {
        (orders, other, rv) = (o, id, r);
    }

    function beforeSwap(address, PoolKey calldata, SwapParams calldata, bytes calldata)
        external
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (address(orders) != address(0)) {
            try orders.execute(other, rv, 0) {} catch { refusals++; }
            try orders.refundExpired(other) {} catch { refusals++; }
            try orders.unlockCallback(abi.encode(uint256(1))) {} catch { refusals++; }
        }
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(0, 0), 0);
    }
}

/// Owner contract with no payable receive (cannot take a native refund).
contract NoReceiveOwner {
    function place(TroyHiddenOrders h, TroyHiddenOrders.PlaceParams calldata p, bytes32 c) external payable returns (uint256) {
        return h.place{value: msg.value}(p, c, "");
    }

    function cancelTo(TroyHiddenOrders h, uint256 id, address to) external {
        h.cancelTo(id, to);
    }
}

contract TroyHiddenOrdersTest is HiddenBase {
    using StateLibrary for IPoolManager;

    event OrderPlaced(uint256 indexed id, address indexed owner, bytes32 indexed poolId, TroyHiddenOrders.Order order, bytes ciphertext);
    event KeeperEncryptionKeySet(bytes key);

    FixedSource fixedSrc;

    function setUp() public override {
        super.setUp();
        fixedSrc = new FixedSource();
        vm.startPrank(admin);
        hidden.setSource(fixedSrc, true);
        orders.setSource(fixedSrc, true);
        vm.stopPrank();
    }

    // ================================================================ leaks

    /// Nothing the place transaction writes to storage or logs contains the trigger or the salt.
    function test_leak_triggerAndSaltNotInStorageOrLogs() public {
        uint256 trig = 61_234_567_890_123_456_789; // an odd, recognisable trigger
        TroyHiddenOrders.Reveal memory r = TroyHiddenOrders.Reveal(trig, STOP, 137, bytes32(uint256(0xC0FFEE) << 100));
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 3 ether, oracleSrc, hypeUsdc);
        bytes32 c = _commit(alice, p, r);

        vm.record();
        vm.recordLogs();
        vm.prank(alice);
        uint256 id = hidden.place{value: 3 ether}(p, c, CIPHERTEXT);
        (, bytes32[] memory writes) = vm.accesses(address(hidden));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertGt(writes.length, 0);
        for (uint256 i; i < writes.length; i++) {
            bytes32 v = vm.load(address(hidden), writes[i]);
            assertTrue(v != bytes32(trig) && v != r.salt, "secret in storage");
        }
        for (uint256 i; i < logs.length; i++) {
            assertFalse(_contains(logs[i].data, abi.encode(trig)), "trigger in log data");
            assertFalse(_contains(logs[i].data, abi.encode(r.salt)), "salt in log data");
            for (uint256 t; t < logs[i].topics.length; t++) {
                assertTrue(logs[i].topics[t] != bytes32(trig) && logs[i].topics[t] != r.salt, "secret in topic");
            }
        }
        // the order holds the commitment, never the secret
        assertEq(hidden.getOrder(id).commitment, c);
    }

    /// A stop and a limit (opposite trigger directions) on the same public terms look the same on
    /// chain except for the commitment: the kind does not leak, neither does the direction.
    function test_leak_kindAndDirectionIndistinguishable() public {
        (uint256 a,) = _hypeOrder(2 ether, 60e18, STOP); // sell HYPE if it falls to 60
        (uint256 b,) = _hypeOrder(2 ether, 70e18, LIMIT); // sell HYPE if it rises to 70
        TroyHiddenOrders.Order memory oa = hidden.getOrder(a);
        TroyHiddenOrders.Order memory ob = hidden.getOrder(b);
        assertTrue(oa.commitment != ob.commitment);
        oa.commitment = ob.commitment;
        assertEq(keccak256(abi.encode(oa)), keccak256(abi.encode(ob)));
    }

    function test_place_emitsCiphertextVerbatim() public {
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc);
        bytes memory ct = new bytes(189);
        ct[0] = 0x01;
        ct[188] = 0xff;
        bytes32 c = _commit(alice, p, _sec(60e18, STOP, 100));
        vm.recordLogs();
        vm.prank(alice);
        hidden.place{value: 1 ether}(p, c, ct);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, bytes memory emitted) = abi.decode(logs[logs.length - 1].data, (TroyHiddenOrders.Order, bytes));
        assertEq(emitted, ct);
    }

    // ============================================================ commitment

    /// Same value as scripts/hidden-orders/hidden.mjs VECTOR (node hidden.mjs selftest).
    function test_commitment_matchesHelper() public {
        vm.chainId(99901);
        address at = address(0xaa);
        vm.etch(at, address(hidden).code);
        TroyHiddenOrders.PlaceParams memory p = TroyHiddenOrders.PlaceParams({
            key: PoolKey(
                Currency.wrap(address(0)), Currency.wrap(0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65), 3000, -60, IHooks(address(0))
            ),
            zeroForOne: true,
            amountIn: 1 ether,
            source: IPriceSource(0xc8b978582eCdECcf85D2BC7B8D1EAC81cb31bD1E),
            sourceParams: 0x0000000000000000000000000000000000000000000000000000020000009f01,
            maxPriceAge: 60,
            expiry: 1_900_000_000
        });
        TroyHiddenOrders.Reveal memory r = TroyHiddenOrders.Reveal(55e18, 0, 150, bytes32(uint256(0x1111111111111111111111111111111111111111111111111111111111111111)));
        assertEq(TroyHiddenOrders(at).COMMIT_TAG(), 0x3871769c92563bedae48726c9bcd99bb76a8f5df0f6ec126464b8f7e1fc886f5);
        assertEq(TroyHiddenOrders(at).commitmentOf(address(0xbb), p, r), 0x06d21b08d328c54227040cc7ea991f3bfcbb7df5b2914beeda168ad718353763);
    }

    function test_wrongReveal_rejected() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(1 ether, 60e18, STOP);
        _hypeAt(5900);
        _expectBadReveal(id, TroyHiddenOrders.Reveal(61e18, r.kind, r.maxSlippageBps, r.salt));
        _expectBadReveal(id, TroyHiddenOrders.Reveal(r.triggerPx, LIMIT, r.maxSlippageBps, r.salt));
        _expectBadReveal(id, TroyHiddenOrders.Reveal(r.triggerPx, r.kind, 3000, r.salt));
        _expectBadReveal(id, TroyHiddenOrders.Reveal(r.triggerPx, r.kind, r.maxSlippageBps, bytes32(uint256(r.salt) ^ 1)));
        // the right one fills
        assertGt(_fill(id, r), 0);
    }

    function _expectBadReveal(uint256 id, TroyHiddenOrders.Reveal memory w) internal {
        vm.prank(keeper);
        vm.expectRevert(TroyHiddenOrders.BadReveal.selector);
        hidden.execute(id, w, 0);
    }

    /// Bob copies Alice's commitment (and ciphertext) into an order with his own funds and the
    /// same public terms. Alice's reveal does not open Bob's order.
    function test_reveal_forAnotherOwner_rejected() public {
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc);
        TroyHiddenOrders.Reveal memory r = _sec(60e18, STOP, 100);
        bytes32 c = _commit(alice, p, r);
        vm.prank(alice);
        uint256 ida = hidden.place{value: 1 ether}(p, c, CIPHERTEXT);
        vm.prank(bob);
        uint256 idb = hidden.place{value: 1 ether}(p, c, CIPHERTEXT);
        _hypeAt(5900);
        _expectBadReveal(idb, r);
        assertGt(_fill(ida, r), 0);
    }

    /// A reveal opens only the order whose public terms it was committed with.
    function test_reveal_forAnotherOrder_rejected() public {
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc);
        TroyHiddenOrders.Reveal memory r = _sec(60e18, STOP, 100);
        uint256 id1 = _place(alice, p, r);
        // same secret, other public terms: a different commitment
        p.amountIn = 2 ether;
        uint256 id2 = _place(alice, p, _sec(60e18, STOP, 100));
        p.amountIn = 1 ether;
        p.expiry += 1;
        uint256 id3 = _place(alice, p, _sec(60e18, STOP, 100));
        _hypeAt(5900);
        _expectBadReveal(id2, r);
        _expectBadReveal(id3, r);
        _fill(id1, r);
    }

    function test_reveal_onAnotherChainOrContract_rejected() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(1 ether, 60e18, STOP);
        _hypeAt(5900);
        uint256 chain = block.chainid;
        vm.chainId(chain + 1);
        _expectBadReveal(id, r);
        vm.chainId(chain);

        // a second deployment: a commitment made for the first one does not open orders here
        TroyHiddenOrders other = new TroyHiddenOrders(manager, admin, treasury);
        vm.startPrank(admin);
        other.setKeeper(keeper, true);
        other.setSource(oracleSrc, true);
        vm.stopPrank();
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc);
        TroyHiddenOrders.Reveal memory r2 = _sec(60e18, STOP, 100);
        bytes32 c = hidden.commitmentOf(alice, p, r2);
        vm.prank(alice);
        uint256 oid = other.place{value: 1 ether}(p, c, "");
        vm.prank(keeper);
        vm.expectRevert(TroyHiddenOrders.BadReveal.selector);
        other.execute(oid, r2, 0);
    }

    // ============================================================ secret sanity

    function test_zeroSalt_rejected() public {
        TroyHiddenOrders.Reveal memory r = TroyHiddenOrders.Reveal(60e18, STOP, 100, bytes32(0));
        uint256 id = _place(alice, _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc), r);
        _hypeAt(5900);
        vm.prank(keeper);
        vm.expectRevert(TroyHiddenOrders.BadSecret.selector);
        hidden.execute(id, r, 0);
        // unfillable, but the owner always gets the escrow back
        uint256 b0 = alice.balance;
        vm.prank(alice);
        hidden.cancel(id);
        assertEq(alice.balance - b0, 1 ether);
    }

    function test_badSecretFields_rejected() public {
        TroyHiddenOrders.Reveal[3] memory bad = [_sec(60e18, STOP, 3001), _sec(60e18, 3, 100), _sec(0, STOP, 100)];
        _hypeAt(5900);
        for (uint256 i; i < 3; i++) {
            uint256 id = _place(alice, _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc), bad[i]);
            vm.prank(keeper);
            vm.expectRevert(TroyHiddenOrders.BadSecret.selector);
            hidden.execute(id, bad[i], 0);
        }
    }

    function test_place_rejectsBadParams() public {
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc);
        bytes32 c = _commit(alice, p, _sec(60e18, STOP, 100));
        vm.startPrank(alice);
        vm.expectRevert(TroyHiddenOrders.BadParams.selector);
        hidden.place{value: 1 ether}(p, bytes32(0), "");
        vm.expectRevert(TroyHiddenOrders.BadParams.selector);
        hidden.place{value: 1 ether}(p, c, new bytes(1025));
        p.maxPriceAge = 301;
        vm.expectRevert(TroyHiddenOrders.BadParams.selector);
        hidden.place{value: 1 ether}(p, c, "");
        p.maxPriceAge = 60;
        p.expiry = uint40(block.timestamp);
        vm.expectRevert(TroyHiddenOrders.BadParams.selector);
        hidden.place{value: 1 ether}(p, c, "");
        p.expiry = uint40(block.timestamp + 1 days);
        p.amountIn = 0;
        vm.expectRevert(TroyHiddenOrders.BadAmount.selector);
        hidden.place(p, c, "");
        p.amountIn = 1 ether;
        vm.expectRevert(TroyHiddenOrders.BadAmount.selector);
        hidden.place{value: 0.5 ether}(p, c, "");
        p.source = IPriceSource(address(0xdead));
        vm.expectRevert(TroyHiddenOrders.SourceNotAllowed.selector);
        hidden.place{value: 1 ether}(p, c, "");
        vm.stopPrank();
    }

    /// Per-owner, so a front-runner who copies a pending commitment cannot block its owner.
    function test_commitment_reusePerOwnerOnly() public {
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc);
        bytes32 c = _commit(alice, p, _sec(60e18, STOP, 100));
        // bob front-runs alice's place with her commitment
        vm.prank(bob);
        hidden.place{value: 1 ether}(p, c, "");
        vm.prank(alice);
        hidden.place{value: 1 ether}(p, c, "");
        // alice retries the same place (same salt): refused
        vm.prank(alice);
        vm.expectRevert(TroyHiddenOrders.CommitmentReused.selector);
        hidden.place{value: 1 ether}(p, c, "");
    }

    // ============================================================ kinds

    function test_stopLoss_firesOnlyWhenCrossed_nativeIn() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(10 ether, 60e18, STOP);
        _hypeAt(6100);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.NotTriggered.selector);
        hidden.execute(id, r, 0);
        _hypeAt(5900);
        uint256 u0 = usdc.balanceOf(alice);
        uint256 out = _fill(id, r);
        assertEq(usdc.balanceOf(alice) - u0, out);
        assertApproxEqRel(out, 590e6, 0.006e18);
        assertEq(uint8(_status(id)), uint8(TroyHiddenOrders.Status.Filled));
        assertEq(hidden.escrowed(NATIVE), 0);
    }

    /// The same escrow with kind LIMIT fires the other way: a hidden take-profit.
    function test_limitKind_onSellSide_isTakeProfit() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(10 ether, 70e18, LIMIT);
        _hypeAt(6900);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.NotTriggered.selector);
        hidden.execute(id, r, 0);
        _hypeAt(7100);
        assertApproxEqRel(_fill(id, r), 710e6, 0.006e18);
    }

    function test_limitBuy_firesAtOrBelow_nativeOut() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _usdcOrder(600e6, 60e18, LIMIT);
        _hypeAt(6100);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.NotTriggered.selector);
        hidden.execute(id, r, 0);
        _hypeAt(6000);
        uint256 h0 = alice.balance;
        uint256 out = _fill(id, r);
        assertEq(alice.balance - h0, out);
        assertApproxEqRel(out, 10 ether, 0.006e18);
    }

    function test_dipBid_restingThenFires() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _usdcOrder(600e6, 60e18, DIP);
        assertEq(hidden.getOrder(id).placePx, 65e18);
        _hypeAt(6100);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.NotTriggered.selector);
        hidden.execute(id, r, 0);
        _hypeAt(5950);
        assertGt(_fill(id, r), 0);
    }

    /// A dip bid placed at or above the market would have market-bought: it never fills.
    function test_dipBid_crossedAtPlacement_neverFills() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _usdcOrder(600e6, 66e18, DIP);
        _hypeAt(6000);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.AlreadyTriggered.selector);
        hidden.execute(id, r, 0);
        // the same secret as a LIMIT_BUY would have filled; as DIP the owner cancels
        vm.prank(alice);
        hidden.cancel(id);
    }

    /// No source price at placement (stale oracle): placement works, a dip bid cannot fill,
    /// the other kinds can.
    function test_dipBid_noPlacePrice() public {
        vm.warp(block.timestamp + 31); // Troy Oracle tick expired
        (uint256 d, TroyHiddenOrders.Reveal memory rd) = _usdcOrder(600e6, 60e18, DIP);
        (uint256 l, TroyHiddenOrders.Reveal memory rl) = _usdcOrder(600e6, 60e18, LIMIT);
        assertEq(hidden.getOrder(d).placePx, 0);
        _hypeAt(5950);
        vm.prank(keeper);
        vm.expectRevert(TroyHiddenOrders.NoPlacePrice.selector);
        hidden.execute(d, rd, 0);
        _fill(l, rl);
    }

    /// The hidden trigger rule equals TroyOrders' for every kind, side, trigger and price.
    function testFuzz_triggerDirection_matchesTroyOrders(uint8 kindRaw, bool z, uint64 trigC, uint64 pxC) public {
        uint8 kind = uint8(bound(kindRaw, 0, 1));
        uint256 trig = bound(trigC, 1, 1e12) * 1e16;
        uint256 px = bound(pxC, 1, 1e12) * 1e16;
        uint128 amt = z ? 1 ether : 100e6;
        vm.prank(alice);
        uint256 tid = orders.place{value: z ? amt : 0}(_params(kUsdc, z, TroyOrders.Kind(kind), amt, trig, fixedSrc, 0));
        TroyHiddenOrders.Reveal memory r = _sec(trig, kind, 100);
        uint256 hid = _place(alice, _pp(kUsdc, z, amt, fixedSrc, 0), r);
        fixedSrc.set(px);
        (bool ready,,) = orders.check(tid);
        bool notTriggered;
        vm.prank(keeper);
        try hidden.execute(hid, r, 0) {}
        catch (bytes memory err) {
            notTriggered = bytes4(err) == TroyHiddenOrders.NotTriggered.selector;
        }
        assertEq(ready, !notTriggered);
    }

    // ============================================================ prices

    function test_stalePrice_feedExpired() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(1 ether, 60e18, STOP);
        _hypeAt(5900);
        vm.warp(block.timestamp + 31);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(OracleSource.NoPrice.selector, HYPE));
        hidden.execute(id, r, 0);
    }

    function test_stalePrice_olderThanOrderMaxAge() public {
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc);
        p.maxPriceAge = 10;
        TroyHiddenOrders.Reveal memory r = _sec(60e18, STOP, 100);
        uint256 id = _place(alice, p, r);
        _hypeAt(5900);
        vm.warp(block.timestamp + 20);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.StalePrice.selector);
        hidden.execute(id, r, 0);
    }

    function test_oracleHolds_poolWick_doesNotFire() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(1 ether, 60e18, STOP);
        _moveUsdc(4000);
        feed.set(HYPE, 65e8);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.NotTriggered.selector);
        hidden.execute(id, r, 0);
    }

    // ------------------------------------------------------------- TWAP

    function _memeStop(bytes32 feedId) internal returns (uint256 id, TroyHiddenOrders.Reveal memory r) {
        TroyHiddenOrders.PlaceParams memory p = _pp(kMeme, false, 100_000e18, twapSrc, feedId);
        p.maxPriceAge = 300;
        r = _sec(1200e18, STOP, 3000);
        id = _place(alice, p, r);
    }

    function test_twap_wickDoesNotFire_sustainedDropDoes() public {
        _pokeFor(TWAP_WINDOW + 60, 30);
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _memeStop(memeFeed);
        assertApproxEqRel(hidden.getOrder(id).placePx, 1000e18, 0.001e18);
        _moveTo(kMeme, _sqrt(2000, 1));
        history.poke(memeFeed);
        vm.warp(block.timestamp + 30);
        history.poke(memeFeed);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.NotTriggered.selector);
        hidden.execute(id, r, 0);

        _moveTo(kMeme, _sqrt(1300, 1));
        _pokeFor(TWAP_WINDOW + 300, 30);
        uint256 h0 = alice.balance;
        uint256 out = _fill(id, r);
        assertEq(alice.balance - h0, out);
        assertApproxEqRel(out, uint256(100_000e18) / 1300, 0.02e18);
    }

    /// Audit H-1 kept: a dormant feed poked once does not answer.
    function test_twap_dormantFeed_sparseHistory() public {
        _moveTo(kMeme, _sqrt(1300, 1));
        _pokeFor(TWAP_WINDOW + 60, 30);
        _moveTo(kMeme, _sqrt(1000, 1));
        vm.warp(block.timestamp + 2 hours);
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _memeStop(memeFeed);
        assertEq(hidden.getOrder(id).placePx, 0);
        history.poke(memeFeed);
        vm.prank(keeper);
        vm.expectPartialRevert(PoolTwapSource.SparseHistory.selector);
        hidden.execute(id, r, 0);
    }

    /// Audit H-2 kept: an uncapped feed is refused by the reused adapter.
    function test_twap_uncappedFeed_refused() public {
        bytes32 raw = history.createPoolFeed(kMeme, 200);
        _pokeFor(TWAP_WINDOW + 60, 30);
        history.poke(raw);
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _memeStop(raw);
        vm.prank(keeper);
        vm.expectRevert(PoolTwapSource.FeedNotCapped.selector);
        hidden.execute(id, r, 0);
    }

    // ============================================================ caps

    function test_cap_perToken_openOrdersUnaffected() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        hidden.setMaxOrderIn(NATIVE, 1 ether);

        (uint256 big, TroyHiddenOrders.Reveal memory rb) = _hypeOrder(50 ether, 60e18, STOP);
        vm.prank(admin);
        hidden.setMaxOrderIn(NATIVE, 10 ether);
        _hypeOrder(10 ether, 60e18, STOP);
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 10 ether + 1, oracleSrc, hypeUsdc);
        bytes32 c = _commit(alice, p, _sec(60e18, STOP, 100));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TroyHiddenOrders.AboveCap.selector, 10 ether + 1, 10 ether));
        hidden.place{value: 10 ether + 1}(p, c, "");
        // the USDC side is not capped by the HYPE cap
        _usdcOrder(100_000e6, 60e18, LIMIT);
        // the order placed before the cap still fills
        _hypeAt(5900);
        _fill(big, rb);
    }

    // ====================================================== cancel / expiry

    function test_cancel_ownerOnly_noRevealNeeded() public {
        (uint256 a,) = _hypeOrder(3 ether, 60e18, STOP);
        (uint256 b,) = _usdcOrder(500e6, 60e18, LIMIT);
        vm.prank(attacker);
        vm.expectRevert(TroyHiddenOrders.NotOrderOwner.selector);
        hidden.cancel(a);
        vm.prank(keeper);
        vm.expectRevert(TroyHiddenOrders.NotOrderOwner.selector);
        hidden.cancel(a);
        uint256 h0 = alice.balance;
        uint256 u0 = usdc.balanceOf(alice);
        vm.startPrank(alice);
        hidden.cancel(a);
        hidden.cancel(b);
        vm.expectRevert(TroyHiddenOrders.NotOpen.selector);
        hidden.cancel(a);
        vm.stopPrank();
        assertEq(alice.balance - h0, 3 ether);
        assertEq(usdc.balanceOf(alice) - u0, 500e6);
        assertEq(hidden.escrowed(NATIVE), 0);
        assertEq(hidden.escrowed(address(usdc)), 0);
    }

    function test_cancel_worksWithDeadOracleAndDelistedSource() public {
        (uint256 id,) = _hypeOrder(1 ether, 60e18, STOP);
        vm.warp(block.timestamp + 1 days);
        vm.prank(admin);
        hidden.setSource(oracleSrc, false);
        vm.prank(alice);
        hidden.cancel(id);
    }

    function test_cancelTo_ownerCannotReceiveNative() public {
        NoReceiveOwner o = new NoReceiveOwner();
        vm.deal(address(o), 1 ether);
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, true, 1 ether, oracleSrc, hypeUsdc);
        bytes32 c = _commit(address(o), p, _sec(60e18, STOP, 100));
        uint256 id = o.place{value: 1 ether}(hidden, p, c);
        vm.expectRevert(TroyHiddenOrders.BadParams.selector);
        o.cancelTo(hidden, id, address(0));
        o.cancelTo(hidden, id, bob);
        assertEq(bob.balance, 10_001 ether);
    }

    function test_expiry_boundary_andRefund() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(1 ether, 60e18, STOP);
        (uint256 id2, TroyHiddenOrders.Reveal memory r2) = _hypeOrder(1 ether, 60e18, STOP);
        uint40 exp = hidden.getOrder(id).expiry;
        vm.warp(exp);
        _hypeAt(5900);
        vm.expectRevert(TroyHiddenOrders.NotExpired.selector);
        hidden.refundExpired(id);
        _fill(id, r);
        vm.warp(uint256(exp) + 1);
        feed.set(HYPE, 59e8);
        vm.prank(keeper);
        vm.expectRevert(TroyHiddenOrders.Expired.selector);
        hidden.execute(id2, r2, 0);
        uint256 h0 = alice.balance;
        vm.prank(attacker);
        hidden.refundExpired(id2);
        assertEq(alice.balance - h0, 1 ether);
        vm.expectRevert(TroyHiddenOrders.NotOpen.selector);
        hidden.refundExpired(id);
    }

    // ============================================================ keeper

    function test_onlyKeeperOrOwnerExecutes() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(1 ether, 60e18, STOP);
        (uint256 id2, TroyHiddenOrders.Reveal memory r2) = _hypeOrder(1 ether, 60e18, STOP);
        _hypeAt(5900);
        vm.prank(attacker);
        vm.expectRevert(TroyHiddenOrders.NotKeeper.selector);
        hidden.execute(id, r, 0);
        vm.prank(alice);
        hidden.execute(id, r, 0);
        // removing every keeper leaves the owner's self-fill
        vm.prank(admin);
        hidden.setKeeper(keeper, false);
        vm.prank(keeper);
        vm.expectRevert(TroyHiddenOrders.NotKeeper.selector);
        hidden.execute(id2, r2, 0);
        vm.prank(alice);
        hidden.execute(id2, r2, 0);
    }

    /// Audit M-1 kept: the reveal sits in the public mempool; the keeper's floor stops a sandwich.
    function test_keeperFloor_blocksSandwich_cannotLowerMinOut() public {
        TroyHiddenOrders.Reveal memory r = _sec(60e18, STOP, 500);
        uint256 id = _place(alice, _pp(kUsdc, true, 10 ether, oracleSrc, hypeUsdc), r);
        _hypeAt(5900);
        uint256 quoted = 10 * 59e6 * 9950 / 10_000;
        _moveUsdc(5664); // front-run inside the order's own 5% band
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.BelowMinOut.selector);
        hidden.execute(id, r, quoted);
        _moveUsdc(5000); // beyond the band: a tiny floor does not lower the order's bound
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.BelowMinOut.selector);
        hidden.execute(id, r, 1);
        _moveUsdc(5900);
        vm.prank(keeper);
        assertGe(hidden.execute(id, r, quoted), quoted);
    }

    /// Forced reveal: a front-runner makes the keeper's first execute revert (its floor holds),
    /// which publishes the secret. Nothing is lost: the order stays open and the keeper's next
    /// simulated attempt fills it; the attacker paid two swaps.
    function test_adversarial_forcedRevealByFrontRun_orderStillFills() public {
        TroyHiddenOrders.Reveal memory r = _sec(60e18, STOP, 300);
        uint256 id = _place(alice, _pp(kUsdc, true, 10 ether, oracleSrc, hypeUsdc), r);
        _hypeAt(5900);
        uint256 floor = 10 * 59e6 * 9950 / 10_000;
        _moveUsdc(5800); // attacker pushes the pool in front of the keeper
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.BelowMinOut.selector);
        hidden.execute(id, r, floor);
        assertEq(uint8(_status(id)), uint8(TroyHiddenOrders.Status.Open));
        assertEq(address(hidden).balance, 10 ether);
        _moveUsdc(5900); // attacker back-runs, or arbitrage restores the pool
        vm.prank(keeper);
        assertGe(hidden.execute(id, r, floor), floor);
    }

    /// Escrow can only leave to the order's owner or into that order's own swap: a keeper with
    /// every reveal cannot fill one order's escrow into another pool or another owner.
    function test_adversarial_keeperWithAllSecrets_cannotMoveOtherEscrow() public {
        (uint256 a, TroyHiddenOrders.Reveal memory ra) = _hypeOrder(5 ether, 60e18, STOP);
        TroyHiddenOrders.Reveal memory rb = _sec(60e18, STOP, 100);
        uint256 b = _place(bob, _pp(kUsdc, true, 7 ether, oracleSrc, hypeUsdc), rb);
        _hypeAt(5900);
        _expectBadReveal(a, rb);
        _expectBadReveal(b, ra);
        uint256 bob0 = usdc.balanceOf(bob);
        _fill(b, rb);
        assertApproxEqRel(usdc.balanceOf(bob) - bob0, 7 * 59e6, 0.006e18);
        assertEq(address(hidden).balance, 5 ether);
        assertEq(hidden.escrowed(NATIVE), 5 ether);
    }

    function test_place_erc20WithValue_rejected() public {
        TroyHiddenOrders.PlaceParams memory p = _pp(kUsdc, false, 100e6, oracleSrc, hypeUsdc);
        bytes32 c = _commit(alice, p, _sec(60e18, LIMIT, 100));
        vm.prank(alice);
        vm.expectRevert(TroyHiddenOrders.BadAmount.selector);
        hidden.place{value: 1}(p, c, "");
    }

    function test_keeperCannotRedirect_outputGoesToOwner() public {
        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(10 ether, 60e18, STOP);
        _hypeAt(5900);
        uint256 k0 = usdc.balanceOf(keeper);
        uint256 a0 = usdc.balanceOf(alice);
        uint256 out = _fill(id, r);
        assertEq(usdc.balanceOf(keeper), k0);
        assertEq(usdc.balanceOf(alice) - a0, out);
    }

    function test_unlockCallback_onlyDuringExecute() public {
        vm.expectRevert(TroyHiddenOrders.NotPM.selector);
        hidden.unlockCallback("");
        vm.prank(address(manager));
        vm.expectRevert(TroyHiddenOrders.NotPM.selector);
        hidden.unlockCallback("");
    }

    function test_partialFill_reverts_escrowIntact() public {
        PoolKey memory k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(address(usdc)), 500, 10, IHooks(address(0)));
        manager.initialize(k, _sqrt(59e6, 1e18));
        (, int24 tick,,) = manager.getSlot0(k.toId());
        int24 lo = (tick / 10) * 10 - 100;
        modifyLiquidityRouter.modifyLiquidity{value: 100 ether}(k, ModifyLiquidityParams(lo, lo + 200, 1e12, 0), "");
        TroyHiddenOrders.Reveal memory r = _sec(60e18, STOP, 3000);
        uint256 id = _place(alice, _pp(k, true, 1000 ether, oracleSrc, hypeUsdc), r);
        feed.set(HYPE, 59e8);
        vm.prank(keeper);
        vm.expectPartialRevert(TroyHiddenOrders.PartialFill.selector);
        hidden.execute(id, r, 0);
        assertEq(address(hidden).balance, 1000 ether);
        assertEq(uint8(_status(id)), uint8(TroyHiddenOrders.Status.Open));
    }

    // ============================================================ fee / admin

    function test_fee_capSnapshotAndRecipient() public {
        vm.prank(admin);
        vm.expectRevert(TroyHiddenOrders.BadParams.selector);
        hidden.setFeeBps(51);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        hidden.setFeeBps(0);

        (uint256 id, TroyHiddenOrders.Reveal memory r) = _hypeOrder(10 ether, 60e18, STOP); // 10 bps
        vm.prank(admin);
        hidden.setFeeBps(50);
        (uint256 id2, TroyHiddenOrders.Reveal memory r2) = _hypeOrder(10 ether, 60e18, STOP); // 50 bps
        assertEq(hidden.getOrder(id).feeBps, 10);
        assertEq(hidden.getOrder(id2).feeBps, 50);
        _hypeAt(5900);
        uint256 t0 = usdc.balanceOf(treasury);
        uint256 out = _fill(id, r);
        uint256 fee = usdc.balanceOf(treasury) - t0;
        assertEq(fee, (out + fee) * 10 / 10_000);
        t0 = usdc.balanceOf(treasury);
        uint256 out2 = _fill(id2, r2);
        uint256 fee2 = usdc.balanceOf(treasury) - t0;
        assertEq(fee2, (out2 + fee2) * 50 / 10_000);
    }

    function test_keeperEncryptionKey_ownerOnly_emitted_bounded() public {
        bytes memory key = abi.encodePacked(keccak256("x25519 pub"));
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        hidden.setKeeperEncryptionKey(key);
        vm.startPrank(admin);
        vm.expectRevert(TroyHiddenOrders.BadParams.selector);
        hidden.setKeeperEncryptionKey("");
        vm.expectRevert(TroyHiddenOrders.BadParams.selector);
        hidden.setKeeperEncryptionKey(new bytes(129));
        vm.expectEmit(address(hidden));
        emit KeeperEncryptionKeySet(key);
        hidden.setKeeperEncryptionKey(key);
        vm.stopPrank();
        assertEq(hidden.keeperEncryptionKey(), key);
    }

    function test_place_rejectsFeeOnTransfer() public {
        FeeToken fot = new FeeToken();
        fot.mint(alice, 1e24);
        (address a, address b) = address(fot) < address(usdc) ? (address(fot), address(usdc)) : (address(usdc), address(fot));
        PoolKey memory k = PoolKey(Currency.wrap(a), Currency.wrap(b), 3000, 60, IHooks(address(0)));
        TroyHiddenOrders.PlaceParams memory p = _pp(k, a == address(fot), 1e18, fixedSrc, 0);
        bytes32 c = _commit(alice, p, _sec(1e18, STOP, 100));
        vm.startPrank(alice);
        fot.approve(address(hidden), type(uint256).max);
        vm.expectRevert(TroyHiddenOrders.FeeOnTransfer.selector);
        hidden.place(p, c, "");
        vm.stopPrank();
    }

    // ============================================================ reentrancy

    function test_reentrantInputToken_refused() public {
        (uint256 victim, TroyHiddenOrders.Reveal memory rv) = _hypeOrder(10 ether, 60e18, STOP);
        _hypeAt(5900);
        ReentrantHiddenToken t = new ReentrantHiddenToken();
        t.mint(alice, 1e24);
        t.arm(hidden, victim, rv);
        (address a, address b) = address(t) < address(usdc) ? (address(t), address(usdc)) : (address(usdc), address(t));
        PoolKey memory k = PoolKey(Currency.wrap(a), Currency.wrap(b), 3000, 60, IHooks(address(0)));
        TroyHiddenOrders.PlaceParams memory p = _pp(k, a == address(t), 1e18, fixedSrc, 0);
        bytes32 c = _commit(alice, p, _sec(1e18, STOP, 100));
        vm.startPrank(alice);
        t.approve(address(hidden), type(uint256).max);
        hidden.place(p, c, "");
        vm.stopPrank();
        assertTrue(t.allRefused());
        assertEq(uint8(_status(victim)), uint8(TroyHiddenOrders.Status.Open));
    }

    function test_hookCannotReenterDuringFill() public {
        (uint256 other, TroyHiddenOrders.Reveal memory ro) = _hypeOrder(5 ether, 60e18, STOP);
        address hook = address(uint160(Hooks.BEFORE_SWAP_FLAG) | (uint160(0x5151) << 144));
        vm.etch(hook, address(new ReenterHiddenHook()).code);
        PoolKey memory k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(address(usdc)), 3000, 60, IHooks(hook));
        manager.initialize(k, _sqrt(59e6, 1e18));
        modifyLiquidityRouter.modifyLiquidity{value: 2_000_000 ether}(k, ModifyLiquidityParams(-887220, 887220, 1e18, 0), "");
        TroyHiddenOrders.Reveal memory r = _sec(60e18, STOP, 100);
        uint256 id = _place(alice, _pp(k, true, 10 ether, oracleSrc, hypeUsdc), r);
        feed.set(HYPE, 59e8);
        _moveUsdc(5900);
        ReenterHiddenHook(hook).arm(hidden, other, ro);
        _fill(id, r);
        assertEq(ReenterHiddenHook(hook).refusals(), 3);
        assertEq(uint8(_status(other)), uint8(TroyHiddenOrders.Status.Open));
        assertEq(address(hidden).balance, 5 ether);
    }

    // ============================================================ accounting

    function test_escrowMatchesBalances_acrossOwners() public {
        (uint256 a, TroyHiddenOrders.Reveal memory ra) = _hypeOrder(3 ether, 60e18, STOP);
        TroyHiddenOrders.Reveal memory rb = _sec(60e18, STOP, 100);
        uint256 b = _place(bob, _pp(kUsdc, true, 4 ether, oracleSrc, hypeUsdc), rb);
        (uint256 c,) = _usdcOrder(700e6, 50e18, DIP);
        assertEq(hidden.escrowed(NATIVE), 7 ether);
        assertEq(address(hidden).balance, 7 ether);
        assertEq(usdc.balanceOf(address(hidden)), 700e6);
        _hypeAt(5900);
        _fill(a, ra);
        assertEq(address(hidden).balance, 4 ether);
        _fill(b, rb);
        vm.prank(alice);
        hidden.cancel(c);
        assertEq(address(hidden).balance, 0);
        assertEq(usdc.balanceOf(address(hidden)), 0);
        assertEq(hidden.escrowed(NATIVE) + hidden.escrowed(address(usdc)), 0);
    }

    // ============================================================ utils

    function _contains(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length > hay.length) return false;
        for (uint256 i; i + needle.length <= hay.length; i++) {
            bool m = true;
            for (uint256 j; j < needle.length; j++) {
                if (hay[i + j] != needle[j]) {
                    m = false;
                    break;
                }
            }
            if (m) return true;
        }
        return false;
    }
}
