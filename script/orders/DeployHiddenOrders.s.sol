// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";

import {TroyHiddenOrders} from "../../src/orders/TroyHiddenOrders.sol";
import {TroyOrders} from "../../src/orders/TroyOrders.sol";
import {IPriceSource} from "../../src/orders/IPriceSource.sol";
import {OracleSource} from "../../src/orders/OracleSource.sol";
import {PoolTwapSource} from "../../src/orders/PoolTwapSource.sol";

/// @notice BROADCASTABLE. Deploys Troy Hidden Orders on Elysium (chain 99901), next to the live
///         Troy Orders, reusing its two deployed price adapters (no new adapters):
///         1. TroyHiddenOrders (owner = deployer, fee 10 bps, fee recipient = the Troy burn/treasury
///            wallet 0xb6FD...46D9, the same as TroyOrders);
///         2. allowlists the deployed OracleSource 0xc8b9...bd1e and PoolTwapSource 0x21cb...c554
///            (checked: same feed / PriceHistory / window / gap as TroyOrders uses, and allowlisted there);
///         3. sets the keeper (the gap-keeper / mandate-agent wallet, same as TroyOrders);
///         4. guarded launch (GUARDED, default on): the same per-order caps as TroyOrders;
///         5. KEEPER_ENC_KEY (optional, hex bytes): the keeper's X25519 public key, from
///            `node scripts/hidden-orders/hidden.mjs keygen`. Without it the app cannot encrypt
///            orders yet; set it later with setKeeperEncryptionKey.
/// Dry run:  forge script script/orders/DeployHiddenOrders.s.sol --out out-hidden --cache-path cache-hidden \
///             --rpc-url "$ELYSIUM_RPC_URL" --sender 0xc975eaAD1412338AA882506C39114B82c00654eD
/// Live:     same + --account troy-deployer --broadcast --slow
/// env (optional): GUARDED (true), CAP_HYPE (25 ether), CAP_USDC (1500e6), CAP_TROY (4_000_000 ether), KEEPER_ENC_KEY
contract DeployHiddenOrders is Script {
    IPoolManager public constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address public constant TROY_ORACLE = 0x289eCEa47D1342EF099c1E46a3501b74B488dB22; // PoseidonFeed
    address public constant HISTORY = 0x48De455540928f19e152cC15136Da9B1F666BD63; // live PriceHistory
    address public constant DEPLOYER = 0xc975eaAD1412338AA882506C39114B82c00654eD;
    address public constant FEE_RECIPIENT = 0xb6FDded98A8315c02f58918e29c4F39972C546D9;
    address public constant KEEPER = 0x339066429e076CD40E4e59fD1A2624181f65c37D;
    address public constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address public constant TROY = 0x597E37295E8Ee74d55969def5007dD5Afb3A6b2a;

    /// @dev Live Troy Orders and its adapters (deployed by DeployTroyOrders).
    TroyOrders public constant TROY_ORDERS = TroyOrders(0x0B706909fdF3D31c99aaEF0A203Ca8dCbd186C9c);
    OracleSource public constant ORACLE_SOURCE = OracleSource(0xc8b978582eCdECcf85D2BC7B8D1EAC81cb31bD1E);
    PoolTwapSource public constant TWAP_SOURCE = PoolTwapSource(0x21CB9471c75d4dbf4e630515e4164c6Bec7ec554);

    uint16 public constant FEE_BPS = 10;

    function run() external returns (TroyHiddenOrders h) {
        require(block.chainid == 99901, "Elysium only");
        _checkDeps();
        address deployer = vm.envOr("DEPLOYER", DEPLOYER);
        bool guarded = vm.envOr("GUARDED", true);
        bytes memory encKey = vm.envOr("KEEPER_ENC_KEY", bytes(""));

        vm.startBroadcast(deployer);
        h = deploy(deployer, guarded, encKey);
        vm.stopBroadcast();

        _check(h, deployer, guarded, encKey);
        _log(h, guarded);
    }

    /// @dev The adapters are reused, so make sure they are the ones Troy Orders runs on.
    function _checkDeps() internal view {
        require(address(PM).code.length > 0, "no PoolManager");
        require(address(ORACLE_SOURCE).code.length > 0 && address(TWAP_SOURCE).code.length > 0, "adapters not deployed");
        require(address(ORACLE_SOURCE.feed()) == TROY_ORACLE, "OracleSource feed");
        require(address(TWAP_SOURCE.history()) == HISTORY, "PoolTwapSource history");
        require(TWAP_SOURCE.window() == 600 && TWAP_SOURCE.maxGap() == 60, "PoolTwapSource window/gap");
        require(TWAP_SOURCE.MAX_TICK_MOVE() == 500, "PoolTwapSource cap");
        require(address(TROY_ORDERS).code.length > 0, "TroyOrders not deployed");
        require(
            TROY_ORDERS.isSource(IPriceSource(address(ORACLE_SOURCE))) && TROY_ORDERS.isSource(IPriceSource(address(TWAP_SOURCE))),
            "adapters not allowlisted on TroyOrders"
        );
    }

    /// @dev Every call here is sent by `deployer` when run inside a broadcast.
    function deploy(address deployer, bool guarded, bytes memory encKey) internal returns (TroyHiddenOrders h) {
        h = new TroyHiddenOrders(PM, deployer, FEE_RECIPIENT);
        if (h.feeBps() != FEE_BPS) h.setFeeBps(FEE_BPS);
        h.setSource(IPriceSource(address(ORACLE_SOURCE)), true);
        h.setSource(IPriceSource(address(TWAP_SOURCE)), true);
        h.setKeeper(KEEPER, true);
        if (guarded) {
            h.setMaxOrderIn(address(0), vm.envOr("CAP_HYPE", uint256(25 ether)));
            h.setMaxOrderIn(USDC, vm.envOr("CAP_USDC", uint256(1500e6)));
            h.setMaxOrderIn(TROY, vm.envOr("CAP_TROY", uint256(4_000_000 ether)));
        }
        if (encKey.length != 0) h.setKeeperEncryptionKey(encKey);
    }

    function _check(TroyHiddenOrders h, address deployer, bool guarded, bytes memory encKey) internal view {
        require(h.owner() == deployer, "owner");
        require(address(h.pm()) == address(PM), "pm");
        require(h.feeBps() == FEE_BPS && h.feeRecipient() == FEE_RECIPIENT, "fee");
        require(h.isKeeper(KEEPER), "keeper");
        require(h.isSource(IPriceSource(address(ORACLE_SOURCE))) && h.isSource(IPriceSource(address(TWAP_SOURCE))), "sources");
        require(!guarded || h.maxOrderIn(address(0)) > 0, "caps");
        require(keccak256(h.keeperEncryptionKey()) == keccak256(encKey), "enc key");
    }

    function _log(TroyHiddenOrders h, bool guarded) internal view {
        console.log("TroyHiddenOrders:", address(h));
        console.log("sources (reused):", address(ORACLE_SOURCE), address(TWAP_SOURCE));
        console.log("owner / keeper:  ", h.owner(), KEEPER);
        console.log("fee bps / recipient:", h.feeBps(), h.feeRecipient());
        if (guarded) {
            console.log("caps HYPE / USDC / TROY (raw):");
            console.log("  ", h.maxOrderIn(address(0)), h.maxOrderIn(USDC), h.maxOrderIn(TROY));
        }
        if (h.keeperEncryptionKey().length == 0) {
            console.log("WARNING: no keeper encryption key yet; run setKeeperEncryptionKey before the app goes live");
        } else {
            console.logBytes(h.keeperEncryptionKey());
        }
    }
}
