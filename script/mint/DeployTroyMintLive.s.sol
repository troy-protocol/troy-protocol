// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";

import {TroyMintHook, IMintFeed, IMintToken, IMintVault} from "../../src/mint/TroyMintHook.sol";
import {TroyMintToken} from "../../src/mint/TroyMintToken.sol";
import {TroyMintPool, IMintPoolFeed} from "../../src/mint/TroyMintPool.sol";

/// @notice BROADCASTABLE. Deploys the Troy Mint engine on Elysium and opens ONE launch market,
///         eNVDA / USDC, priced by Troy Oracle (xyz:NVDA), backed by a TroyMintPool anyone can fund.
///         Launch caps are deliberately tiny: $100 per swap, $250 per block, ~$500 outstanding.
///         Hook address mined for its permission bits through the standard CREATE2 deployer.
/// Dry run:  forge script script/mint/DeployTroyMintLive.s.sol --out out-mint --cache-path cache-mint \
///             --fork-url https://rpc.elysium.kinetiq.xyz --sender <owner>
/// Live:     same + --rpc-url https://rpc.elysium.kinetiq.xyz --account troy-deployer --sender <owner> --broadcast
/// env (optional): TREASURY (default sender), OPEN_BPS (20), CLOSED_BPS (80)
contract DeployTroyMintLive is Script {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant TROY_ORACLE = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    uint32 constant NVDA = 110002;
    // beforeInitialize | beforeAddLiquidity | beforeSwap | beforeSwapReturnDelta
    uint160 constant FLAGS = uint160((1 << 13) | (1 << 11) | (1 << 7) | (1 << 3));

    function run() external {
        require(block.chainid == 99901 || block.chainid == 31337, "Elysium only");
        uint64 mark = IMintFeed(TROY_ORACLE).markPx(NVDA);
        require(mark != 0, "Troy Oracle NVDA tick is stale: wait for the next push");
        TroyMintHook hook = _hook(msg.sender, vm.envOr("TREASURY", msg.sender));
        (TroyMintToken env, TroyMintPool lp) = _market(hook, msg.sender, mark);
        console.log("TroyMintHook:", address(hook));
        console.log("eNVDA:       ", address(env));
        console.log("TroyMintPool:", address(lp));
        console.log("NVDA mark (1e8):", mark);
        console.log("market open now:", hook.isOpen(block.timestamp));
    }

    function _hook(address sender, address treasury) internal returns (TroyMintHook hook) {
        bytes memory args = abi.encode(PM, IMintFeed(TROY_ORACLE), sender, treasury);
        (address want, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, FLAGS, type(TroyMintHook).creationCode, args);
        vm.broadcast(sender);
        hook = new TroyMintHook{salt: salt}(PM, IMintFeed(TROY_ORACLE), sender, treasury);
        require(address(hook) == want, "hook address mismatch");
    }

    function _market(TroyMintHook hook, address sender, uint64 mark) internal returns (TroyMintToken env, TroyMintPool lp) {
        vm.startBroadcast(sender);
        env = new TroyMintToken("Elysium NVDA", "eNVDA", address(hook), sender);
        lp = new TroyMintPool(PM, address(hook), USDC, address(env), IMintPoolFeed(TROY_ORACLE), NVDA, sender, 11_000, "Troy Mint eNVDA LP", "tmLP-eNVDA");
        (address a, address b) = address(env) < USDC ? (address(env), USDC) : (USDC, address(env));
        PoolKey memory key = PoolKey(Currency.wrap(a), Currency.wrap(b), 0, 60, IHooks(address(hook)));
        // launch caps: $100 per swap, $250 per block, ~$500 of eNVDA outstanding at today's mark
        hook.register(key, IMintVault(address(lp)), IMintToken(address(env)), TroyMintHook.Params(
            NVDA, uint16(vm.envOr("OPEN_BPS", uint256(20))), uint16(vm.envOr("CLOSED_BPS", uint256(80))),
            100e6, 250e6, uint128(uint256(500e6) * 1e12 * 1e8 / uint256(mark))));
        PM.initialize(key, TickMath.getSqrtPriceAtTick(0));
        vm.stopBroadcast();
        console.log("pool id:");
        console.logBytes32(keccak256(abi.encode(key)));
    }
}
