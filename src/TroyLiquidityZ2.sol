// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint96} from "v4-core/src/libraries/FixedPoint96.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "v4-core/test/utils/LiquidityAmounts.sol";

/// @title TroyLiquidityZ2
/// @notice v2 of the one-signature liquidity wallet (TroyLiquidityZ). Same owner-only swap / modify /
///         exit / withdraw with the same selectors, same factory-only one-time zap in the creation
///         transaction, plus two owner-only one-call actions on the wallet's full-range position in
///         the pool it was created for:
///         - collect():  take the accrued fees out of the position and send every HYPE and token
///                       the wallet then holds to the owner.
///         - compound(): take the fees, swap the excess side so both sides match the pool price, and
///                       add them back to the same full-range position; dust goes to the owner.
///         The wallet keeps its pool key (set by the factory at creation), so collect and compound
///         need no key argument.
/// @dev    Who can call what:
///         - swap, modify, exit, withdraw, collect, compound: owner only (immutable, set at creation).
///         - zap: the factory that created this wallet (immutable), once, and only inside the
///           creation transaction (transient-storage flag set by the constructor, cleared by zap).
///         - unlockCallback: the PoolManager only, which calls back whoever called unlock; only this
///           contract's own functions call unlock.
contract TroyLiquidityZ2 is IUnlockCallback {
    using SafeERC20 for IERC20;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    /// @notice 2 for this wallet; v1 TroyLiquidityZ and the legacy TroyLiquidity have no version().
    uint256 public constant version = 2;

    IPoolManager public immutable pm;
    address public immutable owner;
    address public immutable factory;
    // the pool this wallet was created for (currency0 is always native HYPE)
    address public immutable token;
    uint24 public immutable fee;
    int24 public immutable tickSpacing;
    address public immutable hooks;

    /// transient slot: 1 between the constructor and the zap of the creation transaction
    bytes32 private constant ZAP_OPEN = keccak256("troy.liquidityz2.zap-open");

    enum Op { Swap, Modify }

    error NotOwner();
    error NotPM();
    error NotFactory();
    error ZapClosed();
    error NotHypePool();
    error PriceMoved();
    error Slippage();
    error NothingToCompound();

    event Zapped(uint256 hypeIn, uint256 tokenOut, uint128 liquidity, uint256 hypeRefund, uint256 tokenRefund);
    event Collected(uint256 hype, uint256 token);
    event Compounded(uint256 hypeIn, uint256 tokenIn, uint256 swapOut, uint128 liquidity, uint256 hypeRefund, uint256 tokenRefund);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(IPoolManager _pm, address _owner, PoolKey memory key) payable {
        if (!key.currency0.isAddressZero()) revert NotHypePool();
        pm = _pm;
        owner = _owner;
        factory = msg.sender;
        token = Currency.unwrap(key.currency1);
        fee = key.fee;
        tickSpacing = key.tickSpacing;
        hooks = address(key.hooks);
        bytes32 s = ZAP_OPEN;
        assembly ("memory-safe") { tstore(s, 1) }
    }

    /// @notice Accepts native HYPE (funding, and HYPE taken out of the PoolManager).
    receive() external payable {}

    /// @notice The pool this wallet was created for.
    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(Currency.wrap(address(0)), Currency.wrap(token), fee, tickSpacing, IHooks(hooks));
    }

    /* ------------------------------------------------------------------ one-time zap */

    /// @notice Swap half of this wallet's HYPE into the token, add full-range liquidity with both
    ///         balances and send what is left to the owner. Factory only, once, creation tx only.
    /// @param  refSqrtPriceX96 the pool price the user saw; with `maxMoveBps` (on price, not sqrt
    ///         price) the pool price before the swap must sit in ref × (1 ± maxMoveBps / 10_000).
    /// @param  minOut          least token the swap must return.
    function zap(uint160 refSqrtPriceX96, uint16 maxMoveBps, uint256 minOut)
        external
        returns (uint128 liquidity, uint256 tokenOut)
    {
        if (msg.sender != factory) revert NotFactory();
        bytes32 s = ZAP_OPEN;
        uint256 open;
        assembly ("memory-safe") { open := tload(s) }
        if (open != 1) revert ZapClosed();
        assembly ("memory-safe") { tstore(s, 0) }

        PoolKey memory key = poolKey();
        _checkBand(_sp(key), refSqrtPriceX96, maxMoveBps);

        uint256 hypeIn = address(this).balance;
        tokenOut = _swap(key, true, hypeIn / 2);
        if (tokenOut < minOut) revert Slippage();

        liquidity = _addFullRange(key);
        if (liquidity == 0) revert Slippage();
        (uint256 hr, uint256 tr) = _refund();
        emit Zapped(hypeIn, tokenOut, liquidity, hr, tr);
    }

    /* ------------------------------------------------------------------ owner-only: v2 additions */

    /// @notice Collect the position's accrued fees and send every HYPE and token this wallet holds
    ///         to the owner, in one call. The position stays in the pool.
    /// @dev    Never reverts for "no fees": with nothing accrued (or no position) it sends whatever
    ///         is idle, possibly nothing, so a page can always offer it and simulate it to read the
    ///         exact amounts (the return values) before the user signs.
    function collect() external onlyOwner returns (uint256 hypeOut, uint256 tokenOut) {
        _collectFees(poolKey());
        (hypeOut, tokenOut) = _refund();
        emit Collected(hypeOut, tokenOut);
    }

    /// @notice Collect the fees, rebalance them to the pool price and add them back to the same
    ///         full-range position; what cannot be added (rounding dust) goes to the owner.
    ///         Everything idle in the wallet is compounded too (normally the wallet holds nothing idle).
    /// @param  refSqrtPriceX96 the pool price the user saw; the price before anything happens must
    ///         sit in ref × (1 ± maxMoveBps / 10_000), as in zap.
    /// @param  minOut          least output of the rebalance swap, in the currency it buys (HYPE if
    ///         the fees are token-heavy, the token if they are HYPE-heavy). Simulate first; 0 when the
    ///         simulation swapped nothing.
    /// @dev    Reverts NothingToCompound when the balances add no liquidity (no fees), so a user
    ///         never pays gas for a no-op.
    function compound(uint160 refSqrtPriceX96, uint16 maxMoveBps, uint256 minOut)
        external
        onlyOwner
        returns (uint128 liquidity, uint256 swapOut)
    {
        PoolKey memory key = poolKey();
        uint160 sp = _sp(key);
        _checkBand(sp, refSqrtPriceX96, maxMoveBps);
        _collectFees(key);

        uint256 h = address(this).balance;
        uint256 t = IERC20(token).balanceOf(address(this));
        if (h == 0 && t == 0) revert NothingToCompound();

        // full range holds equal value on both sides: swap half the excess of the heavier side
        uint256 tInH = FullMath.mulDiv(FullMath.mulDiv(t, FixedPoint96.Q96, sp), FixedPoint96.Q96, sp);
        if (h > tInH) {
            uint256 amt = (h - tInH) / 2;
            if (amt > 0) swapOut = _swap(key, true, amt);
        } else {
            uint256 hInT = FullMath.mulDiv(FullMath.mulDiv(h, sp, FixedPoint96.Q96), sp, FixedPoint96.Q96);
            uint256 amt = (t - hInT) / 2;
            if (amt > 0) swapOut = _swap(key, false, amt);
        }
        if (swapOut < minOut) revert Slippage();

        liquidity = _addFullRange(key);
        if (liquidity == 0) revert NothingToCompound();
        (uint256 hr, uint256 tr) = _refund();
        emit Compounded(h, t, swapOut, liquidity, hr, tr);
    }

    /* ------------------------------------------------------------------ owner-only, as TroyLiquidity */

    /// @notice Exact-input swap paid from this contract's balance; output stays here.
    function swap(PoolKey calldata key, bool zeroForOne, uint256 amountIn, uint256 minOut) external payable onlyOwner returns (uint256 out) {
        out = _swap(key, zeroForOne, amountIn);
        if (out < minOut) revert Slippage();
    }

    /// @notice Add (delta > 0) or remove (delta < 0) liquidity; 0 collects fees. Paid from and
    ///         paid into this contract's balance.
    function modify(PoolKey calldata key, int24 lo, int24 hi, int256 delta) external payable onlyOwner {
        pm.unlock(abi.encode(Op.Modify, key, abi.encode(lo, hi, delta)));
    }

    /// @notice Remove the whole full-range position from `key` and send everything this wallet
    ///         holds (HYPE and the token) to the owner.
    function exit(PoolKey calldata key) external onlyOwner {
        int24 lo = TickMath.minUsableTick(key.tickSpacing);
        int24 hi = TickMath.maxUsableTick(key.tickSpacing);
        uint128 L = pm.getPositionLiquidity(key.toId(), Position.calculatePositionKey(address(this), lo, hi, bytes32(0)));
        if (L > 0) pm.unlock(abi.encode(Op.Modify, key, abi.encode(lo, hi, -int256(uint256(L)))));
        uint256 t = IERC20(Currency.unwrap(key.currency1)).balanceOf(address(this));
        if (t > 0) IERC20(Currency.unwrap(key.currency1)).safeTransfer(owner, t);
        (bool ok,) = owner.call{value: address(this).balance}("");
        require(ok, "send");
    }

    /// @notice Send native HYPE (token = 0) or an ERC-20 from this contract to the owner.
    function withdraw(address token_, uint256 amount) external onlyOwner {
        if (token_ == address(0)) {
            (bool ok,) = owner.call{value: amount}("");
            require(ok, "send");
        } else {
            IERC20(token_).safeTransfer(owner, amount);
        }
    }

    /* ------------------------------------------------------------------ internals */

    function _range() internal view returns (int24 lo, int24 hi) {
        lo = TickMath.minUsableTick(tickSpacing);
        hi = TickMath.maxUsableTick(tickSpacing);
    }

    function _sp(PoolKey memory key) internal view returns (uint160 sp) {
        (sp,,,) = pm.getSlot0(key.toId());
    }

    function _swap(PoolKey memory key, bool zeroForOne, uint256 amountIn) internal returns (uint256) {
        return abi.decode(pm.unlock(abi.encode(Op.Swap, key, abi.encode(zeroForOne, amountIn))), (uint256));
    }

    /// @dev modify(0) on the full-range position moves its fees into this wallet. v4 refuses a
    ///      zero-delta modify of an empty position, so with no position there is nothing to do.
    function _collectFees(PoolKey memory key) internal {
        (int24 lo, int24 hi) = _range();
        uint128 L = pm.getPositionLiquidity(key.toId(), Position.calculatePositionKey(address(this), lo, hi, bytes32(0)));
        if (L > 0) pm.unlock(abi.encode(Op.Modify, key, abi.encode(lo, hi, int256(0))));
    }

    /// @dev adds what the balances allow at the current price; returns 0 (adds nothing) if too small
    function _addFullRange(PoolKey memory key) internal returns (uint128 liquidity) {
        uint160 sp = _sp(key);
        (int24 lo, int24 hi) = _range();
        // same block, same price: only rounding can push the amounts owed a wei past the balances
        uint256 h = address(this).balance * 9995 / 10_000;
        uint256 t = IERC20(token).balanceOf(address(this)) * 9995 / 10_000;
        liquidity = LiquidityAmounts.getLiquidityForAmounts(sp, TickMath.getSqrtPriceAtTick(lo), TickMath.getSqrtPriceAtTick(hi), h, t);
        if (liquidity > 0) pm.unlock(abi.encode(Op.Modify, key, abi.encode(lo, hi, int256(uint256(liquidity)))));
    }

    /// @dev everything idle to the owner: nothing stays in the wallet
    function _refund() internal returns (uint256 hr, uint256 tr) {
        tr = IERC20(token).balanceOf(address(this));
        if (tr > 0) IERC20(token).safeTransfer(owner, tr);
        hr = address(this).balance;
        if (hr > 0) {
            (bool ok,) = owner.call{value: hr}("");
            require(ok, "send");
        }
    }

    /// @dev |price / refPrice - 1| <= maxMoveBps / 10_000, with price = sqrtP^2 (the app's gapPct)
    function _checkBand(uint160 sp, uint160 ref, uint16 maxMoveBps) internal pure {
        if (ref == 0 || sp == 0) revert PriceMoved();
        uint256 r = FullMath.mulDiv(sp, sp, ref); // ref * price / refPrice
        uint256 lhs = r * 10_000;
        uint256 dev = uint256(ref) * maxMoveBps;
        uint256 mid = uint256(ref) * 10_000;
        if (lhs > mid + dev || lhs + dev < mid) revert PriceMoved();
    }

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(pm)) revert NotPM();
        (Op op, PoolKey memory key, bytes memory args) = abi.decode(data, (Op, PoolKey, bytes));
        BalanceDelta d;
        uint256 out;
        if (op == Op.Swap) {
            (bool z, uint256 amountIn) = abi.decode(args, (bool, uint256));
            d = pm.swap(key, SwapParams(z, -int256(amountIn), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), "");
            int128 o = z ? d.amount1() : d.amount0();
            out = o > 0 ? uint256(uint128(o)) : 0;
        } else {
            (int24 lo, int24 hi, int256 delta) = abi.decode(args, (int24, int24, int256));
            (d,) = pm.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, delta, bytes32(0)), "");
        }
        _settle(key.currency0, d.amount0());
        _settle(key.currency1, d.amount1());
        return abi.encode(out);
    }

    function _settle(Currency c, int128 amt) internal {
        if (amt < 0) {
            uint256 owe = uint256(uint128(-amt));
            if (c.isAddressZero()) {
                pm.settle{value: owe}();
            } else {
                pm.sync(c);
                IERC20(Currency.unwrap(c)).safeTransfer(address(pm), owe);
                pm.settle();
            }
        } else if (amt > 0) {
            pm.take(c, address(this), uint256(uint128(amt)));
        }
    }
}

/// @title TroyLiquidityZap2
/// @notice One signature to join one fixed pool (set at deployment, e.g. the TROY main pool):
///         creates a TroyLiquidityZ2 wallet owned by msg.sender with msg.value, and zaps it.
///         Same interface as TroyLiquidityZap. Holds no funds and has no admin; it can never call
///         the wallet again afterwards. Wallets are CREATE2 at salt (owner, n):
///         `walletAt(owner, created[owner])` is known before the user signs.
contract TroyLiquidityZap2 {
    using PoolIdLibrary for PoolKey;

    /// @notice 2: this factory makes TroyLiquidityZ2 wallets (with collect / compound).
    uint256 public constant version = 2;

    IPoolManager public immutable pm;
    Currency public immutable currency0;
    Currency public immutable currency1;
    uint24 public immutable fee;
    int24 public immutable tickSpacing;
    IHooks public immutable hooks;

    /// number of wallets created for each owner (the next salt index)
    mapping(address => uint256) public created;

    error ZeroValue();
    error Expired();

    event WalletCreated(address indexed owner, address indexed wallet, uint256 hypeIn, uint128 liquidity, uint256 tokenOut);

    constructor(IPoolManager _pm, PoolKey memory key) {
        require(key.currency0.isAddressZero(), "HYPE pools only");
        pm = _pm;
        currency0 = key.currency0;
        currency1 = key.currency1;
        fee = key.fee;
        tickSpacing = key.tickSpacing;
        hooks = key.hooks;
    }

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, fee, tickSpacing, hooks);
    }

    /// @notice Create the caller's wallet with msg.value HYPE and add it to the pool, in one call.
    ///         Reverts entirely (HYPE stays with the caller) on a moved price, slippage or deadline.
    function zap(uint160 refSqrtPriceX96, uint16 maxMoveBps, uint256 minOut, uint256 deadline)
        external
        payable
        returns (address wallet, uint128 liquidity, uint256 tokenOut)
    {
        if (msg.value == 0) revert ZeroValue();
        if (block.timestamp > deadline) revert Expired();
        bytes32 salt = keccak256(abi.encode(msg.sender, created[msg.sender]++));
        TroyLiquidityZ2 w = new TroyLiquidityZ2{value: msg.value, salt: salt}(pm, msg.sender, poolKey());
        (liquidity, tokenOut) = w.zap(refSqrtPriceX96, maxMoveBps, minOut);
        wallet = address(w);
        emit WalletCreated(msg.sender, wallet, msg.value, liquidity, tokenOut);
    }

    /// @notice Address of `owner`'s n-th wallet (created or not yet).
    function walletAt(address owner, uint256 n) public view returns (address) {
        bytes32 salt = keccak256(abi.encode(owner, n));
        bytes32 h = keccak256(abi.encodePacked(type(TroyLiquidityZ2).creationCode, abi.encode(pm, owner, poolKey())));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, h)))));
    }

    /// @notice Address the caller's next zap will create.
    function nextWallet(address owner) external view returns (address) {
        return walletAt(owner, created[owner]);
    }
}
