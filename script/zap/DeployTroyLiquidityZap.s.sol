// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

import {TroyLiquidityZap} from "../../src/TroyLiquidityZ.sol";

/// @notice BROADCASTABLE. Deploys the one-signature TROY main pool zap (TroyLiquidityZap) on Elysium.
///         The factory has no owner and no admin functions; the pool key is fixed at deployment.
/// Dry run:  forge script script/zap/DeployTroyLiquidityZap.s.sol --out out-zap --cache-path cache-zap \
///             --fork-url https://rpc.elysium.kinetiq.xyz --sender 0xc975eaAD1412338AA882506C39114B82c00654eD
/// Live:     forge script script/zap/DeployTroyLiquidityZap.s.sol --out out-zap --cache-path cache-zap \
///             --rpc-url https://rpc.elysium.kinetiq.xyz --account troy-deployer \
///             --sender 0xc975eaAD1412338AA882506C39114B82c00654eD --broadcast
contract DeployTroyLiquidityZap is Script {
    using StateLibrary for IPoolManager;

    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;
    bytes32 constant POOL_ID = 0x24063109d94aeb152bf89c14a6f5a2e98a4a8b7e3270f6fc012692f77065169f;

    function run() external returns (TroyLiquidityZap zapper) {
        require(block.chainid == 99901, "Elysium only");
        PoolKey memory key = PoolKey(Currency.wrap(address(0)), Currency.wrap(TROY), 8388608, 200, IHooks(MONTRA_HOOK));
        require(PoolId.unwrap(key.toId()) == POOL_ID, "key is not the TROY main pool");
        (uint160 sp,,,) = PM.getSlot0(key.toId());
        require(sp != 0, "TROY main pool not initialised");

        vm.startBroadcast();
        zapper = new TroyLiquidityZap(PM, key);
        vm.stopBroadcast();

        console.log("TroyLiquidityZap:", address(zapper));
    }
}
