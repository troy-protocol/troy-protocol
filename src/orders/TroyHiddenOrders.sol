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

/// @title TroyHiddenOrders
/// @notice Troy Orders with the trigger kept off the chain until the fill: stop-loss, limit-buy
///         and dip-bid orders whose trigger price, kind (and so the trigger's direction, above or
///         below the market) and max slippage are stored only as a salted hash. Stops nobody
///         can see cannot be hunted.
/// @dev Same escrow, swap, fee and price-source core as TroyOrders (0x0b70...6c9c), with every
///      audit fix kept: capped/dense TWAP and oracle adapters (unchanged, reused), keeper
///      `minOutFloor`, `cancelTo`, fee snapshot with a 50 bps hard cap, per-token `maxOrderIn`
///      caps, transient reentrancy guard on every entry point, all-or-nothing fills.
///
///      Public at placement: owner, pool, direction (input token), amount, price source and its
///      params, max price age, expiry, the source price at placement, the commitment and an
///      opaque ciphertext. Hidden until `execute`: trigger price, kind, max slippage, salt.
///
///      Trust model, in one line: hidden from the chain, not from the filler. The secret is
///      encrypted client-side to `keeperEncryptionKey` and emitted in `OrderPlaced`; the keeper
///      decrypts it (it has to, to know when to fill). The contract never decrypts anything; it
///      checks the revealed secret against the commitment, so the keeper cannot change the
///      user's terms, only choose the moment. Once `execute` is sent (successful or not) the
///      reveal is public in its calldata.
contract TroyHiddenOrders is IUnlockCallback, ReentrancyGuardTransient, Ownable2Step {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    // ------------------------------------------------------------------ types

    /// @dev Same values and meaning as TroyOrders.Kind. Never stored, only revealed.
    enum Kind {
        STOP_LOSS, // sell the input when its price falls to the trigger
        LIMIT_BUY, // buy the output when its price is at or below the trigger
        DIP_BID // LIMIT_BUY that must have rested below the price at placement
    }

    enum Status {
        None,
        Open,
        Filled,
        Cancelled,
        Expired
    }

    /// @notice The public part of an order, as the owner submits it.
    struct PlaceParams {
        PoolKey key;
        bool zeroForOne; // true: sell currency0 for currency1
        uint128 amountIn;
        IPriceSource source;
        bytes32 sourceParams;
        uint32 maxPriceAge; // seconds; a source price older than this is refused
        uint40 expiry; // unix seconds; no fills after it
    }

    /// @notice The secret part. `triggerPx` in the source unit (currency1 per currency0,
    ///         decimals-adjusted, 1e18). `salt`: 32 bytes from a CSPRNG, fresh for every order.
    struct Reveal {
        uint256 triggerPx;
        uint8 kind; // Kind
        uint16 maxSlippageBps; // vs the source-implied output, after the protocol fee
        bytes32 salt;
    }

    struct Order {
        address owner;
        Status status;
        bool zeroForOne;
        uint8 decimals0;
        uint8 decimals1;
        uint16 feeBps; // snapshot at placement
        uint32 maxPriceAge;
        uint40 expiry;
        uint128 amountIn;
        uint256 placePx; // source price at placement, 0 if the source did not answer then
        bytes32 commitment;
        IPriceSource source;
        bytes32 sourceParams;
        PoolKey key;
    }

    // ------------------------------------------------------------ constants

    uint16 public constant MAX_FEE_BPS = 50;
    uint16 public constant DEFAULT_FEE_BPS = 10;
    uint16 public constant MAX_SLIPPAGE_BPS = 3000;
    uint32 public constant MAX_PRICE_AGE = 300;
    /// @notice Largest accepted ciphertext (bounds log gas; the v1 envelope is 189 bytes).
    uint256 public constant MAX_CIPHERTEXT = 1024;
    uint256 public constant MAX_KEY_LENGTH = 128;
    /// @notice Domain tag of the commitment (see `commitmentOf`).
    bytes32 public constant COMMIT_TAG = keccak256("TroyHiddenOrders.v1.commitment");

    // ---------------------------------------------------------------- storage

    IPoolManager public immutable pm;

    uint16 public feeBps = DEFAULT_FEE_BPS;
    address public feeRecipient;
    uint256 public nextId = 1;
    /// @notice Public key the app encrypts each order's secret to (e.g. 32-byte X25519).
    bytes public keeperEncryptionKey;

    mapping(address => bool) public isKeeper;
    mapping(IPriceSource => bool) public isSource;
    /// @notice Sum of open orders' input per token (address(0) = native HYPE).
    mapping(address token => uint256) public escrowed;
    /// @notice Guarded launch: largest `amountIn` a NEW order may escrow, per input token. 0 = no cap.
    mapping(address token => uint256) public maxOrderIn;
    /// @notice A commitment can be placed once per owner (catches a retried place with the same salt).
    mapping(address owner => mapping(bytes32 commitment => bool)) public commitmentUsed;

    mapping(uint256 id => Order) internal _orders;

    // ----------------------------------------------------------------- events

    event OrderPlaced(
        uint256 indexed id, address indexed owner, PoolId indexed poolId, Order order, bytes ciphertext
    );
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
    /// @notice The secret of a filled order (it is in the fill's calldata anyway).
    event SecretRevealed(uint256 indexed id, uint256 triggerPx, uint8 kind, uint16 maxSlippageBps);
    event RefundRedirected(uint256 indexed id, address indexed to);
    event KeeperSet(address indexed keeper, bool allowed);
    event SourceSet(address indexed source, bool allowed);
    event FeeSet(uint16 feeBps);
    event FeeRecipientSet(address indexed recipient);
    event MaxOrderInSet(address indexed token, uint256 cap);
    event KeeperEncryptionKeySet(bytes key);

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
    error AlreadyTriggered(uint256 placePx, uint256 triggerPx);
    error FeeOnTransfer();
    error PartialFill(uint256 paid);
    error BelowMinOut(uint256 out, uint256 minOut);
    error SendFailed();
    error AboveCap(uint256 amountIn, uint256 cap);
    error BadReveal();
    error BadSecret();
    error CommitmentReused();
    error NoPlacePrice();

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

    /// @notice Publish the key new orders are encrypted to. Open orders keep the key they were
    ///         encrypted to: the keeper must keep old private keys until those orders close.
    function setKeeperEncryptionKey(bytes calldata key) external onlyOwner {
        if (key.length == 0 || key.length > MAX_KEY_LENGTH) revert BadParams();
        keeperEncryptionKey = key;
        emit KeeperEncryptionKeySet(key);
    }

    // ================================================================ owner

    /// @notice Place a hidden order and escrow its input. Native HYPE: send `amountIn` as value.
    /// @param commitment `commitmentOf(msg.sender, p, secret)`, computed client-side
    /// @param ciphertext the secret encrypted to `keeperEncryptionKey` (opaque here, only emitted)
    function place(PlaceParams calldata p, bytes32 commitment, bytes calldata ciphertext)
        external
        payable
        nonReentrant
        returns (uint256 id)
    {
        if (p.amountIn == 0 || p.amountIn > uint128(type(int128).max)) revert BadAmount();
        if (!isSource[p.source]) revert SourceNotAllowed();
        if (p.maxPriceAge == 0 || p.maxPriceAge > MAX_PRICE_AGE || p.expiry <= block.timestamp) revert BadParams();
        if (commitment == bytes32(0) || ciphertext.length > MAX_CIPHERTEXT) revert BadParams();
        if (commitmentUsed[msg.sender][commitment]) revert CommitmentReused();
        commitmentUsed[msg.sender][commitment] = true;

        Order memory o;
        o.owner = msg.sender;
        o.status = Status.Open;
        o.zeroForOne = p.zeroForOne;
        o.decimals0 = _decimals(p.key.currency0);
        o.decimals1 = _decimals(p.key.currency1);
        o.feeBps = feeBps;
        o.maxPriceAge = p.maxPriceAge;
        o.expiry = p.expiry;
        o.amountIn = p.amountIn;
        o.commitment = commitment;
        o.source = p.source;
        o.sourceParams = p.sourceParams;
        o.key = p.key;
        // Read for every order, not only dip bids, so that reading it says nothing about the
        // kind. Lets `execute` refuse a dip bid that would have filled at placement.
        o.placePx = _tryPrice(o);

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
        emit OrderPlaced(id, msg.sender, p.key.toId(), o, ciphertext);
    }

    /// @notice Cancel an open order and get the full input back. Owner only, any time. Needs no
    ///         reveal: the secret never goes on chain.
    function cancel(uint256 id) external nonReentrant {
        _cancel(id, msg.sender);
    }

    /// @notice `cancel`, with the refund sent to `to` instead of the owner. Owner only.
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

    /// @notice Fill an open order with its revealed secret, once the revealed trigger is crossed
    ///         on the order's price source. Approved keeper or the order's owner. Output goes to
    ///         the order's owner only. The fill must meet the higher of the order's minOut and
    ///         `minOutFloor` (pass the output just simulated, less a small tolerance).
    /// @dev The reveal is public in calldata from the moment the transaction is broadcast,
    ///      whether it succeeds or reverts. Send only after a local simulation succeeds.
    function execute(uint256 id, Reveal calldata r, uint256 minOutFloor)
        external
        nonReentrant
        returns (uint256 out)
    {
        Order storage s = _orders[id];
        Order memory o = s;
        if (o.status != Status.Open) revert NotOpen();
        if (!isKeeper[msg.sender] && msg.sender != o.owner) revert NotKeeper();
        if (block.timestamp > o.expiry) revert Expired();
        if (_commitment(o, r) != o.commitment) revert BadReveal();
        _checkSecret(r);

        uint256 px = _price(o);
        Kind kind = Kind(r.kind);
        if (!_crossed(kind, o.zeroForOne, r.triggerPx, px)) revert NotTriggered(px, r.triggerPx);
        if (kind == Kind.DIP_BID) {
            // a dip bid must have rested: refuse one that was already crossed when placed
            if (o.placePx == 0) revert NoPlacePrice();
            if (_crossed(kind, o.zeroForOne, r.triggerPx, o.placePx)) revert AlreadyTriggered(o.placePx, r.triggerPx);
        }
        uint256 minOut = Math.mulDiv(_fairOut(o, px), 10_000 - r.maxSlippageBps, 10_000);
        uint256 bound = minOutFloor > minOut ? minOutFloor : minOut;

        // effects before the swap
        s.status = Status.Filled;
        escrowed[_tokenIn(o)] -= o.amountIn;

        (uint256 gross, uint256 fee) = abi.decode(
            pm.unlock(abi.encode(o.key, o.zeroForOne, uint256(o.amountIn), o.owner, feeRecipient, o.feeBps)),
            (uint256, uint256)
        );
        out = gross - fee;
        if (out < bound) revert BelowMinOut(out, bound);
        _emitFilled(id, o, r, out, fee, px, minOut);
    }

    function _emitFilled(uint256 id, Order memory o, Reveal calldata r, uint256 out, uint256 fee, uint256 px, uint256 minOut)
        internal
    {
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
        emit SecretRevealed(id, r.triggerPx, r.kind, r.maxSlippageBps);
    }

    // ======================================================== v4 callback

    /// @inheritdoc IUnlockCallback
    /// @dev Only reachable inside `execute` (PoolManager caller + reentrancy flag set).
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

    /// @notice The commitment `place` expects: binds the secret to the owner, this chain, this
    ///         contract and every public field of the order.
    /// @dev Calling this through a third-party RPC shows the secret to that RPC. Apps and
    ///      keepers compute it locally (scripts/hidden-orders/); this is for tests and audits.
    function commitmentOf(address owner_, PlaceParams calldata p, Reveal calldata r) external view returns (bytes32) {
        return _hash(owner_, p, r);
    }

    /// @notice The order's source price after the freshness check. Needs no secret: a keeper
    ///         compares it with the decrypted trigger off chain. Reverts like execute would.
    function priceOf(uint256 id) external view returns (uint256) {
        return _price(_orders[id]);
    }

    // ============================================================ internal

    /// @dev keccak256(abi.encode(COMMIT_TAG, chainid, this, owner, keccak256(abi.encode(p)), r)).
    ///      Both structs are static, so they encode inline, field by field.
    function _hash(address owner_, PlaceParams memory p, Reveal calldata r) internal view returns (bytes32) {
        return keccak256(abi.encode(COMMIT_TAG, block.chainid, address(this), owner_, keccak256(abi.encode(p)), r));
    }

    function _commitment(Order memory o, Reveal calldata r) internal view returns (bytes32) {
        return _hash(
            o.owner, PlaceParams(o.key, o.zeroForOne, o.amountIn, o.source, o.sourceParams, o.maxPriceAge, o.expiry), r
        );
    }

    /// @dev Checks TroyOrders makes at placement, made here at reveal instead. An order whose
    ///      secret fails them can never fill; its owner cancels it.
    function _checkSecret(Reveal calldata r) internal pure {
        if (r.salt == bytes32(0) || r.triggerPx == 0 || r.kind > uint8(Kind.DIP_BID) || r.maxSlippageBps > MAX_SLIPPAGE_BPS)
        {
            revert BadSecret();
        }
    }

    /// @dev Source price, refusing a stale or future reading.
    function _price(Order memory o) internal view returns (uint256 px) {
        uint256 at;
        (px, at) = o.source.price(o.key, o.sourceParams);
        if (px == 0) revert BadParams();
        if (at > block.timestamp || block.timestamp - at > o.maxPriceAge) revert StalePrice(at);
    }

    /// @dev `_price` that returns 0 instead of reverting (placement must not depend on it).
    function _tryPrice(Order memory o) internal view returns (uint256) {
        try o.source.price(o.key, o.sourceParams) returns (uint256 px, uint256 at) {
            if (px == 0 || at > block.timestamp || block.timestamp - at > o.maxPriceAge) return 0;
            return px;
        } catch {
            return 0;
        }
    }

    /// @dev Same rule as TroyOrders: "at or below" when (kind == STOP_LOSS) == zeroForOne.
    function _crossed(Kind kind, bool zeroForOne, uint256 trigger, uint256 px) internal pure returns (bool) {
        bool below = (kind == Kind.STOP_LOSS) == zeroForOne;
        return below ? px <= trigger : px >= trigger;
    }

    /// @dev Output implied by the source price, raw units of the output token (TroyOrders, audit L-1).
    function _fairOut(Order memory o, uint256 px) internal pure returns (uint256) {
        uint256 a = o.amountIn;
        uint8 d0 = o.decimals0;
        uint8 d1 = o.decimals1;
        if (o.zeroForOne) {
            return d1 >= d0
                ? Math.mulDiv(a * 10 ** (d1 - d0), px, 1e18)
                : Math.mulDiv(a, px, 1e18 * 10 ** (d0 - d1));
        }
        if (d0 >= d1) return Math.mulDiv(a, 1e18 * 10 ** (d0 - d1), px);
        uint256 f = 10 ** (d1 - d0);
        if (px > type(uint256).max / f) return 0;
        return Math.mulDiv(a, 1e18, px * f);
    }

    function _tokenIn(Order memory o) internal pure returns (address) {
        return Currency.unwrap(o.zeroForOne ? o.key.currency0 : o.key.currency1);
    }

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
