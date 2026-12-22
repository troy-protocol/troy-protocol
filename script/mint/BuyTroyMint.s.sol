// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TroyMintHook} from "../../src/mint/TroyMintHook.sol";
import {TroyMintRouter} from "../../src/mint/TroyMintRouter.sol";

/// @notice Buys eNVDA with USDC through the engine (mint), for the live hedge test.
///         minOut = 99% of the hook's own quote.
/// env: HOOK, TOKEN, ROUTER (from the deploy and proof logs), BUY (USDC, 6 decimals, default 12.5)
contract BuyTroyMint is Script {
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    function run() external {
        address hook = vm.envAddress("HOOK");
        address token = vm.envAddress("TOKEN");
        TroyMintRouter R = TroyMintRouter(vm.envAddress("ROUTER"));
        uint256 amt = vm.envOr("BUY", uint256(12_500_000));
        (address a, address b) = token < USDC ? (token, USDC) : (USDC, token);
        PoolKey memory key = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(hook));
        (uint256 q,,) = TroyMintHook(hook).quote(key, true, true, amt);
        vm.startBroadcast(msg.sender);
        if (IERC20(USDC).allowance(msg.sender, address(R)) < amt) IERC20(USDC).approve(address(R), amt);
        uint256 got = R.swapExactIn(key, !(token < USDC), amt, q * 99 / 100, msg.sender); // USDC in, eNVDA minted
        vm.stopBroadcast();
        console.log("paid USDC (1e6):", amt);
        console.log("eNVDA minted (1e18):", got);
    }
}
