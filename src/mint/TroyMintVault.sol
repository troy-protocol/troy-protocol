// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

interface IMintVaultHook {
    function poolManager() external view returns (IPoolManager);
    function issuerOf(address vault) external view returns (address);
}

/// @title TroyMintVault
/// @notice A single-issuer vault on the Troy Mint engine, deployed by the hook's factory when
///         its market is created. Its float sits in the Uniswap v4 PoolManager as ERC-6909
///         USDC claims: buyers' USDC is booked to it there, and sellers are paid by burning it
///         there, all inside the swap. The hook is the vault's operator for exactly that. The
///         issuer tops the float up (from coin fees or its own capital) and withdraws to margin
///         the hedge. It has no depositors and issues no shares.
/// @dev Troy never controls these funds. The issuer carries the backing and the hedge. The
///      issuer is the one the hook records for this vault's market.
contract TroyMintVault is IUnlockCallback {
    using SafeERC20 for IERC20;

    IPoolManager public immutable pm;
    address public immutable hook;
    address public immutable quote;

    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);

    error NotIssuer();
    error NotPoolManager();

    /// @dev The PoolManager is read from the hook, never passed in.
    constructor(address _hook, address _quote) {
        IPoolManager _pm = IMintVaultHook(_hook).poolManager();
        pm = _pm;
        hook = _hook;
        quote = _quote;
        _pm.setOperator(_hook, true); // the hook may burn / move this vault's claims during swaps
    }

    /// @notice The market's issuer, as recorded by the hook.
    function issuer() public view returns (address) {
        return IMintVaultHook(hook).issuerOf(address(this));
    }

    /// @notice Anyone (the issuer, a fee splitter) adds USDC to the float.
    function deposit(uint256 amount) external {
        IERC20(quote).safeTransferFrom(msg.sender, address(this), amount);
        pm.unlock(abi.encode(true, amount, address(0)));
        emit Deposited(msg.sender, amount);
    }

    /// @notice The issuer moves funds out, e.g. to margin the hedge on Hyperliquid.
    function withdraw(address to, uint256 amount) external {
        if (msg.sender != issuer()) revert NotIssuer();
        pm.unlock(abi.encode(false, amount, to));
        emit Withdrawn(to, amount);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(pm)) revert NotPoolManager();
        (bool isDeposit, uint256 amount, address to) = abi.decode(data, (bool, uint256, address));
        Currency c = Currency.wrap(quote);
        if (isDeposit) {
            pm.sync(c);
            IERC20(quote).safeTransfer(address(pm), amount);
            pm.settle();
            pm.mint(address(this), c.toId(), amount);
        } else {
            pm.burn(address(this), c.toId(), amount);
            pm.take(c, to, amount);
        }
        return "";
    }

    /// @notice The float, in quote units.
    function balance() external view returns (uint256) {
        return pm.balanceOf(address(this), Currency.wrap(quote).toId());
    }
}
