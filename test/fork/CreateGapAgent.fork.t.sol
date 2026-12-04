// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {MandateFactory} from "../../src/mandates/MandateFactory.sol";
import {MandateAccount} from "../../src/mandates/MandateAccount.sol";
import {CreateGapAgent} from "../../script/mandates/CreateGapAgent.s.sol";

/// Run: forge test --match-path test/fork/CreateGapAgent.fork.t.sol --fork-url https://rpc.elysium.kinetiq.xyz -vv
contract CreateGapAgentFork is Test {
    receive() external payable {}
    address constant HERMES = 0x2378c8F9c005c3F46545779E6219f37A4F9220c0;
    address constant KEEPER = 0x339066429e076CD40E4e59fD1A2624181f65c37D;

    function test_agentPokesInsideItsMandate() public {
        CreateGapAgent s = new CreateGapAgent();
        // in a broadcast every call inside execute() comes from the deployer; here that is this test
        address owner = address(this);
        vm.deal(owner, 3 ether);
        uint256 keeperGas0 = KEEPER.balance;

        // the script runs as the owner (the deployer on mainnet)
        (bool ok, bytes memory ret) = address(s).delegatecall(
            abi.encodeCall(CreateGapAgent.execute, (owner, 1.7 ether, 0.3 ether))
        );
        require(ok, "execute");
        (, MandateAccount a) = abi.decode(ret, (MandateFactory, MandateAccount));

        assertEq(a.owner(), owner);
        assertEq(a.agent(), KEEPER);
        assertEq(address(a).balance, 1.7 ether);
        assertEq(KEEPER.balance, keeperGas0 + 0.3 ether);

        // the agent pokes every allowed pool with dust, exactly like the engine will
        address[11] memory c = s.coins();
        uint256 done;
        for (uint256 i; i < c.length; ++i) {
            PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(c[i]), 3000, 60, IHooks(HERMES));
            vm.prank(KEEPER, KEEPER);
            try a.swap(k, true, 1e12, 0, block.timestamp + 300) returns (uint256 out) {
                if (out > 0) ++done;
            } catch (bytes memory err) {
                console.log("poke failed, coin index", i);
                console.logBytes(err);
            }
        }
        console.log("pokes that went through:", done);
        assertGt(done, 8);

        // the agent cannot withdraw, cannot trade too big, cannot use another pool
        vm.startPrank(KEEPER, KEEPER);
        vm.expectRevert();
        a.withdraw(address(0), 1 ether);
        PoolKey memory k0 = PoolKey(Currency.wrap(address(0)), Currency.wrap(c[0]), 3000, 60, IHooks(HERMES));
        vm.expectRevert(MandateAccount.TradeTooBig.selector);
        a.swap(k0, true, 0.5 ether, 0, block.timestamp + 300);
        PoolKey memory other = PoolKey(Currency.wrap(address(0)), Currency.wrap(c[0]), 3000, 60, IHooks(address(0)));
        vm.expectRevert();
        a.swap(other, true, 1e12, 0, block.timestamp + 300);
        vm.stopPrank();

        // the owner withdraws everything any time
        uint256 before = owner.balance;
        vm.prank(owner);
        a.withdraw(address(0), address(a).balance);
        assertGt(owner.balance, before + 1.69 ether);
    }
}
