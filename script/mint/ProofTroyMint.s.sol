// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {TroyMintHook} from "../../src/mint/TroyMintHook.sol";
import {TroyMintPool} from "../../src/mint/TroyMintPool.sol";
import {TroyMintRouter} from "../../src/mint/TroyMintRouter.sol";

/// @notice BROADCASTABLE. Public receipts for the launch market: deploys the router, funds the
///         pool, buys eNVDA with USDC (mint), sells it all back (burn) and sweeps the burn.
/// Needs the sender to hold DEPOSIT + BUY USDC. env: HOOK, TOKEN, POOL (from the deploy logs),
///      DEPOSIT (default 20 USDC), BUY (default 5 USDC).
/// Live: forge script script/mint/ProofTroyMint.s.sol --out out-mint --cache-path cache-mint \
///         --rpc-url https://rpc.elysium.kinetiq.xyz --account troy-deployer --sender <owner> --broadcast
contract ProofTroyMint is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    function run() external {
        address token = vm.envAddress("TOKEN");
        TroyMintPool lp = TroyMintPool(vm.envAddress("POOL"));
        uint256 dep = vm.envOr("DEPOSIT", uint256(20e6));
        require(IERC20(USDC).balanceOf(msg.sender) >= dep + vm.envOr("BUY", uint256(5e6)), "sender needs DEPOSIT + BUY USDC");

        vm.startBroadcast(msg.sender);
        TroyMintRouter r = new TroyMintRouter(PM);
        IERC20(USDC).approve(address(lp), dep);
        lp.deposit(dep);                                         // receipt 1: anyone funds the pool
        vm.stopBroadcast();
        (uint256 got, uint256 back) = _roundTrip(r, token);
        vm.broadcast(msg.sender);
        TroyMintHook(vm.envAddress("HOOK")).sweep(token);        // receipt 4: the sold tokens burned

        console.log("router:", address(r));
        console.log("eNVDA minted (1e18):", got);
        console.log("USDC back (1e6):", back);
        console.log("pool NAV (1e6):", uint256(lp.nav()));
    }

    function _roundTrip(TroyMintRouter r, address token) internal returns (uint256 got, uint256 back) {
        (address a, address b) = token < USDC ? (token, USDC) : (USDC, token);
        PoolKey memory key = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(vm.envAddress("HOOK")));
        bool tokenIs0 = token < USDC;
        uint256 buy = vm.envOr("BUY", uint256(5e6));
        vm.startBroadcast(msg.sender);
        IERC20(USDC).approve(address(r), buy);
        got = r.swapExactIn(key, !tokenIs0, buy, 1, msg.sender);  // receipt 2: USDC in, eNVDA minted
        IERC20(token).approve(address(r), got);
        back = r.swapExactIn(key, tokenIs0, got, 1, msg.sender);  // receipt 3: eNVDA burned, USDC out
        vm.stopBroadcast();
    }
}
