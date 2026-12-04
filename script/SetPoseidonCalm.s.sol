// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {FundPoseidonScript, IPoseidonCfg} from "./FundPoseidon.s.sol";

/// @notice Changes only the calm threshold of the wNVDAx/USDC Poseidon pool (owner call).
///         Gaps above max(base fee, calm) pay the capture fee; with the base fee at 5 bps, a calm of
///         5 bps means every gap wider than the base fee pays half its excess to the pool.
/// env: CALM_BPS (default 5)
contract SetPoseidonCalmScript is FundPoseidonScript {
    using PoolIdLibrary for PoolKey;

    function run() external override {
        uint16 calm = uint16(vm.envOr("CALM_BPS", uint256(5)));
        vm.startBroadcast();
        setCalm(calm);
        vm.stopBroadcast();
    }

    function setCalm(uint16 calm) public {
        PoolKey memory pk = poseidonKey();
        (bool ok, bytes memory raw) = POSEIDON.staticcall(abi.encodeWithSignature("configs(bytes32)", PoolId.unwrap(pk.toId())));
        require(ok, "configs");
        IPoseidonCfg.Config memory c = abi.decode(raw, (IPoseidonCfg.Config));
        require(c.maxFee > 0 && calm <= 500, "config");
        console.log("calm bps before / after", c.calmBps, calm);
        c.calmBps = calm;
        IPoseidonCfg(POSEIDON).setConfig(pk, c);
    }
}
