// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {TroyLiquidity} from "../src/TroyLiquidity.sol";
import {StockPoolDemo} from "../src/StockPoolDemo.sol";

interface IPoseidonCfg {
    struct Config {
        uint32 asset; bool baseIs0; uint8 dec0; uint8 dec1; uint24 baseFee; uint24 maxFee; uint16 calmBps;
        uint16 slope; uint16 depthBps; uint16 imbalanceBps; uint32 sampleSecs; uint16 captureBps;
    }
    function configs(bytes32 id) external view returns (uint32, bool, uint8, uint8, uint24, uint24, uint16, uint16, uint16, uint16, uint32, uint16);
    function setConfig(PoolKey calldata key, Config calldata cfg) external;
}

interface IMarkFeed {
    function markPx(uint32 asset) external view returns (uint64);
}

/// @notice Funds the wNVDAx/USDC Poseidon pool with concentrated liquidity around Hyperliquid's price.
///         1. The demo wallet trades the pool back to Hyperliquid's NVDA mark (a cents-sized swap;
///            its fee goes to our own LP positions).
///         2. A new owner-only LP wallet (TroyLiquidity, owner = the sender) gets USDC_IN USDC.
///         3. It swaps half into wNVDAx through the deepest wNVDAx/USDC pool, slippage-checked
///            against the mark.
///         4. It adds both balances as one position between mark x (1 - RANGE_BPS) and mark x (1 + RANGE_BPS).
///         Only the owner can ever withdraw: modify(key, lo, hi, -L) then withdraw(token, amount).
///         0. (optional) sets the pool's base fee to BASE_FEE pips, every other Poseidon setting unchanged
///            (arbitrage trades still pay the capture fee on the gap).
/// env: HYPE_IN (wei, funds with native HYPE) or USDC_IN (6 decimals, e.g. 300000000 = $300), RANGE_BPS (default 300 = +-3%), MAX_SLIP_BPS (default 200),
///      BASE_FEE (pips, default 500 = 0.05%; 0 = leave the fee as it is)
contract FundPoseidonScript is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address public constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address public constant WNVDAX = 0x11265018bF2d5a99fb71EFaE73aD670203C1dF44;
    address public constant POSEIDON = 0x37B62C41D5eC37F34050dcf66c75630b104120c4;
    address constant FEED = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22;
    address constant DEPTH_HOOK = 0xd4410c4cB192892320fA370367aF7A98510e3dE3;
    StockPoolDemo constant DEMO = StockPoolDemo(payable(0x782C6e93d562302361A29bD3D530A5845b7c6779));
    uint32 constant NVDA = 110002;

    struct Result {
        address wallet;
        int24 lo;
        int24 hi;
        uint128 liquidity;
        uint160 sqrtAfter;
    }

    function poseidonKey() public pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(WNVDAX), Currency.wrap(USDC), 0x800000, 60, IHooks(POSEIDON));
    }

    function depthKey() public pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(WNVDAX), Currency.wrap(USDC), 0x800000, 50, IHooks(DEPTH_HOOK));
    }

    /// sqrtPriceX96 of USDC (6) per wNVDAx (18) at a 1e8 USD mark: sqrt(mark / 1e8 * 1e6 / 1e18 * 2^192)
    function sqrtAtMark(uint256 mark) public pure returns (uint160) {
        return uint160(Math.sqrt((mark << 192) / 1e20));
    }

    uint32 constant HYPE_ASSET = 159;

    /// hookless HYPE/USDC 0.30% pool, the deepest plain one on Elysium
    function hypeUsdcKey() public pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(address(0)), Currency.wrap(USDC), 3000, 60, IHooks(address(0)));
    }

    function run() external virtual {
        uint256 hypeIn = vm.envOr("HYPE_IN", uint256(0));
        uint256 usdcIn = hypeIn == 0 ? vm.envUint("USDC_IN") : 0;
        uint256 rangeBps = vm.envOr("RANGE_BPS", uint256(300));
        uint256 baseFee = vm.envOr("BASE_FEE", uint256(500));
        uint256 slipBps = vm.envOr("MAX_SLIP_BPS", uint256(200));
        vm.startBroadcast();
        if (baseFee != 0) setBaseFee(uint24(baseFee));
        Result memory r = hypeIn == 0 ? execute(msg.sender, usdcIn, rangeBps, slipBps) : executeHype(msg.sender, hypeIn, rangeBps, slipBps);
        vm.stopBroadcast();
        console.log("LP wallet", r.wallet);
        console.log("liquidity", r.liquidity);
        console.logInt(r.lo);
        console.logInt(r.hi);
    }

    function execute(address owner, uint256 usdcIn, uint256 rangeBps, uint256 slipBps) public returns (Result memory r) {
        require(rangeBps >= 100 && rangeBps <= 5000 && slipBps <= 500, "params");
        uint256 mark = IMarkFeed(FEED).markPx(NVDA);
        require(mark > 0, "stale NVDA mark");
        uint160 target = sqrtAtMark(mark);
        _recenter(target);
        TroyLiquidity w = _seed(owner, usdcIn, mark, slipBps);
        r.wallet = address(w);
        (r.lo, r.hi) = _range(target, rangeBps);
        (r.liquidity, r.sqrtAfter) = _add(w, r.lo, r.hi);
    }

    /// Same as execute, funded with native HYPE: the wallet swaps it to USDC first (slippage-checked
    /// against Troy Oracle's HYPE price), then half of the USDC into wNVDAx.
    function executeHype(address owner, uint256 hypeIn, uint256 rangeBps, uint256 slipBps) public returns (Result memory r) {
        require(rangeBps >= 100 && rangeBps <= 5000 && slipBps <= 500, "params");
        uint256 mark = IMarkFeed(FEED).markPx(NVDA);
        uint256 hm = IMarkFeed(FEED).markPx(HYPE_ASSET);
        require(mark > 0 && hm > 0, "stale mark");
        uint160 target = sqrtAtMark(mark);
        TroyLiquidity w = new TroyLiquidity{value: hypeIn}(PM, owner);
        r.wallet = address(w);
        uint256 fairUsdc = hypeIn * hm / 1e20;
        uint256 usdc = w.swap(hypeUsdcKey(), true, hypeIn, fairUsdc * (10_000 - slipBps) / 10_000);
        uint256 half = usdc / 2;
        w.swap(depthKey(), false, half, (half * 1e12 * 1e8 / mark) * (10_000 - slipBps) / 10_000);
        _fundDemo(w, target);
        _recenter(target);
        (r.lo, r.hi) = _range(target, rangeBps);
        (r.liquidity, r.sqrtAfter) = _add(w, r.lo, r.hi);
    }

    /// 0. change only the base fee of the Poseidon pool (owner call)
    function setBaseFee(uint24 baseFee) public {
        PoolKey memory pk = poseidonKey();
        (bool ok, bytes memory raw) = POSEIDON.staticcall(abi.encodeWithSignature("configs(bytes32)", PoolId.unwrap(pk.toId())));
        require(ok, "configs");
        IPoseidonCfg.Config memory c = abi.decode(raw, (IPoseidonCfg.Config)); // same static layout as the getter
        require(c.maxFee > 0 && baseFee <= c.maxFee, "config");
        c.baseFee = baseFee;
        IPoseidonCfg(POSEIDON).setConfig(pk, c);
    }

    /// gives the demo wallet a few dollars of the token it needs to trade the pool back to the mark
    /// (the pool is tiny; what it trades stays in the deployer-owned demo wallet)
    function _fundDemo(TroyLiquidity w, uint160 target) internal {
        (uint160 sp,,,) = PM.getSlot0(poseidonKey().toId());
        if (sp < target) {
            w.withdraw(USDC, 2e6);
            require(IERC20(USDC).transfer(address(DEMO), 2e6), "usdc");
        } else if (sp > target) {
            w.withdraw(WNVDAX, 1e16);
            require(IERC20(WNVDAX).transfer(address(DEMO), 1e16), "wnvdax");
        }
    }

    /// 1. bring the pool back to the mark with whatever the demo wallet holds of the needed token
    function _recenter(uint160 target) internal {
        PoolKey memory pk = poseidonKey();
        (uint160 sp,,,) = PM.getSlot0(pk.toId());
        if (sp > target) {
            uint256 b = IERC20(WNVDAX).balanceOf(address(DEMO));
            if (b > 0) DEMO.trade(pk, true, b, target);
        } else if (sp < target) {
            uint256 b = IERC20(USDC).balanceOf(address(DEMO));
            if (b > 0) DEMO.trade(pk, false, b, target);
        }
    }

    /// 2-3. new owner-only LP wallet, funded with USDC, half swapped into wNVDAx (minOut from the mark)
    function _seed(address owner, uint256 usdcIn, uint256 mark, uint256 slipBps) internal returns (TroyLiquidity w) {
        w = new TroyLiquidity(PM, owner);
        require(IERC20(USDC).transfer(address(w), usdcIn), "usdc");
        uint256 half = usdcIn / 2;
        uint256 fair = half * 1e12 * 1e8 / mark;
        w.swap(depthKey(), false, half, fair * (10_000 - slipBps) / 10_000);
    }

    function _range(uint160 target, uint256 rangeBps) internal pure returns (int24 lo, int24 hi) {
        int24 t = TickMath.getTickAtSqrtPrice(target);
        int24 span = int24(int256(_ticksFor(rangeBps)));
        lo = _floor(t - span, 60);
        hi = _floor(t + span, 60) + 60;
    }

    /// 4. one position from both balances (1% kept back for rounding)
    function _add(TroyLiquidity w, int24 lo, int24 hi) internal returns (uint128 L, uint160 sp) {
        PoolKey memory pk = poseidonKey();
        (sp,,,) = PM.getSlot0(pk.toId());
        uint256 a0 = IERC20(WNVDAX).balanceOf(address(w)) * 99 / 100;
        uint256 a1 = IERC20(USDC).balanceOf(address(w)) * 99 / 100;
        L = LiquidityAmounts.getLiquidityForAmounts(sp, TickMath.getSqrtPriceAtTick(lo), TickMath.getSqrtPriceAtTick(hi), a0, a1);
        require(L > 0, "no liquidity");
        w.modify(pk, lo, hi, int256(uint256(L)));
    }

    /// ticks for a +- bps move: ln(1 + bps/1e4) / ln(1.0001), via the tick of the sqrt ratio
    function _ticksFor(uint256 bps) internal pure returns (uint256) {
        uint160 s = uint160(Math.sqrt(((10_000 + bps) << 192) / 10_000));
        return uint256(int256(TickMath.getTickAtSqrtPrice(s)));
    }

    function _floor(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 c = tick / spacing;
        if (tick < 0 && tick % spacing != 0) c--;
        return c * spacing;
    }
}
