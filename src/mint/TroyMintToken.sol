// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TroyMintToken
/// @notice An issuer's token on the Troy Mint engine (e.g. eNVDA). Only the hook mints and
///         burns, and only inside a swap at the oracle price, so supply always matches what
///         the vault took in and what the issuer hedges.
contract TroyMintToken is ERC20 {
    address public immutable minter;
    /// @notice The only address that may register this token's market on the hook.
    address public immutable issuer;

    error NotMinter();

    constructor(string memory name_, string memory symbol_, address _minter, address _issuer) ERC20(name_, symbol_) {
        minter = _minter;
        issuer = _issuer;
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        _mint(to, amount);
    }

    /// @dev The hook burns tokens it already took out of the PoolManager into its own balance.
    function burn(address from, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        _burn(from, amount);
    }
}
