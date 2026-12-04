// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {MandateAccount} from "../../src/mandates/MandateAccount.sol";
import {MoveGapAgent} from "../../script/mandates/MoveGapAgent.s.sol";

/// Run: forge test --match-path test/fork/MoveGapAgent.fork.t.sol --fork-url https://rpc.elysium.kinetiq.xyz -vv
contract MoveGapAgentFork is Test {
    address constant DEPLOYER = 0xc975eaAD1412338AA882506C39114B82c00654eD;
    address constant KEEPER = 0x339066429e076CD40E4e59fD1A2624181f65c37D;
    address constant HERMES = 0x2378c8F9c005c3F46545779E6219f37A4F9220c0;

    function test_move() public {
        MoveGapAgent s = new MoveGapAgent();
        uint256 oldHype = address(0xadA3C20D89027EbA73D5fa9865Da77917e6FC4b2).balance;
        // the broadcast sends every call inside move() from the deployer: run it as the deployer's code
        vm.etch(DEPLOYER, address(s).code);
        vm.prank(DEPLOYER, DEPLOYER);
        MandateAccount a = MoveGapAgent(payable(DEPLOYER)).move();
        assertEq(a.owner(), DEPLOYER);
        assertEq(a.agent(), KEEPER);
        assertEq(address(a).balance, oldHype);
        assertEq(address(0xadA3C20D89027EbA73D5fa9865Da77917e6FC4b2).balance, 0);
        assertTrue(s.OFFICIAL().isAccount(address(a)));
        // 25 dust pokes in a row now fit under the cap
        PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(s.coins()[0]), 3000, 60, IHooks(HERMES));
        for (uint256 i; i < 25; ++i) { vm.prank(KEEPER, KEEPER); a.swap(k, true, 1e12, 0, block.timestamp + 300); }
        console.log("daily used ($1e6):", a.dailyUsedUsd());
    }
}
