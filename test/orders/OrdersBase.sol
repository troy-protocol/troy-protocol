// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {TroyOrders} from "../../src/orders/TroyOrders.sol";
import {IPriceSource} from "../../src/orders/IPriceSource.sol";
import {OracleSource, ITroyFeed} from "../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../src/orders/PoolTwapSource.sol";
import {PriceHistory} from "../../src/oracle/PriceHistory.sol";
import {MockHyperCoreReader} from "../../src/oracle/MockHyperCoreReader.sol";

/// Same staleness rule as PoseidonFeed: a tick older than maxAge reads 0; ticks().at is the push time.
contract MockTroyFeed is ITroyFeed {
    uint32 public maxAge = 30;
    mapping(uint32 => uint64) public px;
    mapping(uint32 => uint40) public at;

    function set(uint32 asset, uint64 p) external {
        px[asset] = p;
        at[asset] = uint40(block.timestamp);
    }

    function oraclePx(uint32 asset) external view returns (uint64) {
        uint40 t = at[asset];
        return t != 0 && block.timestamp <= uint256(t) + maxAge ? px[asset] : 0;
    }

    function ticks(uint32 asset) external view returns (uint64, uint64, uint64, uint64, uint40) {
        return (px[asset], px[asset], 0, 0, at[asset]);
    }
}

/// A token that burns 1% of every transfer.
contract FeeToken is MockERC20 {
    constructor() MockERC20("FOT", "FOT", 18) {}

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        uint256 burn = amount / 100;
        super.transferFrom(from, to, amount);
        _burn(to, burn);
        return true;
    }
}

/// Local Elysium stand-in: fresh PoolManager; HYPE/USDC at $65 (HYPE on Troy Oracle), and
/// HYPE/MEME at 1 HYPE = 1000 MEME (no Hyperliquid price; priced by a pool TWAP).
abstract contract OrdersBase is Test, Deployers {
    using StateLibrary for IPoolManager;

    uint32 constant HYPE = 159;
    address constant NATIVE = address(0);
    uint32 constant TWAP_WINDOW = 600;
    uint32 constant TWAP_MAX_GAP = 60;

    MockTroyFeed feed;
    OracleSource oracleSrc;
    MockHyperCoreReader reader;
    PriceHistory history;
    PoolTwapSource twapSrc;
    TroyOrders orders;
    MockERC20 usdc;
    MockERC20 meme;
    PoolKey kUsdc;
    PoolKey kMeme;
    bytes32 hypeUsdc; // OracleSource params: HYPE feed / USDC stable
    bytes32 memeFeed; // PriceHistory feed id of kMeme

    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address attacker = makeAddr("attacker");

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        deployFreshManagerAndRouters();

        feed = new MockTroyFeed();
        feed.set(HYPE, 65e8);
        oracleSrc = new OracleSource(feed);
        hypeUsdc = oracleSrc.encode(1, HYPE, 2, 0);

        usdc = new MockERC20("USDC", "USDC", 6);
        meme = new MockERC20("MEME", "MEME", 18);
        vm.deal(address(this), 10_000_000 ether);
        usdc.mint(address(this), 1e30);
        meme.mint(address(this), 1e30);
        usdc.approve(address(modifyLiquidityRouter), type(uint256).max);
        usdc.approve(address(swapRouter), type(uint256).max);
        meme.approve(address(modifyLiquidityRouter), type(uint256).max);
        meme.approve(address(swapRouter), type(uint256).max);

        kUsdc = _pool(address(usdc), _sqrt(65e6, 1e18), 1e18);
        kMeme = _pool(address(meme), _sqrt(1000, 1), 3e23);

        reader = new MockHyperCoreReader();
        history = new PriceHistory(reader, manager, 60);
        memeFeed = history.createPoolFeedWith(kMeme, 10, 500, 200);
        twapSrc = new PoolTwapSource(history, TWAP_WINDOW, TWAP_MAX_GAP);

        orders = new TroyOrders(manager, admin, treasury);
        vm.startPrank(admin);
        orders.setKeeper(keeper, true);
        orders.setSource(oracleSrc, true);
        orders.setSource(twapSrc, true);
        vm.stopPrank();

        vm.deal(alice, 10_000 ether);
        usdc.mint(alice, 1e12);
        meme.mint(alice, 1e24);
        vm.startPrank(alice);
        usdc.approve(address(orders), type(uint256).max);
        meme.approve(address(orders), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------- helpers

    /// sqrt(price) in Q96, price = raw token1 per raw token0
    function _sqrt(uint256 num, uint256 den) internal pure returns (uint160) {
        return uint160(Math.sqrt((num << 192) / den));
    }

    function _pool(address token, uint160 sqrtP, int256 liq) internal returns (PoolKey memory k) {
        k = PoolKey(Currency.wrap(NATIVE), Currency.wrap(token), 3000, 60, IHooks(address(0)));
        manager.initialize(k, sqrtP);
        modifyLiquidityRouter.modifyLiquidity{value: 2_000_000 ether}(
            k, ModifyLiquidityParams(-887220, 887220, liq, 0), ""
        );
    }

    /// Move a pool's price to `target` (sqrt Q96) with a swap by someone else.
    function _moveTo(PoolKey memory k, uint160 target) internal {
        (uint160 cur,,,) = manager.getSlot0(k.toId());
        if (cur == target) return;
        bool z = target < cur; // selling currency0 lowers the price
        swapRouter.swap{value: z ? 1_000_000 ether : 0}(
            k, SwapParams(z, -int256(1e30), target), PoolSwapTest.TestSettings(false, false), ""
        );
    }

    /// HYPE/USDC pool to `usd` dollars per HYPE (whole dollars, 1e2 = cents precision via num).
    function _moveUsdc(uint256 usdCents) internal {
        _moveTo(kUsdc, _sqrt(usdCents * 1e4, 1e18));
    }

    function _params(PoolKey memory k, bool z, TroyOrders.Kind kind, uint128 amt, uint256 trig, IPriceSource src, bytes32 sp)
        internal
        view
        returns (TroyOrders.PlaceParams memory p)
    {
        p = TroyOrders.PlaceParams({
            key: k,
            zeroForOne: z,
            kind: kind,
            amountIn: amt,
            triggerPx: trig,
            source: src,
            sourceParams: sp,
            maxSlippageBps: 100,
            maxPriceAge: 60,
            expiry: uint40(block.timestamp + 7 days)
        });
    }

    /// Alice: stop-loss selling `amt` native HYPE for USDC at `trigUsd` (1e18).
    function _placeStopHype(uint128 amt, uint256 trig) internal returns (uint256) {
        vm.prank(alice);
        return orders.place{value: amt}(_params(kUsdc, true, TroyOrders.Kind.STOP_LOSS, amt, trig, oracleSrc, hypeUsdc));
    }

    /// Alice: buy HYPE with `amt` USDC when HYPE <= trig.
    function _placeBuyHype(TroyOrders.Kind kind, uint128 amt, uint256 trig) internal returns (uint256) {
        vm.prank(alice);
        return orders.place(_params(kUsdc, false, kind, amt, trig, oracleSrc, hypeUsdc));
    }

    /// Poke the MEME feed every `step` seconds for `secs` seconds.
    function _pokeFor(uint256 secs, uint256 step) internal {
        for (uint256 t; t < secs; t += step) {
            vm.warp(block.timestamp + step);
            history.poke(memeFeed);
        }
    }
}
