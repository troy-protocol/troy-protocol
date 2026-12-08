// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

import {TroyHiddenOrders} from "../../../../src/orders/TroyHiddenOrders.sol";
import {IPriceSource} from "../../../../src/orders/IPriceSource.sol";
import {OracleSource, ITroyFeed} from "../../../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../../../src/orders/PoolTwapSource.sol";
import {PriceHistory} from "../../../../src/oracle/PriceHistory.sol";
import {DeployHiddenOrders} from "../../../../script/orders/DeployHiddenOrders.s.sol";
import {CreateOrderFeeds} from "../../../../script/orders/CreateOrderFeeds.s.sol";

/// @notice Troy Hidden Orders on a fork of CURRENT Elysium mainnet: the deploy script runs as the
///         deployer and reuses the DEPLOYED OracleSource and PoolTwapSource of the live Troy Orders.
///         Live PoolManager, PoseidonFeed, PriceHistory, pools, hooks and tokens. End to end, with
///         the keeper wallet filling through `execute(id, reveal, minOutFloor)` after a simulation:
///           - a hidden HYPE stop-loss priced by Troy Oracle (hookless HYPE/USDC 0.30%),
///             next to a hidden take-profit on the same escrow that must not fire;
///           - a hidden TROY dip bid on the Hermes v2 TROY pool's 10-minute TWAP.
///
///         export ELYSIUM_RPC_URL=...   (never committed; the tests skip without it)
///         forge test --out out-hidden --cache-path cache-hidden --match-path 'test/orders/hidden/fork/*' -vv
contract TroyHiddenOrdersFork is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant FEED = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22;
    PriceHistory constant HISTORY = PriceHistory(0x48De455540928f19e152cC15136Da9B1F666BD63);
    address constant DEPLOYER = 0xc975eaAD1412338AA882506C39114B82c00654eD;
    address constant KEEPER = 0x339066429e076CD40E4e59fD1A2624181f65c37D;
    address constant FEE_RECIPIENT = 0xb6FDded98A8315c02f58918e29c4F39972C546D9;
    address constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    OracleSource constant ORACLE_SRC = OracleSource(0xc8b978582eCdECcf85D2BC7B8D1EAC81cb31bD1E);
    PoolTwapSource constant TWAP_SRC = PoolTwapSource(0x21CB9471c75d4dbf4e630515e4164c6Bec7ec554);
    uint32 constant HYPE_ASSET = 159;
    bytes constant ENC_KEY = hex"8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a";

    TroyHiddenOrders hidden;
    PoolKey hypeUsdc;
    PoolKey hermesTroy;
    bytes32 troyFeed;
    uint256 nonce0;
    uint256 saltN;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        string memory rpc = vm.envOr("ELYSIUM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        for (uint256 i; i < 60 && ITroyFeed(FEED).oraclePx(HYPE_ASSET) == 0; i++) {
            vm.rollFork(block.number - 1);
        }
        require(ITroyFeed(FEED).oraclePx(HYPE_ASSET) != 0, "no fresh Troy Oracle block found");

        nonce0 = vm.getNonce(DEPLOYER);
        vm.setEnv("KEEPER_ENC_KEY", vm.toString(ENC_KEY));
        hidden = new DeployHiddenOrders().run();

        hypeUsdc = PoolKey(Currency.wrap(address(0)), Currency.wrap(USDC), 3000, 60, IHooks(address(0)));
        (PoolKey[] memory k,) = new CreateOrderFeeds().pools();
        hermesTroy = k[0];
        // the feed CreateOrderFeeds makes (idempotent: only grows an existing one)
        troyFeed = HISTORY.createPoolFeedWith(hermesTroy, 10, 500, 128);
        assertEq(troyFeed, new CreateOrderFeeds().feedIds()[0]);

        vm.deal(alice, 1000 ether);
        deal(USDC, alice, 100_000e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(hidden), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------- helpers

    function _pp(PoolKey memory k, bool z, uint128 amt, IPriceSource src, bytes32 sp)
        internal
        view
        returns (TroyHiddenOrders.PlaceParams memory)
    {
        return TroyHiddenOrders.PlaceParams(k, z, amt, src, sp, 60, uint40(block.timestamp + 7 days));
    }

    function _place(TroyHiddenOrders.PlaceParams memory p, uint256 trig, uint8 kind, uint16 slip)
        internal
        returns (uint256 id, TroyHiddenOrders.Reveal memory r, uint256 gasUsed)
    {
        r = TroyHiddenOrders.Reveal(trig, kind, slip, keccak256(abi.encode("fork salt", ++saltN, block.timestamp)));
        bytes32 c = hidden.commitmentOf(alice, p, r);
        bytes memory ct = new bytes(189); // the v1 envelope size (contents opaque to the contract)
        vm.prank(alice, alice);
        uint256 g = gasleft();
        id = hidden.place{value: p.zeroForOne && p.key.currency0.isAddressZero() ? p.amountIn : 0}(p, c, ct);
        gasUsed = g - gasleft();
        // the secret is nowhere in the order
        TroyHiddenOrders.Order memory o = hidden.getOrder(id);
        assertEq(o.commitment, c);
        assertTrue(o.placePx != trig);
    }

    /// The keeper bot: simulate execute with the reveal from the keeper (on its own node), roll
    /// back, then send with the simulated output less 10 bps as the floor.
    function _keeperFill(uint256 id, TroyHiddenOrders.Reveal memory r) internal returns (uint256 out, uint256 gasUsed) {
        uint256 snap = vm.snapshotState();
        vm.prank(KEEPER, KEEPER);
        uint256 sim = hidden.execute(id, r, 0);
        vm.revertToState(snap);
        vm.prank(KEEPER, KEEPER);
        uint256 g = gasleft();
        out = hidden.execute(id, r, sim * 9990 / 10_000);
        gasUsed = g - gasleft();
        assertEq(out, sim);
    }

    function _poke(uint256 secs) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = troyFeed;
        for (uint256 t; t < secs; t += 30) {
            vm.warp(block.timestamp + 30);
            vm.prank(KEEPER, KEEPER);
            HISTORY.pokeMany(ids);
        }
    }

    // =============================================================== tests

    function test_fork_deployState() public view {
        assertEq(address(hidden), vm.computeCreateAddress(DEPLOYER, nonce0));
        assertEq(hidden.owner(), DEPLOYER);
        assertEq(hidden.feeBps(), 10);
        assertEq(hidden.feeRecipient(), FEE_RECIPIENT);
        assertTrue(hidden.isKeeper(KEEPER));
        assertTrue(hidden.isSource(IPriceSource(address(ORACLE_SRC))));
        assertTrue(hidden.isSource(IPriceSource(address(TWAP_SRC))));
        assertEq(hidden.maxOrderIn(address(0)), 25 ether);
        assertEq(hidden.maxOrderIn(USDC), 1500e6);
        assertEq(hidden.maxOrderIn(TROY), 4_000_000 ether);
        assertEq(hidden.keeperEncryptionKey(), ENC_KEY);
        console.log("deployer nonce / TroyHiddenOrders:", nonce0, address(hidden));
    }

    /// What the broadcast costs: the same 8 transactions the script sends, measured on the fork
    /// (execution gas; each transaction also pays 21k base + calldata).
    function test_fork_deployGas() public {
        uint256 g = gasleft();
        vm.startPrank(DEPLOYER);
        TroyHiddenOrders h = new TroyHiddenOrders(PM, DEPLOYER, FEE_RECIPIENT);
        h.setSource(IPriceSource(address(ORACLE_SRC)), true);
        h.setSource(IPriceSource(address(TWAP_SRC)), true);
        h.setKeeper(KEEPER, true);
        h.setMaxOrderIn(address(0), 25 ether);
        h.setMaxOrderIn(USDC, 1500e6);
        h.setMaxOrderIn(TROY, 4_000_000 ether);
        h.setKeeperEncryptionKey(ENC_KEY);
        vm.stopPrank();
        uint256 used = g - gasleft();
        // the test EVM does not meter the code deposit: add 200 gas per runtime byte, the CREATE
        // base and the initcode calldata (16 gas/byte upper bound), plus 21k per admin call
        uint256 est = used + 200 * address(h).code.length + 53_000 + 16 * type(TroyHiddenOrders).creationCode.length + 7 * 21_000;
        console.log("metered execution gas / runtime bytes:", used, address(h).code.length);
        console.log("estimated total gas of the broadcast:", est);
        console.log("block basefee (wei):", block.basefee);
    }

    /// Hidden HYPE stop on Troy Oracle (deployed adapter), plus a hidden take-profit on the same
    /// escrow that stays put, a capped order, a wrong reveal and a cancel.
    function test_fork_hypeStop_oracle() public {
        bytes32 sp = ORACLE_SRC.encode(1, HYPE_ASSET, 2, 0);
        (uint256 px, uint256 at) = ORACLE_SRC.price(hypeUsdc, sp);
        console.log("block / Troy Oracle HYPE (cents) / age s:", block.number, px / 1e16, block.timestamp - at);

        (uint256 stop, TroyHiddenOrders.Reveal memory rs, uint256 gPlace) = _place(_pp(hypeUsdc, true, 1 ether, ORACLE_SRC, sp), px * 101 / 100, 0, 200);
        (uint256 tp, TroyHiddenOrders.Reveal memory rt,) = _place(_pp(hypeUsdc, true, 1 ether, ORACLE_SRC, sp), px * 110 / 100, 1, 200);
        assertEq(hidden.getOrder(stop).placePx, px);

        // guarded launch cap
        TroyHiddenOrders.PlaceParams memory big = _pp(hypeUsdc, true, 26 ether, ORACLE_SRC, sp);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TroyHiddenOrders.AboveCap.selector, 26 ether, 25 ether));
        hidden.place{value: 26 ether}(big, bytes32(uint256(1)), "");

        // the take-profit (kind LIMIT on a HYPE escrow) fires above, not now
        vm.prank(KEEPER, KEEPER);
        vm.expectPartialRevert(TroyHiddenOrders.NotTriggered.selector);
        hidden.execute(tp, rt, 0);
        // a wrong reveal never opens an order
        vm.prank(KEEPER, KEEPER);
        vm.expectRevert(TroyHiddenOrders.BadReveal.selector);
        hidden.execute(stop, rt, 0);

        uint256 u0 = IERC20(USDC).balanceOf(alice);
        uint256 f0 = IERC20(USDC).balanceOf(FEE_RECIPIENT);
        (uint256 out, uint256 g) = _keeperFill(stop, rs);
        assertEq(IERC20(USDC).balanceOf(alice) - u0, out);
        assertGt(IERC20(USDC).balanceOf(FEE_RECIPIENT) - f0, 0);
        console.log("HIDDEN ORACLE STOP 1 HYPE: USDC out (1e6) / place gas / execute gas:", out, gPlace, g);
        console.log("  shortfall vs Troy Oracle, bps:");
        console.logInt((int256(px / 1e12) - int256(out)) * 10_000 / int256(px / 1e12));

        uint256 h0 = alice.balance;
        vm.prank(alice);
        hidden.cancel(tp);
        assertEq(alice.balance - h0, 1 ether);
        assertEq(address(hidden).balance, 0);
        assertEq(hidden.escrowed(address(0)), 0);
    }

    /// Hidden TROY dip bid on the Hermes v2 TROY pool's 10-minute TWAP (deployed adapter).
    function test_fork_troyDipBid_hermesTwap() public {
        _poke(660);
        (uint256 px,) = TWAP_SRC.price(hermesTroy, troyFeed); // TROY per HYPE
        console.log("Hermes TROY TWAP, TROY per HYPE:", px / 1e18);

        // buying TROY with HYPE fires when a HYPE buys MORE TROY (price up). One crossed at
        // placement is accepted (nothing can be checked without the secret) but never fills.
        (uint256 crossed, TroyHiddenOrders.Reveal memory rc,) = _place(_pp(hermesTroy, true, 0.2 ether, TWAP_SRC, troyFeed), px * 99 / 100, 2, 300);
        (uint256 dip, TroyHiddenOrders.Reveal memory rd, uint256 gPlace) =
            _place(_pp(hermesTroy, true, 0.2 ether, TWAP_SRC, troyFeed), px * 102 / 100, 2, 300);
        vm.prank(KEEPER, KEEPER);
        vm.expectPartialRevert(TroyHiddenOrders.AlreadyTriggered.selector);
        hidden.execute(crossed, rc, 0);
        vm.prank(KEEPER, KEEPER);
        vm.expectPartialRevert(TroyHiddenOrders.NotTriggered.selector);
        hidden.execute(dip, rd, 0);

        // TROY dips ~6% in the pool and stays there for a window
        PoolSwapTest router = new PoolSwapTest(PM);
        deal(TROY, bob, 1e30);
        vm.startPrank(bob);
        IERC20(TROY).approve(address(router), type(uint256).max);
        (uint160 sp0,,,) = PM.getSlot0(hermesTroy.toId());
        router.swap(hermesTroy, SwapParams(false, -1e29, uint160(uint256(sp0) * 103 / 100)), PoolSwapTest.TestSettings(false, false), "");
        vm.stopPrank();
        _poke(660);

        uint256 t0 = IERC20(TROY).balanceOf(alice);
        (uint256 out, uint256 g) = _keeperFill(dip, rd);
        assertEq(IERC20(TROY).balanceOf(alice) - t0, out);
        (uint256 px2,) = (TWAP_SRC.price(hermesTroy, troyFeed));
        console.log("HIDDEN TWAP DIP_BID 0.2 HYPE -> TROY: out / place gas / execute gas:", out / 1e18, gPlace, g);
        console.log("  TWAP after dip:", px2 / 1e18);

        uint256 h0 = alice.balance;
        vm.prank(alice);
        hidden.cancel(crossed);
        assertEq(alice.balance - h0, 0.2 ether);
        assertEq(address(hidden).balance, 0);
    }
}
