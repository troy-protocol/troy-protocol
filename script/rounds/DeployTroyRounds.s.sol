// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";

import {TroyRounds} from "../../src/rounds/TroyRounds.sol";
import {ITroyFeed} from "../../src/rounds/ITroyFeed.sol";

/// @notice Deploys Troy Rounds on Elysium with the five launch markets (5-minute rounds) and
///         conservative launch caps, then offers ownership to OWNER, who must call
///         acceptOwnership() (two-step). If OWNER is the deployer, ownership stays put.
///
/// Env: OWNER, TREASURY (required). Runs only on chain 99901 (Elysium). An anvil fork of
/// Elysium keeps chain id 99901, so rehearse against a local fork RPC:
///   anvil --fork-url https://rpc.elysium.kinetiq.xyz
///   forge script script/rounds/DeployTroyRounds.s.sol --rpc-url http://127.0.0.1:8545 \
///     --out out-rounds --cache-path cache-rounds
/// Not run against mainnet as part of this build.
contract DeployTroyRounds is Script {
    ITroyFeed constant FEED = ITroyFeed(0x289eCEa47D1342EF099c1E46a3501b74B488dB22);
    uint256 constant ELYSIUM = 99901;

    uint32 constant MAX_LAG = 60; // a print must land within 60 s of its boundary
    uint32 constant ENTRY_CUTOFF = 60; // entries close 60 s before lock
    uint32 constant PERIOD = 5 minutes;

    // Launch caps (HYPE ~ $65 at build time): small on purpose until an audit.
    uint96 constant MIN_STAKE = 0.05 ether; // per stake
    uint120 constant MAX_WALLET = 3 ether; // per wallet per round
    uint120 constant MAX_SIDE = 30 ether; // per side per round

    function run() external returns (TroyRounds rounds) {
        require(block.chainid == ELYSIUM, "DeployTroyRounds: wrong chain");
        address owner = vm.envAddress("OWNER");
        address treasury = vm.envAddress("TREASURY");
        require(owner != address(0) && treasury != address(0), "DeployTroyRounds: zero address");
        require(address(FEED).code.length > 0, "DeployTroyRounds: no feed");

        uint32[5] memory assets = [uint32(159), 110002, 110052, 110003, 110001];
        string[5] memory names = ["HYPE", "NVDA", "S&P500", "GOLD", "TSLA"];

        vm.startBroadcast();
        address deployer = msg.sender;
        rounds = new TroyRounds(FEED, deployer, treasury, MAX_LAG, ENTRY_CUTOFF);
        for (uint256 i; i < assets.length; ++i) {
            (,,,, uint40 at) = FEED.ticks(assets[i]);
            require(at != 0, "DeployTroyRounds: asset never printed");
            uint256 m = rounds.addMarket(assets[i], PERIOD, MIN_STAKE, MAX_WALLET, MAX_SIDE);
            console.log(names[i], "market", m);
        }
        if (owner != deployer) rounds.transferOwnership(owner);
        vm.stopBroadcast();

        console.log("TroyRounds", address(rounds));
        console.log("owner (pending accept if different from deployer)", owner);
        console.log("treasury", treasury);
    }
}
