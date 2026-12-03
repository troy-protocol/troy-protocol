// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

/// @notice The one read TroyRounds needs from the Troy Oracle (PoseidonFeed): the latest print of
///         an asset with its own timestamp. Prices are 1e8 USD; `at` is the block time of the push.
///         The feed keeps only the latest print per asset.
interface ITroyFeed {
    function ticks(uint32 asset)
        external
        view
        returns (uint64 mark, uint64 oracle, uint64 bidSz, uint64 askSz, uint40 at);
}
