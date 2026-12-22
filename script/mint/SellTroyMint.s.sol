// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TroyMintHook} from "../../src/mint/TroyMintHook.sol";
import {TroyMintRouter} from "../../src/mint/TroyMintRouter.sol";

/// @notice Sells the sender's whole eNVDA balance back to the engine (burn) and sweeps it.
///         Reads the live balance, so it never asks for more than the wallet holds.
/// env: HOOK, TOKEN, ROUTER
contract SellTroyMint is Script {
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    function run() external {
        address hook = vm.envAddress("HOOK");
        address token = vm.envAddress("TOKEN");
        TroyMintRouter r = TroyMintRouter(vm.envAddress("ROUTER"));
        uint256 bal = IERC20(token).balanceOf(msg.sender);
        require(bal > 0, "no eNVDA to sell");
        (address a, address b) = token < USDC ? (token, USDC) : (USDC, token);
        PoolKey memory key = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(hook));
        vm.startBroadcast(msg.sender);
        if (IERC20(token).allowance(msg.sender, address(r)) < bal) IERC20(token).approve(address(r), bal);
        uint256 back = r.swapExactIn(key, token < USDC, bal, 1, msg.sender); // eNVDA burned, USDC out
        TroyMintHook(hook).sweep(token);
        vm.stopBroadcast();
        console.log("sold eNVDA (1e18):", bal);
        console.log("USDC back (1e6):", back);
    }
}
