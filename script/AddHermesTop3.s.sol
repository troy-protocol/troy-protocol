// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {TroyLiquidity, IHermes} from "../src/TroyLiquidity.sol";
import {TroyLiquidityQ} from "../src/TroyLiquidityQ.sol";

/// @notice Adds HYPE to the deployer's existing Hermes LP wallets on the three coin pools that captured
///         the most this week: UNSEEN, YTR (HYPE-quoted) and BLOB (KNTQ-quoted). Each wallet buys half in
///         the coin's Montra pool, brings the Hermes pool to Montra's price (a dust swap: Hermes captures
///         the gap), and adds full-range liquidity to its existing position. Owner = the deployer, who can
///         exit any time. A pool whose price is too far from Montra's after the nudge is skipped, not forced.
/// env: HYPE_EACH (wei per pool, default 2.3 HYPE), MAX_DEV_BPS (default 600)
contract AddHermesTop3Script is Script {
    address constant HERMES = 0x2378c8F9c005c3F46545779E6219f37A4F9220c0;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant UNSEEN = 0x6d1523348ad84210eE51d08676618fF5DD2B2819;
    address constant YTR = 0x5eBd8EfB0ff0387702365Ec0BACcDA20621F54eb;
    address constant BLOB = 0x547A2a9C5AF6E4372EAD794e80EaF3F42dbBaaaC;
    address payable constant W_UNSEEN = payable(0xdC5da0275e875f96bb8729ac8B3fAC7aE590e99a);
    address payable constant W_YTR = payable(0xf4774454aa9675D53D501624D280d0a42cd7E7d4);
    address payable constant W_BLOB = payable(0x3b629D45eF7866488CD59354444985b9ee02616B);

    function run() external {
        uint256 each = vm.envOr("HYPE_EACH", uint256(2.3 ether));
        uint16 dev = uint16(vm.envOr("MAX_DEV_BPS", uint256(600)));
        vm.startBroadcast();
        execute(each, dev);
        vm.stopBroadcast();
    }

    function hypeKeys(address token) public pure returns (PoolKey memory main, PoolKey memory sister) {
        main = PoolKey(Currency.wrap(address(0)), Currency.wrap(token), 8388608, 200, IHooks(MONTRA_HOOK));
        sister = PoolKey(Currency.wrap(address(0)), Currency.wrap(token), 3000, 60, IHooks(HERMES));
    }

    function execute(uint256 each, uint16 dev) public {
        _hype("UNSEEN", W_UNSEEN, UNSEEN, each, dev);
        _hype("YTR", W_YTR, YTR, each, dev);
        _blob(each, dev);
    }

    function _hype(string memory sym, address payable w, address token, uint256 each, uint16 dev) internal {
        (PoolKey memory main, PoolKey memory sister) = hypeKeys(token);
        (bool ok,) = w.call{value: each}("");
        require(ok, "fund");
        try TroyLiquidity(w).openSister(main, sister, IHermes(HERMES), 1, 1, dev, block.timestamp + 600) returns (uint128 L, uint256 got) {
            console.log(sym, "added, liquidity", uint256(L));
            console.log("  coins bought", got);
        } catch (bytes memory err) {
            // nothing was added: take the HYPE back out so it never sits idle in the LP wallet
            TroyLiquidity(w).withdraw(address(0), each);
            console.log(sym, "SKIPPED, HYPE returned to the deployer");
            console.logBytes(err);
        }
    }

    function _blob(uint256 each, uint16 dev) internal {
        PoolKey memory main = PoolKey(Currency.wrap(BLOB), Currency.wrap(KNTQ), 8388608, 200, IHooks(MONTRA_HOOK));
        PoolKey memory sister = PoolKey(Currency.wrap(BLOB), Currency.wrap(KNTQ), 3000, 60, IHooks(HERMES));
        PoolKey memory hop = PoolKey(Currency.wrap(address(0)), Currency.wrap(KNTQ), 3000, 60, IHooks(address(0)));
        (bool ok,) = W_BLOB.call{value: each}("");
        require(ok, "fund");
        try TroyLiquidityQ(W_BLOB).openSister(TroyLiquidityQ.Open({
            main: main, sister: sister, hop: hop, hermes: IHermes(HERMES), quoteIs0: false,
            minQuoteOut: 1, minTokenOut: 1, minLiquidity: 1, maxDevBps: dev, deadline: block.timestamp + 600
        })) returns (uint128 L, uint256 got) {
            console.log("BLOB added, liquidity", uint256(L));
            console.log("  coins bought", got);
        } catch (bytes memory err) {
            TroyLiquidityQ(W_BLOB).withdraw(address(0), each);
            console.log("BLOB SKIPPED, HYPE returned to the deployer");
            console.logBytes(err);
        }
    }
}
