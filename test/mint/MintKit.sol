// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TroyMintHook, IMintFeed, IMintToken} from "../../src/mint/TroyMintHook.sol";
import {TroyMintToken} from "../../src/mint/TroyMintToken.sol";
import {TroyMintVault} from "../../src/mint/TroyMintVault.sol";
import {TroyMintPool, MintPoolTerms} from "../../src/mint/TroyMintPool.sol";

/// Oracle stand-in: the mark reads 0 once the last push is older than 60 s.
contract MintFeed is IMintFeed {
    mapping(uint32 => uint64) public px;
    mapping(uint32 => uint40) public at;

    function set(uint32 a, uint64 p) external {
        px[a] = p;
        at[a] = uint40(block.timestamp);
    }

    function markPx(uint32 a) external view returns (uint64) {
        return at[a] != 0 && block.timestamp <= uint256(at[a]) + 60 ? px[a] : 0;
    }
}

/// Sends quote into the PoolManager and books the ERC-6909 claims straight to `to`,
/// around the pool's own deposit path.
contract Donator is IUnlockCallback {
    IPoolManager immutable pm;

    constructor(IPoolManager _pm) {
        pm = _pm;
    }

    function donate(address token, address to, uint256 amt) external {
        MockERC20(token).transferFrom(msg.sender, address(this), amt);
        pm.unlock(abi.encode(token, to, amt));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address token, address to, uint256 amt) = abi.decode(data, (address, address, uint256));
        pm.sync(Currency.wrap(token));
        MockERC20(token).transfer(address(pm), amt);
        pm.settle();
        pm.mint(to, Currency.wrap(token).toId(), amt);
        return "";
    }
}

/// The engine on a fresh PoolManager: USDC (6 decimals) and NVDA at $150 are on the owner's
/// lists, and markets are opened through the hook like on chain.
abstract contract MintKit is Test, Deployers {
    uint32 constant NVDA = 110002;
    uint64 constant PX = 150e8;
    uint160 constant FLAGS = uint160((1 << 13) | (1 << 11) | (1 << 7) | (1 << 3));
    // Tue 2026-12-01 15:00 UTC (open) and Sat 2026-12-05 15:00 UTC (closed)
    uint256 constant OPEN_TS = 1796137200;
    uint256 constant CLOSED_TS = 1796482800;
    uint32 constant DELAY = 15 minutes;
    uint16 constant FEE = 20; // bps, each way
    uint128 constant NO_CAP = type(uint128).max;

    MintFeed feed;
    TroyMintHook hook;
    MockERC20 usdc;
    Donator donator;

    address troy = makeAddr("troy");
    address treasury = makeAddr("treasury");
    PoolSwapTest.TestSettings S = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

    function _engine() internal {
        vm.warp(OPEN_TS);
        deployFreshManagerAndRouters();
        feed = new MintFeed();
        feed.set(NVDA, PX);
        usdc = new MockERC20("USDC", "USDC", 6);
        donator = new Donator(manager);
        address h = address(FLAGS | (uint160(0x4444) << 144));
        deployCodeTo("TroyMintHook.sol:TroyMintHook", abi.encode(manager, feed, troy, treasury), h);
        hook = TroyMintHook(h);
        vm.startPrank(troy);
        hook.setQuote(address(usdc), true);
        hook.setAsset(NVDA, true);
        vm.stopPrank();
    }

    function _listing(string memory symbol) internal view returns (TroyMintHook.Listing memory) {
        return TroyMintHook.Listing(string.concat("Elysium ", symbol), symbol, NVDA, address(usdc), 20, 80, 0, 0, NO_CAP);
    }

    function _terms() internal pure returns (MintPoolTerms memory) {
        return MintPoolTerms(11_000, DELAY, FEE);
    }

    function _allow(address who) internal {
        vm.prank(troy);
        hook.setCreator(who, true);
    }

    function _keyFor(address t, uint24 fee, int24 spacing) internal view returns (PoolKey memory) {
        (address a, address b) = t < address(usdc) ? (t, address(usdc)) : (address(usdc), t);
        return PoolKey(Currency.wrap(a), Currency.wrap(b), fee, spacing, hook);
    }

    function _swapParams(address t, bool buy, bool exactIn, uint256 amount) internal view returns (SwapParams memory) {
        bool tokenIs0 = t < address(usdc);
        bool z = buy ? !tokenIs0 : tokenIs0; // a buy's input is the quote
        return SwapParams(z, exactIn ? -int256(amount) : int256(amount), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
    }

    function _swapAs(address who, PoolKey memory k, address t, bool buy, bool exactIn, uint256 amount) internal {
        vm.prank(who);
        swapRouter.swap(k, _swapParams(t, buy, exactIn, amount), S, "");
    }

    /// time passes and the oracle is pushed again at the same mark
    function _wait(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + 1);
        feed.set(NVDA, feed.px(NVDA));
    }

    function _claims(address who) internal view returns (uint256) {
        return manager.balanceOf(who, Currency.wrap(address(usdc)).toId());
    }
}
