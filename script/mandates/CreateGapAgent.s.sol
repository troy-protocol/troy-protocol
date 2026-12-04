// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {MandateFactory} from "../../src/mandates/MandateFactory.sol";
import {MandateAccount} from "../../src/mandates/MandateAccount.sol";
import {IMandateOracle} from "../../src/mandates/IMandate.sol";

/// @notice The first live Troy Mandate: the Hermes gap agent.
///         1. Deploys the MandateFactory (protocol fee 0; the deployer is protocol owner).
///         2. Creates a mandate account OWNED BY THE DEPLOYER. Only the owner can withdraw, any time.
///         3. Lets the gap keeper wallet trade it, only in the 11 official HYPE-quoted Hermes pools,
///            max $1 a trade, $20 a day, 90 days. The keeper can never withdraw.
///         4. Funds it with MANDATE_HYPE and tops the keeper's gas up with GAS_HYPE.
/// env (optional): MANDATE_HYPE (default 1.7 ether), GAS_HYPE (default 0.3 ether)
contract CreateGapAgent is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant FEED = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22;
    address constant HERMES = 0x2378c8F9c005c3F46545779E6219f37A4F9220c0;
    address payable constant KEEPER = payable(0x339066429e076CD40E4e59fD1A2624181f65c37D);
    uint32 constant HYPE_ASSET = 159;

    function coins() public pure returns (address[11] memory c) {
        c = [
            0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a, // TROY
            0xe2B8bCB648a842127eFE2a5A773b2628c11f0A2B, // TOKOS
            0x5eBd8EfB0ff0387702365Ec0BACcDA20621F54eb, // YTR
            0x892723Bf41F2E1af70ADb1fF19036810888473a3, // PANTHEON
            0x6d1523348ad84210eE51d08676618fF5DD2B2819, // UNSEEN
            0xd12609Ddb1CD18280C7C14fB2CB5091CFEa37f2D, // LiquidV
            0xC6333959D096f151dee397AC56c9259a1127B870, // TAIL
            0x0f79931689Af199e7CF868ed1107bBA2C83c68f7, // VOLTA
            0xd662D66eC991A3eae4EcBdA34327264c53d4cF38, // CHAMELEON
            0x32193Afd14c53f12c45A4c04ECA9F7Ba98e3ec71, // EACCAT
            0xbb5629257e6A28Fe3dbd8f9eB032129FE238d7b6 // LONGCAT
        ];
    }

    function run() external virtual {
        require(block.chainid == 99901, "wrong chain");
        uint256 fund = vm.envOr("MANDATE_HYPE", uint256(1.7 ether));
        uint256 gas = vm.envOr("GAS_HYPE", uint256(0.3 ether));
        vm.startBroadcast();
        (MandateFactory f, MandateAccount a) = execute(msg.sender, fund, gas);
        vm.stopBroadcast();
        console.log("MandateFactory:", address(f));
        console.log("Gap agent mandate:", address(a));
        console.log("owner:", a.owner());
        console.log("agent:", a.agent());
        console.log("HYPE in mandate:", address(a).balance);
    }

    function execute(address owner, uint256 fund, uint256 gas) public returns (MandateFactory f, MandateAccount a) {
        f = new MandateFactory(PM, IMandateOracle(FEED), owner);
        a = configure(f, fund, gas, 20e6);
    }

    /// @dev Creates and configures one gap-agent account on `f`, funded with `fund`.
    function configure(MandateFactory f, uint256 fund, uint256 gas, uint64 daily) public returns (MandateAccount a) {
        a = f.create();
        a.setToken(address(0), true, MandateAccount.PriceKind.Feed, HYPE_ASSET);
        address[11] memory c = coins();
        for (uint256 i; i < c.length; ++i) {
            a.setToken(c[i], true, MandateAccount.PriceKind.None, 0);
            a.setPool(PoolKey(Currency.wrap(address(0)), Currency.wrap(c[i]), 3000, 60, IHooks(HERMES)), true, true, 1e6);
        }
        a.setLimits(
            MandateAccount.Limits({
                maxTradeUsd: 1e6, // $1 a trade
                maxDailyUsd: daily, // counted in whole dollars, rounded up: each dust poke counts as $1
                maxSlippageBps: 100,
                maxDrawdownBps: 0, // coins bought with dust have no oracle price; the caps do the work
                cooldown: 0,
                expiry: uint40(block.timestamp + 90 days)
            })
        );
        a.deposit{value: fund}(address(0), fund);
        a.setAgent(KEEPER);
        if (gas > 0) {
            (bool ok,) = KEEPER.call{value: gas}("");
            require(ok, "gas");
        }
    }
}
