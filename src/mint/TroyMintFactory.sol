// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {TroyMintToken} from "./TroyMintToken.sol";
import {TroyMintVault} from "./TroyMintVault.sol";
import {TroyMintPool, MintPoolTerms} from "./TroyMintPool.sol";

/// @title TroyMintFactory
/// @notice Deploys the token and the vault of every Troy Mint market. The hook creates this
///         factory in its own constructor, and the factory answers that hook alone, so the
///         only way a token or a vault reaches the hook's books is by being deployed here, in
///         the call that creates its market. Each one is a full contract with its wiring set
///         at construction: the token's minter is the hook, and a vault reads the PoolManager
///         and the feed from the hook itself.
/// @dev Kept apart from the hook only because the token and vault bytecode would not fit in
///      the hook's runtime size.
contract TroyMintFactory {
    address public immutable hook;

    error NotHook();

    constructor() {
        hook = msg.sender;
    }

    /// @param pooled true for a public TroyMintPool, false for a single-issuer TroyMintVault
    /// @param t the pool's terms (ignored for a plain vault); the pool checks its hard limits
    function deploy(string calldata name, string calldata symbol, address quote, uint32 asset, bool pooled, MintPoolTerms calldata t)
        external
        returns (address token, address vault)
    {
        if (msg.sender != hook) revert NotHook();
        token = address(new TroyMintToken(name, symbol, msg.sender));
        vault = pooled
            ? address(
                new TroyMintPool(
                    msg.sender, quote, token, asset, t, string.concat("Troy Mint ", symbol, " LP"), string.concat("tmLP-", symbol)
                )
            )
            : address(new TroyMintVault(msg.sender, quote));
    }
}
