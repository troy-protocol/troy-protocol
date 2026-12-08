// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

import {PriceHistory} from "../../src/oracle/PriceHistory.sol";

/// @notice BROADCASTABLE. Creates the capped pool feeds that PoolTwapSource (10-minute window,
///         60 s max gap) accepts, on the LIVE PriceHistory, for the pools Troy Orders launches with:
///         TROY (Hermes v2 sister and Montra main) and the deepest other Hermes v2 pools
///         (YTR, UNSEEN, BLOB/KNTQ). The other Hermes v2 sisters hold under 0.1 HYPE each
///         (2026-12-08) and are left out; add them here when they have depth.
///
///         Feed params, checked against PoolTwapSource's rules:
///           maxTickMove 500  (1..500: FeedNotCapped otherwise)
///           minInterval 10 s (window/120 = 5 <= 10 <= maxGap 60: BadInterval otherwise)
///           cardinality 128  (128 x 10 s = 1280 s >= the 600 s window even if poked at every
///                             allowed second, so the buffer can never be wrapped short of a window)
///         Feed creation is permissionless and idempotent (an existing feed is only grown).
///         A new feed answers only after a full window of pokes at most 60 s apart: the keeper
///         must start `pokeMany(feedIds())` right after this runs (every ~30 s).
/// Dry run:  forge script script/orders/CreateOrderFeeds.s.sol --out out-orders --cache-path cache-orders \
///             --rpc-url $ELYSIUM_RPC_URL --sender 0xc975eaAD1412338AA882506C39114B82c00654eD
/// Live:     same + --account troy-deployer --broadcast --slow
contract CreateOrderFeeds is Script {
    PriceHistory public constant HISTORY = PriceHistory(0x48De455540928f19e152cC15136Da9B1F666BD63);
    address public constant DEPLOYER = 0xc975eaAD1412338AA882506C39114B82c00654eD;

    address public constant HERMES = 0x2378c8F9c005c3F46545779E6219f37A4F9220c0; // Hermes v2
    address public constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address public constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address public constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;
    address public constant YTR = 0x5eBd8EfB0ff0387702365Ec0BACcDA20621F54eb;
    address public constant UNSEEN = 0x6d1523348ad84210eE51d08676618fF5DD2B2819;
    address public constant BLOB = 0x547A2a9C5AF6E4372EAD794e80EaF3F42dbBaaaC;

    uint16 public constant MIN_INTERVAL = 10;
    uint24 public constant MAX_TICK_MOVE = 500;
    uint16 public constant CARDINALITY = 128;

    function pools() public pure returns (PoolKey[] memory k, string[] memory names) {
        k = new PoolKey[](5);
        names = new string[](5);
        (k[0], names[0]) = (_hermes(address(0), TROY), "TROY/HYPE Hermes v2");
        (k[1], names[1]) = (
            PoolKey(Currency.wrap(address(0)), Currency.wrap(TROY), 8388608, 200, IHooks(MONTRA_HOOK)),
            "TROY/HYPE Montra"
        );
        (k[2], names[2]) = (_hermes(address(0), YTR), "YTR/HYPE Hermes v2");
        (k[3], names[3]) = (_hermes(address(0), UNSEEN), "UNSEEN/HYPE Hermes v2");
        (k[4], names[4]) = (_hermes(BLOB, KNTQ), "BLOB/KNTQ Hermes v2");
    }

    /// @notice The feed ids this script creates (what the keeper pokes and the UI puts in `sourceParams`).
    function feedIds() public pure returns (bytes32[] memory ids) {
        (PoolKey[] memory k,) = pools();
        ids = new bytes32[](k.length);
        for (uint256 i; i < k.length; i++) {
            ids[i] = keccak256(
                abi.encode(PriceHistory.Kind.Pool, keccak256(abi.encode(k[i])), MIN_INTERVAL, MAX_TICK_MOVE)
            );
        }
    }

    function run() external returns (bytes32[] memory ids) {
        require(block.chainid == 99901, "Elysium only");
        address sender = vm.envOr("DEPLOYER", DEPLOYER);
        (PoolKey[] memory k, string[] memory names) = pools();
        ids = new bytes32[](k.length);

        vm.startBroadcast(sender);
        for (uint256 i; i < k.length; i++) {
            ids[i] = HISTORY.createPoolFeedWith(k[i], MIN_INTERVAL, MAX_TICK_MOVE, CARDINALITY);
        }
        vm.stopBroadcast();

        bytes32[] memory expect = feedIds();
        for (uint256 i; i < k.length; i++) {
            require(ids[i] == expect[i], "feed id");
            PriceHistory.Feed memory f = HISTORY.getFeed(ids[i]);
            require(f.maxTickMove == MAX_TICK_MOVE && f.minInterval == MIN_INTERVAL, "feed params");
            require(f.cardinalityNext >= CARDINALITY, "cardinality");
            console.log(names[i]);
            console.logBytes32(ids[i]);
        }
    }

    function _hermes(address c0, address c1) internal pure returns (PoolKey memory) {
        return PoolKey(Currency.wrap(c0), Currency.wrap(c1), 3000, 60, IHooks(HERMES));
    }
}
