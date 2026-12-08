// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";

import {IPriceSource} from "./IPriceSource.sol";
import {PriceHistory} from "../oracle/PriceHistory.sol";

/// @title PoolTwapSource (Troy Orders)
/// @notice Prices a pool from its own time-weighted average in Troy's PriceHistory, for
///         memecoins that have no Hyperliquid price. A one-block wick moves the average by
///         (wick size x seconds held / window), so it cannot fire an order on its own.
/// @dev `params` = the PriceHistory feed id of a pool feed for the order's own pool (checked).
///      The window is fixed per adapter instance; deploy one adapter per window. Reverts (via
///      PriceHistory) when the feed's buffer does not reach back a full window.
///
///      PriceHistory is sampled, not hooked: a poke records the pool's tick at that moment and
///      that sample stands until the next poke. Two consequences, both enforced here:
///      - Audit H-2, capped feeds only. On an uncapped feed a swap-poke-swap-back in one
///        transaction records any price for the cost of swap fees. The feed must have been
///        created with `maxTickMove` in 1..MAX_TICK_MOVE, so one observation moves the record
///        by at most ~5%.
///      - Audit H-1, dense history only. "The newest observation is recent" says nothing about
///        the window: a feed nobody poked for hours reads its last sample for the whole window
///        and a single poke makes it look fresh. Every gap between consecutive observations
///        across the window (and from the newest one to now) must be <= `maxGap` seconds, or
///        the read reverts with SparseHistory. Someone has to keep poking (the keeper does),
///        and a feed that slept needs a full window of pokes before it answers again.
///      The gap walk reads one observation per poke in the window; the feed's `minInterval` must
///      be at least window / MAX_OBSERVATIONS so nobody can make that walk expensive by poking
///      every second, and at most `maxGap` so the feed can be dense enough at all.
contract PoolTwapSource is IPriceSource {
    using PoolIdLibrary for PoolKey;

    /// @notice Largest `maxTickMove` an accepted feed may have (500 ticks is about 5%).
    uint24 public constant MAX_TICK_MOVE = 500;
    /// @notice Most observations the window can hold (bounds the gas of the gap walk).
    uint32 public constant MAX_OBSERVATIONS = 120;

    PriceHistory public immutable history;
    uint32 public immutable window;
    /// @notice Largest accepted gap, in seconds, between two consecutive observations in the window.
    uint32 public immutable maxGap;

    error BadParams();
    error WrongPool();
    error FeedNotCapped();
    error BadInterval();
    error SparseHistory(uint256 from, uint256 to);

    constructor(PriceHistory history_, uint32 window_, uint32 maxGap_) {
        if (address(history_) == address(0) || window_ == 0 || maxGap_ == 0 || maxGap_ > window_) revert BadParams();
        history = history_;
        window = window_;
        maxGap = maxGap_;
    }

    /// @inheritdoc IPriceSource
    function price(PoolKey calldata key, bytes32 params) external view returns (uint256 priceX18, uint256 updatedAt) {
        if (PoolId.unwrap(history.poolOf(params)) != PoolId.unwrap(key.toId())) revert WrongPool();
        PriceHistory.Feed memory f = history.getFeed(params);
        if (f.maxTickMove == 0 || f.maxTickMove > MAX_TICK_MOVE) revert FeedNotCapped();
        if (f.minInterval > maxGap || uint256(f.minInterval) * MAX_OBSERVATIONS < window) revert BadInterval();

        // reverts with TooOld unless the buffer reaches back a full window
        priceX18 = history.twap(params, window);
        if (priceX18 == 0) revert BadParams();

        // Walk back from the newest observation to the first one at or before the window start.
        // twap() succeeded, so that observation exists and every slot on the way is initialized.
        uint256 start = block.timestamp - window;
        uint256 later = block.timestamp;
        uint16 i = f.index;
        while (true) {
            uint256 ts = history.observationAt(params, i).timestamp;
            if (updatedAt == 0) updatedAt = ts;
            if (later - ts > maxGap) revert SparseHistory(ts, later);
            if (ts <= start) break;
            later = ts;
            i = i == 0 ? f.cardinality - 1 : i - 1;
        }
    }
}
