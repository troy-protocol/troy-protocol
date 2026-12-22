// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";

import {TroyMintHook, IMintFeed} from "../../src/mint/TroyMintHook.sol";
import {MintPoolTerms} from "../../src/mint/TroyMintPool.sol";

/// @notice BROADCASTABLE. Deploys the Troy Mint engine on Elysium and opens ONE launch market,
///         eNVDA / USDC, priced by Troy Oracle (xyz:NVDA), backed by a TroyMintPool anyone can fund.
///         Four transactions from the owner:
///           1. the hook, at an address mined for its permission bits through the standard
///              CREATE2 deployer. Its constructor deploys the factory that builds every market.
///           2. USDC goes on the quote list.
///           3. xyz:NVDA goes on the asset list.
///           4. createPoolMarket: the hook deploys eNVDA and its pool, records the market and
///              initialises the v4 pool.
///         Nobody but the owner can create a market afterwards until the owner lists them
///         (hook.setCreator).
///         Launch caps are deliberately tiny: $100 per buy, $250 of buys per block, ~$500
///         outstanding. The pool mints only against its float (110% coverage), so the market
///         quotes sells from the start and buys once somebody has funded the pool.
/// Dry run:  forge script script/mint/DeployTroyMintLive.s.sol --out out-mint --cache-path cache-mint \
///             --fork-url https://rpc.elysium.kinetiq.xyz --sender <owner>
/// Live:     same + --rpc-url https://rpc.elysium.kinetiq.xyz --account troy-deployer --sender <owner> --broadcast
/// Hook only (no market, no oracle needed): HOOK_ONLY=true + the same command.
/// env (optional): TREASURY (default sender), OPEN_BPS (20), CLOSED_BPS (80),
///                 LP_DELAY (seconds between a pool request and its claim, default 900),
///                 LP_FEE_BPS (pool fee on deposits and on withdrawals, default 20),
///                 LP_COVERAGE_BPS (float kept against what holders are owed, default 11000)
contract DeployTroyMintLive is Script {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant TROY_ORACLE = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    uint32 constant NVDA = 110002;
    // beforeInitialize | beforeAddLiquidity | beforeSwap | beforeSwapReturnDelta
    uint160 constant FLAGS = uint160((1 << 13) | (1 << 11) | (1 << 7) | (1 << 3));
    uint160 constant FLAG_MASK = (1 << 14) - 1;

    function run() external returns (TroyMintHook hook, address token, address pool, PoolKey memory key) {
        require(block.chainid == 99901 || block.chainid == 31337, "Elysium only");
        if (vm.envOr("HOOK_ONLY", false)) {        // deploy the hook (and its factory) only: no market, nothing tradable
            hook = _hook(msg.sender, vm.envOr("TREASURY", msg.sender));
            console.log("TroyMintHook:   ", address(hook));
            console.log("TroyMintFactory:", address(hook.factory()));
            console.log("no market created: nothing can be minted until the owner allows a quote/asset and creates one");
            return (hook, token, pool, key);
        }
        uint64 mark = IMintFeed(TROY_ORACLE).markPx(NVDA);
        require(mark != 0, "Troy Oracle has no NVDA mark right now: wait for the next push");
        hook = _hook(msg.sender, vm.envOr("TREASURY", msg.sender));
        (key, token, pool) = _market(hook, msg.sender, mark);
        console.log("TroyMintHook:   ", address(hook));
        console.log("TroyMintFactory:", address(hook.factory()));
        console.log("eNVDA:          ", token);
        console.log("TroyMintPool:   ", pool);
        console.log("NVDA mark (1e8):", mark);
        console.log("market open now:", hook.isOpen(block.timestamp));
        console.log("pool id:");
        console.logBytes32(keccak256(abi.encode(key)));
    }

    function _hook(address sender, address treasury) internal returns (TroyMintHook hook) {
        bytes32 initHash =
            keccak256(abi.encodePacked(type(TroyMintHook).creationCode, abi.encode(PM, IMintFeed(TROY_ORACLE), sender, treasury)));
        (address want, bytes32 salt) = _mine(initHash);
        vm.broadcast(sender);
        hook = new TroyMintHook{salt: salt}(PM, IMintFeed(TROY_ORACLE), sender, treasury);
        require(address(hook) == want, "hook address mismatch");
        require(address(hook.poolManager()) == address(PM) && address(hook.feed()) == TROY_ORACLE, "hook wiring");
        require(hook.factory().hook() == address(hook), "factory wiring");
    }

    /// @dev First salt whose CREATE2 address carries exactly the hook's permission bits.
    function _mine(bytes32 initHash) internal view returns (address a, bytes32 salt) {
        for (uint256 s; s < 1_000_000; s++) {
            a = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xFF), CREATE2_DEPLOYER, s, initHash)))));
            if (uint160(a) & FLAG_MASK == FLAGS && a.code.length == 0) return (a, bytes32(s));
        }
        revert("no salt found");
    }

    function _market(TroyMintHook hook, address sender, uint64 mark) internal returns (PoolKey memory key, address token, address pool) {
        // launch caps: $100 per buy, $250 of buys per block, ~$500 of eNVDA outstanding at today's mark
        TroyMintHook.Listing memory l = TroyMintHook.Listing({
            name: "Elysium NVDA",
            symbol: "eNVDA",
            asset: NVDA,
            quote: USDC,
            openBps: uint16(vm.envOr("OPEN_BPS", uint256(20))),
            closedBps: uint16(vm.envOr("CLOSED_BPS", uint256(80))),
            maxSwapQuote: 100e6,
            maxBlockQuote: 250e6,
            maxSupply: uint128(uint256(500e6) * 1e12 * 1e8 / uint256(mark))
        });
        MintPoolTerms memory t = MintPoolTerms(
            uint16(vm.envOr("LP_COVERAGE_BPS", uint256(11_000))),
            uint32(vm.envOr("LP_DELAY", uint256(15 minutes))),
            uint16(vm.envOr("LP_FEE_BPS", uint256(20)))
        );
        vm.startBroadcast(sender);
        hook.setQuote(USDC, true);
        hook.setAsset(NVDA, true);
        (key, token, pool) = hook.createPoolMarket(l, t);
        vm.stopBroadcast();
        require(hook.vaultOf(token) == pool && hook.issuerOf(pool) == sender, "market wiring");
    }
}
