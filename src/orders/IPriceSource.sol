// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";

/// @title IPriceSource (Troy Orders)
/// @notice What an order triggers on. One adapter per kind of source (Troy Oracle, pool TWAP).
///         Adapters are stateless and ownerless; `params` is chosen by the order owner at
///         placement and stored in the order, so nobody can repoint an open order.
/// @dev Unit: price of one whole currency0 in whole currency1 of `key`, decimals-adjusted,
///      scaled 1e18 (the same unit as PriceHistory's pool TWAP). Example: a HYPE/USDC pool with
///      HYPE at $65 reads 65e18 whatever the token decimals are.
interface IPriceSource {
    /// @param key the pool the order swaps in
    /// @param params adapter-specific selector (feed ids, asset ids), stored in the order
    /// @return priceX18 currency1 per currency0, decimals-adjusted, 1e18. Never 0 (reverts instead).
    /// @return updatedAt unix seconds of the newest data the price rests on
    function price(PoolKey calldata key, bytes32 params) external view returns (uint256 priceX18, uint256 updatedAt);
}
