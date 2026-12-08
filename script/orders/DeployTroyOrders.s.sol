// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";

import {TroyOrders} from "../../src/orders/TroyOrders.sol";
import {OracleSource, ITroyFeed} from "../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../src/orders/PoolTwapSource.sol";
import {PriceHistory} from "../../src/oracle/PriceHistory.sol";

/// @notice BROADCASTABLE. Deploys Troy Orders on Elysium (chain 99901):
///         1. TroyOrders (owner = deployer, fee 10 bps, fee recipient = the Troy burn/treasury wallet
///            that Hermes v2 pays, 0xb6FD...46D9);
///         2. OracleSource on Troy Oracle (PoseidonFeed 0x289e...dB22). One adapter serves every
///            Troy Oracle asset: the asset ids live in each order's `sourceParams`;
///         3. PoolTwapSource on the LIVE PriceHistory 0x48de...bd63 (no new PriceHistory: the live
///            one is byte-identical to src/oracle/PriceHistory.sol, ownerless, and pool feeds on it
///            are permissionless), 10-minute window, 60 s max gap;
///         4. allowlists both sources, sets the keeper (the gap-keeper / mandate-agent wallet);
///         5. guarded launch (GUARDED, default on): per-order input caps for HYPE, USDC and TROY.
///         Pool TWAP feeds are created by script/orders/CreateOrderFeeds.s.sol.
/// Dry run:  forge script script/orders/DeployTroyOrders.s.sol --out out-orders --cache-path cache-orders \
///             --rpc-url $ELYSIUM_RPC_URL --sender 0xc975eaAD1412338AA882506C39114B82c00654eD
/// Live:     same + --account troy-deployer --broadcast --slow
/// env (optional): GUARDED (true), CAP_HYPE (25 ether), CAP_USDC (1500e6), CAP_TROY (4_000_000 ether)
contract DeployTroyOrders is Script {
    IPoolManager public constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address public constant TROY_ORACLE = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22; // PoseidonFeed
    address public constant HISTORY = 0x48De455540928f19e152cC15136Da9B1F666BD63; // live PriceHistory
    address public constant DEPLOYER = 0xc975eaAD1412338AA882506C39114B82c00654eD;
    /// @dev Hermes v2 `treasury()` (0x2378...20c0), labelled "burn" in the app and ledger.
    address public constant FEE_RECIPIENT = 0xb6FDded98A8315c02f58918e29c4F39972C546D9;
    /// @dev Gap keeper and agent of the live gap-agent mandate (script/mandates/CreateGapAgent.s.sol).
    address public constant KEEPER = 0x339066429e076CD40E4e59fD1A2624181f65c37D;
    address public constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address public constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;

    uint16 public constant FEE_BPS = 10;
    uint32 public constant TWAP_WINDOW = 600;
    uint32 public constant TWAP_MAX_GAP = 60;

    struct Deployed {
        TroyOrders orders;
        OracleSource oracle;
        PoolTwapSource twap;
    }

    function assets() public pure returns (uint32[5] memory ids, string[5] memory names) {
        ids = [uint32(159), 110002, 110052, 110003, 110001];
        names = ["HYPE", "xyz:NVDA", "xyz:SP500", "xyz:GOLD", "xyz:TSLA"];
    }

    function run() external returns (Deployed memory d) {
        require(block.chainid == 99901, "Elysium only");
        require(address(PM).code.length > 0 && TROY_ORACLE.code.length > 0 && HISTORY.code.length > 0, "missing dep");
        require(address(PriceHistory(HISTORY).poolManager()) == address(PM), "PriceHistory on another PoolManager");
        address deployer = vm.envOr("DEPLOYER", DEPLOYER);
        bool guarded = vm.envOr("GUARDED", true);

        vm.startBroadcast(deployer);
        d = deploy(deployer, guarded);
        vm.stopBroadcast();

        _check(d, deployer, guarded);
        _log(d, guarded);
    }

    /// @dev Every call here is sent by `deployer` when run inside a broadcast.
    function deploy(address deployer, bool guarded) internal returns (Deployed memory d) {
        d.orders = new TroyOrders(PM, deployer, FEE_RECIPIENT);
        d.oracle = new OracleSource(ITroyFeed(TROY_ORACLE));
        d.twap = new PoolTwapSource(PriceHistory(HISTORY), TWAP_WINDOW, TWAP_MAX_GAP);
        // DEFAULT_FEE_BPS is already 10; set it only if that ever changes
        if (d.orders.feeBps() != FEE_BPS) d.orders.setFeeBps(FEE_BPS);
        d.orders.setSource(d.oracle, true);
        d.orders.setSource(d.twap, true);
        d.orders.setKeeper(KEEPER, true);
        if (guarded) {
            d.orders.setMaxOrderIn(address(0), vm.envOr("CAP_HYPE", uint256(25 ether)));
            d.orders.setMaxOrderIn(USDC, vm.envOr("CAP_USDC", uint256(1500e6)));
            d.orders.setMaxOrderIn(TROY, vm.envOr("CAP_TROY", uint256(4_000_000 ether)));
        }
    }

    function _check(Deployed memory d, address deployer, bool guarded) internal view {
        require(d.orders.owner() == deployer, "owner");
        require(address(d.orders.pm()) == address(PM), "pm");
        require(d.orders.feeBps() == FEE_BPS && d.orders.feeRecipient() == FEE_RECIPIENT, "fee");
        require(d.orders.isKeeper(KEEPER) && d.orders.isSource(d.oracle) && d.orders.isSource(d.twap), "roles");
        require(!guarded || d.orders.maxOrderIn(address(0)) > 0, "caps");
    }

    function _log(Deployed memory d, bool guarded) internal view {
        console.log("TroyOrders:     ", address(d.orders));
        console.log("OracleSource:   ", address(d.oracle));
        console.log("PoolTwapSource: ", address(d.twap));
        console.log("  window / maxGap s:", TWAP_WINDOW, TWAP_MAX_GAP);
        console.log("owner / keeper: ", d.orders.owner(), KEEPER);
        console.log("fee bps / recipient:", d.orders.feeBps(), d.orders.feeRecipient());
        if (guarded) {
            console.log("caps HYPE / USDC / TROY (raw):");
            console.log("  ", d.orders.maxOrderIn(address(0)), d.orders.maxOrderIn(USDC), d.orders.maxOrderIn(TROY));
        }
        // sourceParams for "<asset> priced in a $1 stable" (pools of the asset token vs USDC, asset = currency0)
        (uint32[5] memory ids, string[5] memory names) = assets();
        for (uint256 i; i < 5; i++) {
            console.log(names[i], ids[i], "oraclePx 1e8:", ITroyFeed(TROY_ORACLE).oraclePx(ids[i]));
            console.logBytes32(d.oracle.encode(1, ids[i], 2, 0));
        }
    }
}
