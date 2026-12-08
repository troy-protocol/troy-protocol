// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

import {IPriceSource} from "./IPriceSource.sol";

/// @title TroyOrders
/// @notice Onchain stop-loss, limit-buy and dip-bid orders on any Uniswap v4 pool on Elysium,
///         including pools of other launchpads with their own hooks. The owner escrows the
///         input here; an approved keeper (or the owner) fills the order once the trigger price
///         is crossed on the order's price source. The output goes straight to the owner.
/// @dev Trust model:
///      - order owner: can cancel at any time for a full refund, in every state of the contract.
///      - keeper: can only call `execute`, which has no recipient or amount argument. It picks
///        the moment, nothing else; the fill must meet minOut = (source price) x (1 - slippage).
///      - contract owner: sets keepers, the allowlist of price sources for new orders, the fee
///        (<= MAX_FEE_BPS, snapshotted into each order at placement) and the fee recipient.
///        No function moves escrowed funds anywhere but to the order's owner or into its swap.
///      - price source: chosen per order from the allowlist and fixed in the order.
///      v1 fills all-or-nothing: if the pool takes less than the full input, execute reverts.
contract TroyOrders is IUnlockCallback, ReentrancyGuardTransient, Ownable2Step {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    // ------------------------------------------------------------------ types

    enum Kind {
        STOP_LOSS, // sell the input when its price falls to the trigger
        LIMIT_BUY, // buy the output when its price is at or below the trigger
        DIP_BID // LIMIT_BUY that must rest below the price when placed
    }

    enum Status {
        None,
        Open,
        Filled,
        Cancelled,
        Expired
    }

    /// @notice What the owner submits. `triggerPx` is in the source unit: currency1 per
    ///         currency0, decimals-adjusted, 1e18 (see IPriceSource).
    struct PlaceParams {
        PoolKey key;
        bool zeroForOne; // true: sell currency0 for currency1
        Kind kind;
        uint128 amountIn;
        uint256 triggerPx;
        IPriceSource source;
        bytes32 sourceParams;
        uint16 maxSlippageBps; // vs the source-implied output, after the protocol fee
        uint32 maxPriceAge; // seconds; a source price older than this is refused
        uint40 expiry; // unix seconds; no fills after it
    }

    struct Order {
        address owner;
        Status status;
        Kind kind;
        bool zeroForOne;
        uint8 decimals0;
        uint8 decimals1;
        uint16 maxSlippageBps;
        uint16 feeBps; // snapshot at placement
        uint32 maxPriceAge;
        uint40 expiry;
        uint128 amountIn;
        uint256 triggerPx;
        IPriceSource source;
        bytes32 sourceParams;
        PoolKey key;
    }

    // ------------------------------------------------------------ constants

    uint16 public constant MAX_FEE_BPS = 50;
    uint16 public constant DEFAULT_FEE_BPS = 10;
    uint16 public constant MAX_SLIPPAGE_BPS = 3000;
    uint32 public constant MAX_PRICE_AGE = 300;

    // ---------------------------------------------------------------- storage

    IPoolManager public immutable pm;

    uint16 public feeBps = DEFAULT_FEE_BPS;
    address public feeRecipient;
    uint256 public nextId = 1;

    mapping(address => bool) public isKeeper;
    mapping(IPriceSource => bool) public isSource;
    /// @notice Sum of open orders' input per token (address(0) = native HYPE).
    mapping(address token => uint256) public escrowed;
    /// @notice Guarded launch: largest `amountIn` a NEW order may escrow, per input token
    ///         (address(0) = native HYPE). 0 = no cap. Open orders are never affected.
    mapping(address token => uint256) public maxOrderIn;

    mapping(uint256 id => Order) internal _orders;

    // ----------------------------------------------------------------- events

    event OrderPlaced(uint256 indexed id, address indexed owner, PoolId indexed poolId, Order order);
    event OrderCancelled(uint256 indexed id, address indexed owner, address token, uint256 refund);
    event OrderExpired(uint256 indexed id, address indexed owner, address indexed caller, address token, uint256 refund);
    event OrderFilled(
        uint256 indexed id,
        address indexed owner,
        address indexed keeper,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut, // net, received by the owner
        uint256 protocolFee,
        uint256 sourcePx,
        uint256 minOut
    );
    /// @notice A cancelled order's refund went to `to` instead of the owner (`cancelTo`).
    event RefundRedirected(uint256 indexed id, address indexed to);
    event KeeperSet(address indexed keeper, bool allowed);
    event SourceSet(address indexed source, bool allowed);
    event FeeSet(uint16 feeBps);
    event FeeRecipientSet(address indexed recipient);
    event MaxOrderInSet(address indexed token, uint256 cap);

    // ----------------------------------------------------------------- errors

    error NotOrderOwner();
    error NotKeeper();
    error NotPM();
    error NotOpen();
    error Expired();
    error NotExpired();
    error BadParams();
    error BadAmount();
    error SourceNotAllowed();
    error StalePrice(uint256 updatedAt);
    error NotTriggered(uint256 sourcePx, uint256 triggerPx);
    error AlreadyTriggered(uint256 sourcePx, uint256 triggerPx);
    error FeeOnTransfer();
    error PartialFill(uint256 paid);
    error BelowMinOut(uint256 out, uint256 minOut);
    error SendFailed();
    error AboveCap(uint256 amountIn, uint256 cap);

    constructor(IPoolManager _pm, address _owner, address _feeRecipient) Ownable(_owner) {
        if (address(_pm) == address(0) || _feeRecipient == address(0)) revert BadParams();
        pm = _pm;
        feeRecipient = _feeRecipient;
        emit FeeSet(DEFAULT_FEE_BPS);
        emit FeeRecipientSet(_feeRecipient);
    }

    // ================================================================ admin

    function setKeeper(address k, bool allowed) external onlyOwner {
        isKeeper[k] = allowed;
        emit KeeperSet(k, allowed);
    }

    /// @notice Allow or block a price source for NEW orders. Open orders keep theirs.
    function setSource(IPriceSource s, bool allowed) external onlyOwner {
        isSource[s] = allowed;
        emit SourceSet(address(s), allowed);
    }

    /// @notice Fee for NEW orders, bps of the output. Open orders keep their snapshot.
    function setFeeBps(uint16 bps) external onlyOwner {
        if (bps > MAX_FEE_BPS) revert BadParams();
        feeBps = bps;
        emit FeeSet(bps);
    }

    function setFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert BadParams();
        feeRecipient = r;
        emit FeeRecipientSet(r);
    }

    /// @notice Per-order input cap for NEW orders in `token` (guarded launch). 0 removes it.
    function setMaxOrderIn(address token, uint256 cap) external onlyOwner {
        maxOrderIn[token] = cap;
        emit MaxOrderInSet(token, cap);
    }

    // ================================================================ owner

    /// @notice Place an order and escrow its input. Native HYPE: send `amountIn` as value.
    function place(PlaceParams calldata p) external payable nonReentrant returns (uint256 id) {
        if (p.amountIn == 0 || p.amountIn > uint128(type(int128).max)) revert BadAmount();
        if (!isSource[p.source]) revert SourceNotAllowed();
        if (
            p.triggerPx == 0 || p.maxSlippageBps > MAX_SLIPPAGE_BPS || p.maxPriceAge == 0
                || p.maxPriceAge > MAX_PRICE_AGE || p.expiry <= block.timestamp
        ) revert BadParams();

        Order memory o;
        o.owner = msg.sender;
        o.status = Status.Open;
        o.kind = p.kind;
        o.zeroForOne = p.zeroForOne;
        o.decimals0 = _decimals(p.key.currency0);
        o.decimals1 = _decimals(p.key.currency1);
        o.maxSlippageBps = p.maxSlippageBps;
        o.feeBps = feeBps;
        o.maxPriceAge = p.maxPriceAge;
        o.expiry = p.expiry;
        o.amountIn = p.amountIn;
        o.triggerPx = p.triggerPx;
        o.source = p.source;
        o.sourceParams = p.sourceParams;
        o.key = p.key;

        // a dip bid must rest below the market: refuse one that would fill at once
        if (p.kind == Kind.DIP_BID) {
            uint256 px = _price(o);
            if (_crossed(o, px)) revert AlreadyTriggered(px, o.triggerPx);
        }

        id = nextId++;
        _orders[id] = o;

        address tokenIn = _tokenIn(o);
        uint256 cap = maxOrderIn[tokenIn];
        if (cap != 0 && p.amountIn > cap) revert AboveCap(p.amountIn, cap);
        escrowed[tokenIn] += p.amountIn;
        if (tokenIn == address(0)) {
            if (msg.value != p.amountIn) revert BadAmount();
        } else {
            if (msg.value != 0) revert BadAmount();
            uint256 b0 = IERC20(tokenIn).balanceOf(address(this));
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), p.amountIn);
            if (IERC20(tokenIn).balanceOf(address(this)) - b0 != p.amountIn) revert FeeOnTransfer();
        }
        emit OrderPlaced(id, msg.sender, p.key.toId(), o);
    }

    /// @notice Cancel an open order and get the full input back. Owner only, any time.
    function cancel(uint256 id) external nonReentrant {
        _cancel(id, msg.sender);
    }

    /// @notice `cancel`, with the refund sent to `to` instead of the owner. Owner only.
    /// @dev Audit L-2: the way out for an owner that cannot receive the refund itself (a
    ///      contract without a payable receive, an address the input token has blacklisted).
    function cancelTo(uint256 id, address to) external nonReentrant {
        if (to == address(0)) revert BadParams();
        _cancel(id, to);
    }

    function _cancel(uint256 id, address to) internal {
        Order storage o = _orders[id];
        if (o.owner != msg.sender) revert NotOrderOwner();
        if (o.status != Status.Open) revert NotOpen();
        o.status = Status.Cancelled;
        (address token, uint256 amt) = _release(o, to);
        emit OrderCancelled(id, o.owner, token, amt);
        if (to != o.owner) emit RefundRedirected(id, to);
    }

    /// @notice After expiry anyone can send the input back to the order's owner (cleanup).
    function refundExpired(uint256 id) external nonReentrant {
        Order storage o = _orders[id];
        if (o.status != Status.Open) revert NotOpen();
        if (block.timestamp <= o.expiry) revert NotExpired();
        o.status = Status.Expired;
        (address token, uint256 amt) = _release(o, o.owner);
        emit OrderExpired(id, o.owner, msg.sender, token, amt);
    }

    // =============================================================== keeper

    /// @notice Fill an open order whose trigger is crossed on its price source. Callable by an
    ///         approved keeper or by the order's owner. Output goes to the order's owner only.
    /// @return out what the owner received, after the protocol fee
    function execute(uint256 id) external nonReentrant returns (uint256 out) {
        return _execute(id, 0);
    }

    /// @notice `execute` with the caller's own floor on the owner's net output. The fill must
    ///         meet the higher of the order's minOut and `minOutFloor`.
    /// @dev Audit M-1: the order's minOut is anchored to the price source and leaves the whole
    ///      slippage allowance (and any gap between the pool and the source) open to whoever
    ///      trades in front of this transaction in the public mempool. A keeper that passes the
    ///      output it has just simulated, less a small tolerance, closes that room. The floor
    ///      can only raise the bound, never lower it.
    function execute(uint256 id, uint256 minOutFloor) external nonReentrant returns (uint256 out) {
        return _execute(id, minOutFloor);
    }

    function _execute(uint256 id, uint256 minOutFloor) internal returns (uint256 out) {
        Order storage s = _orders[id];
        Order memory o = s;
        if (o.status != Status.Open) revert NotOpen();
        if (!isKeeper[msg.sender] && msg.sender != o.owner) revert NotKeeper();
        if (block.timestamp > o.expiry) revert Expired();

        uint256 px = _price(o);
        if (!_crossed(o, px)) revert NotTriggered(px, o.triggerPx);
        uint256 minOut = Math.mulDiv(_fairOut(o, px), 10_000 - o.maxSlippageBps, 10_000);
        uint256 bound = minOutFloor > minOut ? minOutFloor : minOut;

        // effects before the swap
        s.status = Status.Filled;
        escrowed[_tokenIn(o)] -= o.amountIn;

        address fr = feeRecipient;
        (uint256 gross, uint256 fee) = abi.decode(
            pm.unlock(abi.encode(o.key, o.zeroForOne, uint256(o.amountIn), o.owner, fr, o.feeBps)),
            (uint256, uint256)
        );
        out = gross - fee;
        if (out < bound) revert BelowMinOut(out, bound);
        emit OrderFilled(
            id,
            o.owner,
            msg.sender,
            _tokenIn(o),
            Currency.unwrap(o.zeroForOne ? o.key.currency1 : o.key.currency0),
            o.amountIn,
            out,
            fee,
            px,
            minOut
        );
    }

    // ======================================================== v4 callback

    /// @inheritdoc IUnlockCallback
    /// @dev Only reachable inside `execute`: the PoolManager calls back whoever called unlock,
    ///      and the reentrancy flag is set only while one of this contract's entry points runs.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(pm) || !_reentrancyGuardEntered()) revert NotPM();
        (PoolKey memory key, bool z, uint256 amountIn, address to, address fr, uint16 bps) =
            abi.decode(data, (PoolKey, bool, uint256, address, address, uint16));
        BalanceDelta d =
            pm.swap(key, SwapParams(z, -int256(amountIn), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1), "");
        (int128 dIn, int128 dOut) = z ? (d.amount0(), d.amount1()) : (d.amount1(), d.amount0());
        if (dIn >= 0 || uint256(uint128(-dIn)) != amountIn) revert PartialFill(dIn < 0 ? uint256(uint128(-dIn)) : 0);
        if (dOut <= 0) revert BadAmount();
        (Currency cIn, Currency cOut) = z ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        uint256 gross = uint256(uint128(dOut));
        uint256 fee = gross * bps / 10_000;
        if (fee > 0) pm.take(cOut, fr, fee);
        pm.take(cOut, to, gross - fee);
        if (cIn.isAddressZero()) {
            pm.settle{value: amountIn}();
        } else {
            pm.sync(cIn);
            IERC20(Currency.unwrap(cIn)).safeTransfer(address(pm), amountIn);
            pm.settle();
        }
        return abi.encode(gross, fee);
    }

    // ================================================================ views

    function getOrder(uint256 id) external view returns (Order memory) {
        return _orders[id];
    }

    /// @notice For keepers: whether `execute(id)` would pass the trigger and freshness checks
    ///         now, the source price and the minOut it would enforce. Never reverts on a bad
    ///         source (returns false instead).
    function check(uint256 id) external view returns (bool ready, uint256 px, uint256 minOut) {
        Order memory o = _orders[id];
        if (o.status != Status.Open || block.timestamp > o.expiry) return (false, 0, 0);
        // Audit L-1: the minOut maths runs inside the try as well, so a price that overflows
        // it (execute would revert) reads as "not ready" here instead of reverting.
        try this.quote(id) returns (uint256 p, uint256 m) {
            (px, minOut) = (p, m);
        } catch {
            return (false, 0, 0);
        }
        ready = _crossed(o, px);
    }

    /// @notice The order's source price after the freshness check, and the minOut `execute`
    ///         would enforce at that price. Reverts like execute would.
    function quote(uint256 id) external view returns (uint256 px, uint256 minOut) {
        Order memory o = _orders[id];
        px = _price(o);
        minOut = Math.mulDiv(_fairOut(o, px), 10_000 - o.maxSlippageBps, 10_000);
    }

    /// @notice The order's source price, after the freshness check. Reverts like execute would.
    function priceOf(uint256 id) external view returns (uint256) {
        return _price(_orders[id]);
    }

    // ============================================================ internal

    /// @dev Source price, refusing a stale or future reading.
    function _price(Order memory o) internal view returns (uint256 px) {
        uint256 at;
        (px, at) = o.source.price(o.key, o.sourceParams);
        if (px == 0) revert BadParams();
        if (at > block.timestamp || block.timestamp - at > o.maxPriceAge) revert StalePrice(at);
    }

    /// @dev Prices are currency1 per currency0. A stop selling currency0, and a buy of
    ///      currency0 (paying currency1), fire when that price is at or below the trigger. The
    ///      mirrored cases (stop selling currency1, buy of currency1) fire at or above it.
    function _crossed(Order memory o, uint256 px) internal pure returns (bool) {
        bool below = (o.kind == Kind.STOP_LOSS) == o.zeroForOne;
        return below ? px <= o.triggerPx : px >= o.triggerPx;
    }

    /// @dev Output implied by the source price, raw units of the output token.
    ///      Audit L-1: the decimals factor is applied to the amount (a < 2^127 and the factor
    ///      <= 1e36, so the product fits), never to the price, which is unbounded. Only a result
    ///      that itself exceeds 256 bits still reverts (inside mulDiv).
    function _fairOut(Order memory o, uint256 px) internal pure returns (uint256) {
        uint256 a = o.amountIn;
        uint8 d0 = o.decimals0;
        uint8 d1 = o.decimals1;
        if (o.zeroForOne) {
            // a * px * 10^d1 / (1e18 * 10^d0)
            return d1 >= d0
                ? Math.mulDiv(a * 10 ** (d1 - d0), px, 1e18)
                : Math.mulDiv(a, px, 1e18 * 10 ** (d0 - d1));
        }
        // a * 1e18 * 10^d0 / (px * 10^d1)
        if (d0 >= d1) return Math.mulDiv(a, 1e18 * 10 ** (d0 - d1), px);
        uint256 f = 10 ** (d1 - d0);
        // px * f above 2^256: the fair output is below one raw unit
        if (px > type(uint256).max / f) return 0;
        return Math.mulDiv(a, 1e18, px * f);
    }

    function _tokenIn(Order memory o) internal pure returns (address) {
        return Currency.unwrap(o.zeroForOne ? o.key.currency0 : o.key.currency1);
    }

    /// @dev Return an order's input to `to` (the owner, or the address the owner named in
    ///      `cancelTo`). Caller has already closed the order.
    function _release(Order storage o, address to) internal returns (address token, uint256 amt) {
        token = Currency.unwrap(o.zeroForOne ? o.key.currency0 : o.key.currency1);
        amt = o.amountIn;
        escrowed[token] -= amt;
        if (token == address(0)) {
            (bool ok,) = to.call{value: amt}("");
            if (!ok) revert SendFailed();
        } else {
            IERC20(token).safeTransfer(to, amt);
        }
    }

    function _decimals(Currency c) internal view returns (uint8) {
        if (c.isAddressZero()) return 18;
        (bool ok, bytes memory r) = Currency.unwrap(c).staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || r.length < 32) revert BadParams();
        uint256 d = abi.decode(r, (uint256));
        if (d > 36) revert BadParams();
        return uint8(d);
    }
}
