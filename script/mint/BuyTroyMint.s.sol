// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TroyMintHook} from "../../src/mint/TroyMintHook.sol";
import {TroyMintRouter} from "../../src/mint/TroyMintRouter.sol";

/// @notice Buys eNVDA with USDC through the engine (mint), for the live hedge test.
///         minOut = 99% of the hook's own quote. env: BUY (USDC, 6 decimals, default 12.5)
contract BuyTroyMint is Script {
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant HOOK = 0xdae7d38a1793943F08A39908339D69150F6eA888;
    address constant TOKEN = 0xE4953C5802ED0A29D55cEec6Cfa0721D00C024eF;
    TroyMintRouter constant R = TroyMintRouter(0x13DcD2D2Ec5AB3f3a95362f1d4cFE61Dfa83365c);

    function run() external {
        uint256 amt = vm.envOr("BUY", uint256(12_500_000));
        PoolKey memory key = PoolKey(Currency.wrap(USDC), Currency.wrap(TOKEN), 0, 60, IHooks(HOOK));
        (uint256 q,,) = TroyMintHook(HOOK).quote(key, true, true, amt);
        vm.startBroadcast(msg.sender);
        if (IERC20(USDC).allowance(msg.sender, address(R)) < amt) IERC20(USDC).approve(address(R), amt);
        uint256 got = R.swapExactIn(key, true, amt, q * 99 / 100, msg.sender); // USDC in, eNVDA minted
        vm.stopBroadcast();
        console.log("paid USDC (1e6):", amt);
        console.log("eNVDA minted (1e18):", got);
    }
}
