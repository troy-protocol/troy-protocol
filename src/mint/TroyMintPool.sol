// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

interface IMintPoolFeed {
    function markPx(uint32 asset) external view returns (uint64);
}

interface IMintPoolToken {
    function decimals() external view returns (uint8);
}

interface IMintPoolHook {
    function outstanding(address token) external view returns (uint256);
}

/// @title TroyMintPool
/// @notice A share-based vault for one Troy Mint market that anyone can fund. Depositors add
///         USDC and receive shares; the float pays sellers and collects buyers, so depositors
///         earn every spread (minus Troy's cut) and are the counterparty to the market.
///
///         Value of the pool (NAV) = USDC float  -  tokens outstanding x oracle price
///
///         Traders who are up on the market are paid from the pool; traders who are down pay
///         into it. Until a hedger runs (TroyGate after Elysium's precompile), depositors carry
///         that exposure, like GMX's GLP. Deposits and withdrawals are priced at NAV, never at a
///         stale price, and a withdrawal can never leave the float below the coverage ratio.
/// @dev The float sits as ERC-6909 USDC claims in the PoolManager; the hook is this vault's
///      operator so it can book buys and pay sells inside the swap. Shares use a virtual offset
///      so a first depositor cannot inflate the share price against the next one.
contract TroyMintPool is ERC20, IUnlockCallback {
    using SafeERC20 for IERC20;

    uint256 internal constant OFFSET = 1e6; // virtual shares (and 1 virtual quote unit)

    IPoolManager public immutable pm;
    address public immutable hook;
    address public immutable quote;
    address public immutable token;      // the market's token, minted only by the hook
    IMintPoolFeed public immutable feed;
    uint32 public immutable asset;
    address public immutable issuer;     // the builder who created the market
    uint16 public immutable minCoverageBps; // withdrawals keep float >= liability x this
    uint8 internal immutable qDec;
    uint8 internal immutable tDec;

    event Deposit(address indexed from, uint256 amount, uint256 shares);
    event Withdraw(address indexed to, uint256 shares, uint256 amount);

    error NotPoolManager();
    error StalePrice();
    error PoolUnderwater();
    error CoverageTooLow();
    error ZeroAmount();
    error BadConfig();

    constructor(
        IPoolManager _pm,
        address _hook,
        address _quote,
        address _token,
        IMintPoolFeed _feed,
        uint32 _asset,
        address _issuer,
        uint16 _minCoverageBps,
        string memory name_,
        string memory symbol_
    ) ERC20(name_, symbol_) {
        if (_minCoverageBps < 10_000) revert BadConfig(); // never below 100% of what holders are owed
        pm = _pm;
        hook = _hook;
        quote = _quote;
        token = _token;
        feed = _feed;
        asset = _asset;
        issuer = _issuer;
        minCoverageBps = _minCoverageBps;
        qDec = IMintPoolToken(_quote).decimals();
        tDec = IMintPoolToken(_token).decimals();
        _pm.setOperator(_hook, true);
    }

    /// @notice Shares carry 6 more decimals than the quote (the virtual offset), like ERC-4626.
    function decimals() public view override returns (uint8) {
        return qDec + 6;
    }

    // ------------------------------------------------------------------ reads

    /// @notice The USDC float, in quote units.
    function float() public view returns (uint256) {
        return pm.balanceOf(address(this), Currency.wrap(quote).toId());
    }

    /// @notice What token holders could redeem right now at the oracle price, in quote units.
    function liability() public view returns (uint256) {
        uint64 mark = feed.markPx(asset);
        if (mark == 0) revert StalePrice();
        uint256 out = IMintPoolHook(hook).outstanding(token);
        return FullMath.mulDivRoundingUp(out, uint256(mark) * (10 ** qDec), 1e8 * (10 ** tDec));
    }

    /// @notice Pool value for depositors: float minus liability. Negative = underwater.
    function nav() public view returns (int256) {
        return int256(float()) - int256(liability());
    }

    /// @notice Quote value of one whole share (10^decimals units), 0 when underwater.
    function sharePrice() external view returns (uint256) {
        int256 v = nav();
        if (v <= 0) return 0;
        return FullMath.mulDiv(10 ** (uint256(qDec) + 6), uint256(v) + 1, totalSupply() + OFFSET);
    }

    /// @notice USDC a holder of `shares` would get right now, before the coverage check.
    function previewWithdrawFor(uint256 shares) external view returns (uint256) {
        int256 v = nav();
        if (v <= 0) return 0;
        return FullMath.mulDiv(shares, uint256(v) + 1, totalSupply() + OFFSET);
    }

    // ----------------------------------------------------------------- deposits

    /// @notice Add USDC, receive shares at NAV. Refused while the pool is underwater, so new
    ///         money never covers old losses.
    function deposit(uint256 amount) external returns (uint256 shares) {
        if (amount == 0) revert ZeroAmount();
        int256 v = nav();
        if (v < 0) revert PoolUnderwater();
        shares = FullMath.mulDiv(amount, totalSupply() + OFFSET, uint256(v) + 1);
        if (shares == 0) revert ZeroAmount();
        IERC20(quote).safeTransferFrom(msg.sender, address(this), amount);
        pm.unlock(abi.encode(true, amount, address(0)));
        _mint(msg.sender, shares);
        emit Deposit(msg.sender, amount, shares);
    }

    /// @notice Burn shares for their part of NAV, paid in USDC. The float left behind must still
    ///         cover everything token holders are owed, times minCoverageBps.
    function withdraw(uint256 shares, address to) external returns (uint256 amount) {
        if (shares == 0) revert ZeroAmount();
        int256 v = nav();
        if (v <= 0) revert PoolUnderwater();
        amount = FullMath.mulDiv(shares, uint256(v) + 1, totalSupply() + OFFSET);
        if (amount == 0) revert ZeroAmount();
        uint256 f = float();
        if (f < amount || (f - amount) * 10_000 < liability() * minCoverageBps) revert CoverageTooLow();
        _burn(msg.sender, shares);
        pm.unlock(abi.encode(false, amount, to));
        emit Withdraw(to, shares, amount);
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
}
