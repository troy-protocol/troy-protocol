// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";

/// @title TroyMintRouter
/// @notice Minimal exact-input swap for ERC-20 pairs on Uniswap v4, with a minimum output.
///         Used for Troy Mint markets until aggregators route them. Holds nothing between calls.
contract TroyMintRouter is IUnlockCallback {
    using SafeERC20 for IERC20;

    IPoolManager public immutable pm;

    error NotPoolManager();
    error TooLittleOut(uint256 out);

    constructor(IPoolManager _pm) {
        pm = _pm;
    }

    /// @return out what `to` received
    function swapExactIn(PoolKey calldata key, bool zeroForOne, uint256 amountIn, uint256 minOut, address to)
        external
        returns (uint256 out)
    {
        out = abi.decode(pm.unlock(abi.encode(msg.sender, key, zeroForOne, amountIn, to)), (uint256));
        if (out < minOut) revert TooLittleOut(out);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(pm)) revert NotPoolManager();
        (address payer, PoolKey memory key, bool z, uint256 amountIn, address to) =
            abi.decode(data, (address, PoolKey, bool, uint256, address));
        BalanceDelta d = pm.swap(
            key, SwapParams(z, -int256(amountIn), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), ""
        );
        (Currency cin, Currency cout) = z ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        int128 inD = z ? d.amount0() : d.amount1();
        int128 outD = z ? d.amount1() : d.amount0();
        uint256 owe = uint256(uint128(-inD));
        uint256 got = uint256(uint128(outD));
        pm.sync(cin);
        IERC20(Currency.unwrap(cin)).safeTransferFrom(payer, address(pm), owe);
        pm.settle();
        pm.take(cout, to, got);
        return abi.encode(got);
    }
}
