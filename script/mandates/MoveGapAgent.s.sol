// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {console} from "forge-std/Script.sol";
import {MandateFactory} from "../../src/mandates/MandateFactory.sol";
import {MandateAccount} from "../../src/mandates/MandateAccount.sol";
import {CreateGapAgent} from "./CreateGapAgent.s.sol";

/// @notice Moves the gap agent onto the OFFICIAL Troy Mandates factory (0x6f04…5E46, the one the site
///         and the Agent Lane recognise). The 2026-12-04 account was created by a second factory by
///         mistake. Owner = the deployer throughout.
///         1. Old account: revoke the agent, withdraw everything (HYPE + dust coins) to the deployer.
///         2. Official factory: create a new account with the same pools and limits, daily cap $500
///            (whole-dollar rounding: ~500 dust pokes a day), funded with the same HYPE.
contract MoveGapAgent is CreateGapAgent {
    MandateFactory public constant OFFICIAL = MandateFactory(0x6f043507729D617c78235dE20Bd4812b44be5E46);
    MandateAccount constant OLD = MandateAccount(payable(0xadA3C20D89027EbA73D5fa9865Da77917e6FC4b2));

    function run() external override {
        require(block.chainid == 99901, "wrong chain");
        vm.startBroadcast();
        MandateAccount a = move();
        vm.stopBroadcast();
        console.log("New gap agent mandate:", address(a));
        console.log("official factory knows it:", OFFICIAL.isAccount(address(a)));
        console.log("HYPE in new mandate:", address(a).balance);
        console.log("HYPE left in old:", address(OLD).balance);
    }

    receive() external payable {} // only for the fork test, where the deployer runs this code

    function move() public returns (MandateAccount a) {
        OLD.revoke();
        uint256 hype = address(OLD).balance;
        address[11] memory c = coins();
        address[] memory list = new address[](12);
        for (uint256 i; i < 11; ++i) list[i] = c[i];
        list[11] = address(0);
        OLD.withdrawAll(list);
        a = configure(OFFICIAL, hype, 0, 500e6);
    }
}
