// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;
import {Test, console} from "forge-std/Test.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {SetPoseidonCalmScript} from "../../script/SetPoseidonCalm.s.sol";

interface IPos {
    function quoteFee(PoolKey calldata key, bool sellsBase) external view returns (uint24 fee, int256 gapBps, int256 stormBps);
}

contract SetPoseidonCalmForkTest is Test, SetPoseidonCalmScript {
    function setUp() public { vm.createSelectFork("https://rpc.elysium.kinetiq.xyz"); }
    function test_calm5() public {
        PoolKey memory pk = poseidonKey();
        (uint24 b, int256 g0,) = IPos(POSEIDON).quoteFee(pk, false);
        (uint24 s0,,) = IPos(POSEIDON).quoteFee(pk, true);
        console.log("before: buy / sell fee pips", b, s0); console.logInt(g0);
        vm.startPrank(0xc975eaAD1412338AA882506C39114B82c00654eD);
        setCalm(5);
        vm.stopPrank();
        (uint24 b1, int256 g1,) = IPos(POSEIDON).quoteFee(pk, false);
        (uint24 s1,,) = IPos(POSEIDON).quoteFee(pk, true);
        console.log("after:  buy / sell fee pips", b1, s1); console.logInt(g1);
    }
}
