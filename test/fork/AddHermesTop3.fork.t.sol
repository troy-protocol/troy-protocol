// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;
import {Test, console} from "forge-std/Test.sol";
import {AddHermesTop3Script} from "../../script/AddHermesTop3.s.sol";

/// Runs the top-3 Hermes add from the real deployer on a copy of live Elysium.
contract AddHermesTop3ForkTest is Test, AddHermesTop3Script {
    address constant DEPLOYER = 0xc975eaAD1412338AA882506C39114B82c00654eD;
    function setUp() public { vm.createSelectFork("https://rpc.elysium.kinetiq.xyz"); }
    function test_top3() public {
        uint256 b0 = DEPLOYER.balance;
        vm.startPrank(DEPLOYER, DEPLOYER);
        execute(2.3 ether, 600);
        vm.stopPrank();
        console.log("deployer HYPE before / after", b0, DEPLOYER.balance);
    }
}
