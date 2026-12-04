// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;
import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {TroyLiquidity} from "../../src/TroyLiquidity.sol";

/// Read-only measurement: what collecting fees (modify with delta 0) would pay each Walls LP wallet now.
contract WallsFeesForkTest is Test {
    address constant WALLS = 0x08B7B1F08Fd36895BE314410902dB21Fc314d978;
    address constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;
    function setUp() public { vm.createSelectFork("https://rpc.elysium.kinetiq.xyz"); }
    function _one(address w) internal {
        PoolKey memory k = PoolKey(Currency.wrap(address(0)), Currency.wrap(TROY), 3000, 60, IHooks(0x2378c8F9c005c3F46545779E6219f37A4F9220c0));
        uint256 h0 = w.balance; uint256 t0 = IERC20(TROY).balanceOf(w);
        vm.prank(WALLS);
        try TroyLiquidity(payable(w)).modify(k, -887220, 887220, 0) {
            console.log(w);
            console.log("  fees HYPE (1e18) / TROY (1e18)", w.balance - h0, IERC20(TROY).balanceOf(w) - t0);
        } catch { console.log("collect reverted for", w); }
    }
    function test_fees() public { _one(0x542AA3d826fBc90E85Fa2536695760b92c602d5b); _one(0x559E7Efe2BD71865cE3591cC333f2E12736a2c0a); }
}
