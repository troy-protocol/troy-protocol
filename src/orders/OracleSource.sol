// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IPriceSource} from "./IPriceSource.sol";

/// @notice The two reads this adapter needs from Troy Oracle (PoseidonFeed).
interface ITroyFeed {
    /// @notice Hyperliquid oracle price, 1e8 USD. 0 = missing or older than the feed's maxAge.
    function oraclePx(uint32 asset) external view returns (uint64);
    /// @notice The asset's last pushed tick; `at` is the block timestamp of the push (0 = never).
    /// @dev Audit H-3: the feed deployed on Elysium (0x289e...dB22) has this getter but no
    ///      `updatedAt(uint32)`; reading `updatedAt` reverted every oracle-priced order there.
    function ticks(uint32 asset)
        external
        view
        returns (uint64 mark, uint64 oracle, uint64 bidSz, uint64 askSz, uint40 at);
}

/// @title OracleSource (Troy Orders)
/// @notice Prices a pool from the Hyperliquid oracle prices Troy Oracle pushes onchain, never
///         from the pool itself: a wick in a thin Elysium pool cannot trigger an order that
///         uses this source. For majors and stocks that trade on Hyperliquid.
/// @dev `params` packs one leg per pool currency:
///        bits   0..7   kind0   (1 = Troy Oracle asset, 2 = stable at $1.00)
///        bits   8..39  asset0  (Hyperliquid asset id, for kind 1)
///        bits  40..47  kind1
///        bits  48..79  asset1
///      Use `encode`. A stable leg is the order owner's own assumption that the token holds
///      its peg; it reads as fresh at every block. Price = px0 / px1, decimals-adjusted 1e18.
contract OracleSource is IPriceSource {
    uint8 public constant LEG_FEED = 1;
    uint8 public constant LEG_STABLE = 2;

    ITroyFeed public immutable feed;

    error BadParams();
    error NoPrice(uint32 asset);

    constructor(ITroyFeed feed_) {
        if (address(feed_) == address(0)) revert BadParams();
        feed = feed_;
    }

    /// @notice Pack the two legs into `params`.
    function encode(uint8 kind0, uint32 asset0, uint8 kind1, uint32 asset1) external pure returns (bytes32) {
        return bytes32(uint256(kind0) | (uint256(asset0) << 8) | (uint256(kind1) << 40) | (uint256(asset1) << 48));
    }

    /// @inheritdoc IPriceSource
    function price(PoolKey calldata, bytes32 params) external view returns (uint256 priceX18, uint256 updatedAt) {
        uint256 p = uint256(params);
        if (p >> 80 != 0) revert BadParams();
        (uint256 px0, uint256 t0) = _leg(uint8(p), uint32(p >> 8));
        (uint256 px1, uint256 t1) = _leg(uint8(p >> 40), uint32(p >> 48));
        priceX18 = Math.mulDiv(px0, 1e18, px1);
        if (priceX18 == 0) revert BadParams();
        updatedAt = t0 < t1 ? t0 : t1;
    }

    function _leg(uint8 kind, uint32 asset) internal view returns (uint256 px, uint256 at) {
        if (kind == LEG_STABLE) {
            if (asset != 0) revert BadParams();
            return (1e8, block.timestamp);
        }
        if (kind != LEG_FEED) revert BadParams();
        px = feed.oraclePx(asset);
        if (px == 0) revert NoPrice(asset);
        (,,,, at) = feed.ticks(asset);
    }
}
