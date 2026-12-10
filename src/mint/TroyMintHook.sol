// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {BaseHook} from "../hooks/BaseHook.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

/// @notice Price source: the Troy Oracle (PoseidonFeed). 1e8 USD, 0 once the tick is stale.
interface IMintFeed {
    function markPx(uint32 asset) external view returns (uint64);
}

/// @notice The issuer's token. Only its minter (this hook) can mint or burn.
interface IMintToken {
    function minter() external view returns (address);
    function issuer() external view returns (address);
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    function totalSupply() external view returns (uint256);
    function decimals() external view returns (uint8);
}

/// @notice The issuer's vault. Holds its float as ERC-6909 quote claims inside the PoolManager
///         and makes this hook an operator, so a sell can pay out of it inside the swap.
interface IMintVault {
    function hook() external view returns (address);
    function issuer() external view returns (address);
    function quote() external view returns (address);
}

/// @title TroyMintHook
/// @notice The Troy Mint engine. A Uniswap v4 pool of ISSUER TOKEN / QUOTE (e.g. eNVDA / USDC)
///         with no liquidity providers: every swap mints or burns the issuer's token at the
///         Troy Oracle price plus a spread, against the issuer's vault.
///           - buy:  the trader pays quote, the hook mints the token. Quote goes to the vault.
///           - sell: the trader gives the token, the hook burns it. The vault pays the quote.
///         The spread is tighter while the US market is open and wider when it is closed.
///         Troy keeps a fixed share of every spread; the issuer keeps the rest.
///         Every mint and burn emits an event the issuer's hedger follows on Hyperliquid.
/// @dev Troy never holds the market risk: the issuer funds the vault and hedges. Swaps revert
///      on a stale price, a paused market or a breached cap, so nobody can trade on a bad quote.
///      Custom-curve accounting: beforeSwap returns a delta that takes the whole swap, so the
///      pool's own curve never runs and the pool never holds liquidity. Inside a swap the
///      trader has not paid yet, so the hook never `take`s real tokens: input is booked as
///      ERC-6909 claims (quote to the vault and the treasury, sold tokens to the hook, burned
///      later by `sweep`), and a sell's output is paid by burning the vault's quote claims.
contract TroyMintHook is BaseHook, IUnlockCallback {
    using PoolIdLibrary for PoolKey;

    struct Market {
        IMintVault vault;
        IMintToken token;
        uint32 asset;           // Troy Oracle asset id (e.g. 110002 = xyz:NVDA)
        bool tokenIs0;          // the issuer token is currency0
        uint8 tokenDec;
        uint8 quoteDec;
        uint16 openBps;         // spread while the US market is open
        uint16 closedBps;       // spread at night, on weekends
        bool paused;
        bool set;
        uint128 maxSwapQuote;   // largest single swap, quote units at mark
        uint128 maxBlockQuote;  // all swaps in one block, quote units at mark
        uint128 maxSupply;      // token units outstanding
    }

    struct BlockUse {
        uint64 blk;
        uint128 used;
    }

    uint16 public constant MAX_SPREAD_BPS = 500;  // 5%
    uint16 public constant MAX_TROY_CUT_BPS = 5000; // Troy never takes more than half the spread

    IMintFeed public immutable feed;
    address public owner;     // Troy: cut, treasury, schedule, emergency pause
    address public treasury;
    uint16 public troyCutBps = 2000; // 20% of every spread
    uint16 public openMin = 870;     // 14:30 UTC, NYSE open in winter (owner moves it for DST)
    uint16 public closeMin = 1260;   // 21:00 UTC

    mapping(PoolId => Market) public markets;
    mapping(PoolId => BlockUse) public blockUse;
    mapping(address => uint256) public pendingBurn; // sold tokens held as claims, burned by sweep
    /// @notice A token backs exactly one market, registered by the token's issuer.
    mapping(address => bool) public tokenRegistered;

    event MarketRegistered(PoolId indexed id, address indexed issuer, address token, address vault, uint32 asset);
    event MarketParams(PoolId indexed id, uint16 openBps, uint16 closedBps, uint128 maxSwapQuote, uint128 maxBlockQuote, uint128 maxSupply);
    event Paused(PoolId indexed id, bool paused, address by);
    /// @notice The hedger's feed: what was minted or burned, at what mark, for how much quote.
    event Minted(PoolId indexed id, address indexed trader, uint256 tokens, uint256 quotePaid, uint64 mark, uint16 spreadBps, uint256 troyCut);
    event Burned(PoolId indexed id, address indexed trader, uint256 tokens, uint256 quoteOut, uint64 mark, uint16 spreadBps, uint256 troyCut);
    event Swept(address indexed token, uint256 amount);
    event TroyParams(address treasury, uint16 troyCutBps, uint16 openMin, uint16 closeMin);
    event OwnerSet(address owner);

    error NotOwner();
    error NotIssuer();
    error BadMarket();
    error NotRegistered();
    error NoLiquidity();
    error StalePrice();
    error MarketPaused();
    error SwapTooLarge();
    error BlockCapHit();
    error SupplyCapHit();
    error ZeroAmount();

    constructor(IPoolManager _pm, IMintFeed _feed, address _owner, address _treasury) BaseHook(_pm) {
        feed = _feed;
        owner = _owner;
        treasury = _treasury;
        emit OwnerSet(_owner);
        emit TroyParams(_treasury, troyCutBps, openMin, closeMin);
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeAddLiquidity = true;
        p.beforeSwap = true;
        p.beforeSwapReturnDelta = true;
    }

    // ---------------------------------------------------------------- issuers

    /// @notice An issuer registers a market before initialising its pool. The token's minter
    ///         must be this hook, the vault must point at this hook and name the caller as its
    ///         issuer, the token must name the caller as its issuer, the token must not back
    ///         any other market, and the vault's quote must be the pool's other currency.
    /// @notice What an issuer sets for its market.
    struct Params {
        uint32 asset;          // Troy Oracle asset id
        uint16 openBps;        // spread while the US market is open
        uint16 closedBps;      // spread when it is closed
        uint128 maxSwapQuote;  // 0 = no cap
        uint128 maxBlockQuote; // 0 = no cap
        uint128 maxSupply;     // 0 = no cap
    }

    function register(PoolKey calldata key, IMintVault vault, IMintToken token, Params calldata p) external {
        PoolId id = key.toId();
        if (markets[id].set || address(key.hooks) != address(this)) revert BadMarket();
        if (
            token.minter() != address(this) || token.issuer() != msg.sender || tokenRegistered[address(token)]
                || vault.hook() != address(this) || vault.issuer() != msg.sender
        ) revert BadMarket();
        tokenRegistered[address(token)] = true;
        bool tokenIs0 = _checkPair(key, address(token), vault.quote());
        _checkParams(p.openBps, p.closedBps);
        Market storage m = markets[id];
        m.vault = vault;
        m.token = token;
        m.asset = p.asset;
        m.tokenIs0 = tokenIs0;
        m.tokenDec = token.decimals();
        m.quoteDec = _decimals(vault.quote());
        (m.openBps, m.closedBps, m.maxSwapQuote, m.maxBlockQuote, m.maxSupply) =
            (p.openBps, p.closedBps, p.maxSwapQuote, p.maxBlockQuote, p.maxSupply);
        m.set = true;
        emit MarketRegistered(id, msg.sender, address(token), address(vault), p.asset);
        emit MarketParams(id, p.openBps, p.closedBps, p.maxSwapQuote, p.maxBlockQuote, p.maxSupply);
    }

    /// @dev The pool must pair exactly the token and the vault's ERC-20 quote.
    function _checkPair(PoolKey calldata key, address t, address q) internal pure returns (bool tokenIs0) {
        if (q == address(0)) revert BadMarket();
        address c0 = Currency.unwrap(key.currency0);
        address c1 = Currency.unwrap(key.currency1);
        if (c0 == t && c1 == q) return true;
        if (c0 == q && c1 == t) return false;
        revert BadMarket();
    }

    function _decimals(address q) internal view returns (uint8) {
        (bool ok, bytes memory r) = q.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || r.length < 32) revert BadMarket();
        return abi.decode(r, (uint8));
    }

    /// @notice The issuer tunes spreads and caps (spreads bounded by MAX_SPREAD_BPS).
    function setParams(PoolKey calldata key, uint16 openBps, uint16 closedBps, uint128 maxSwapQuote, uint128 maxBlockQuote, uint128 maxSupply)
        external
    {
        PoolId id = key.toId();
        Market storage m = markets[id];
        if (!m.set) revert NotRegistered();
        if (m.vault.issuer() != msg.sender) revert NotIssuer();
        _checkParams(openBps, closedBps);
        (m.openBps, m.closedBps, m.maxSwapQuote, m.maxBlockQuote, m.maxSupply) =
            (openBps, closedBps, maxSwapQuote, maxBlockQuote, maxSupply);
        emit MarketParams(id, openBps, closedBps, maxSwapQuote, maxBlockQuote, maxSupply);
    }

    /// @notice The issuer, or Troy in an emergency, pauses or resumes a market.
    function setPaused(PoolKey calldata key, bool p) external {
        PoolId id = key.toId();
        Market storage m = markets[id];
        if (!m.set) revert NotRegistered();
        if (msg.sender != owner && msg.sender != m.vault.issuer()) revert NotIssuer();
        m.paused = p;
        emit Paused(id, p, msg.sender);
    }

    function _checkParams(uint16 openBps, uint16 closedBps) internal pure {
        if (openBps == 0 || openBps > MAX_SPREAD_BPS || closedBps < openBps || closedBps > MAX_SPREAD_BPS) {
            revert BadMarket();
        }
    }

    // ------------------------------------------------------------------ pool

    function beforeInitialize(address, PoolKey calldata key, uint160) external view override onlyPoolManager returns (bytes4) {
        if (!markets[key.toId()].set) revert NotRegistered();
        return BaseHook.beforeInitialize.selector;
    }

    /// @dev The vault is the liquidity. Nobody adds a position to this pool.
    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        revert NoLiquidity();
    }

    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        int128 unspecified = _swap(key.toId(), params);
        // the hook takes the whole swap: specified side cancelled, unspecified side provided
        return (BaseHook.beforeSwap.selector, toBeforeSwapDelta(int128(-params.amountSpecified), unspecified), 0);
    }

    struct Trade {
        bool buy;
        bool exactIn;
        uint16 spread;
        uint64 mark;
        uint256 tokens;
        uint256 quoteAmt;
        uint256 cut;
    }

    function _swap(PoolId id, SwapParams calldata params) internal returns (int128) {
        Market memory m = markets[id];
        if (!m.set) revert NotRegistered();
        if (m.paused) revert MarketPaused();
        if (params.amountSpecified == 0) revert ZeroAmount();
        Trade memory t;
        t.mark = feed.markPx(m.asset);
        if (t.mark == 0) revert StalePrice();
        t.spread = isOpen(block.timestamp) ? m.openBps : m.closedBps;
        t.exactIn = params.amountSpecified < 0;
        // input currency is currency0 when zeroForOne; the trader buys when the input is the quote
        t.buy = params.zeroForOne != m.tokenIs0;
        _size(m, t, t.exactIn ? uint256(-params.amountSpecified) : uint256(params.amountSpecified));

        uint256 mid = _toQuote(m, t.tokens, t.mark, 10_000, false); // notional at mark
        _checkCaps(id, m, mid, t.buy ? t.tokens : 0);
        uint256 spreadAmt = t.buy ? t.quoteAmt - _min(mid, t.quoteAmt) : mid - _min(mid, t.quoteAmt);
        t.cut = (spreadAmt * troyCutBps) / 10_000;

        if (t.buy) _settleBuy(id, m, t);
        else _settleSell(id, m, t);

        return t.exactIn
            ? -int128(int256(t.buy ? t.tokens : t.quoteAmt)) // hook owes the output
            : int128(int256(t.buy ? t.quoteAmt : t.tokens)); // hook is owed the input
    }

    /// @dev Fills t.tokens and t.quoteAmt. Buys pay mark * (1 + s), sells receive mark * (1 - s);
    ///      every rounding favours the vault.
    function _size(Market memory m, Trade memory t, uint256 amt) internal pure {
        if (t.buy) {
            if (t.exactIn) { t.quoteAmt = amt; t.tokens = _toToken(m, amt, t.mark, 10_000 + t.spread, false); }
            else { t.tokens = amt; t.quoteAmt = _toQuote(m, amt, t.mark, 10_000 + t.spread, true); }
        } else {
            if (t.exactIn) { t.tokens = amt; t.quoteAmt = _toQuote(m, amt, t.mark, 10_000 - t.spread, false); }
            else { t.quoteAmt = amt; t.tokens = _toToken(m, amt, t.mark, 10_000 - t.spread, true); }
        }
        if (t.tokens == 0 || t.quoteAmt == 0) revert ZeroAmount();
    }

    function _settleBuy(PoolId id, Market memory m, Trade memory t) internal {
        uint256 qid = Currency.wrap(m.vault.quote()).toId();
        // quote in, booked as claims: Troy's cut to the treasury, the rest to the vault
        if (t.cut > 0) poolManager.mint(treasury, qid, t.cut);
        poolManager.mint(address(m.vault), qid, t.quoteAmt - t.cut);
        // token out: minted straight into the PoolManager
        Currency token = Currency.wrap(address(m.token));
        poolManager.sync(token);
        m.token.mint(address(poolManager), t.tokens);
        poolManager.settle();
        emit Minted(id, tx.origin, t.tokens, t.quoteAmt, t.mark, t.spread, t.cut);
    }

    function _settleSell(PoolId id, Market memory m, Trade memory t) internal {
        uint256 qid = Currency.wrap(m.vault.quote()).toId();
        // token in, booked as the hook's claims and burned by sweep()
        poolManager.mint(address(this), Currency.wrap(address(m.token)).toId(), t.tokens);
        pendingBurn[address(m.token)] += t.tokens;
        // quote out: burn the vault's claims (the hook is its operator); Troy's cut moves as claims
        poolManager.burn(address(m.vault), qid, t.quoteAmt);
        if (t.cut > 0) poolManager.transferFrom(address(m.vault), treasury, qid, t.cut);
        emit Burned(id, tx.origin, t.tokens, t.quoteAmt, t.mark, t.spread, t.cut);
    }

    function _checkCaps(PoolId id, Market memory m, uint256 mid, uint256 minted) internal {
        if (m.maxSwapQuote != 0 && mid > m.maxSwapQuote) revert SwapTooLarge();
        if (m.maxBlockQuote != 0) {
            BlockUse memory u = blockUse[id];
            uint256 used = (u.blk == block.number ? u.used : 0) + mid;
            if (used > m.maxBlockQuote) revert BlockCapHit();
            blockUse[id] = BlockUse(uint64(block.number), uint128(used));
        }
        if (minted != 0 && m.maxSupply != 0 && outstanding(m.token) + minted > m.maxSupply) revert SupplyCapHit();
    }

    // ----------------------------------------------------------------- math

    /// @dev quote = tokens * mark * factor / 1e4, rescaled from (token decimals, 1e8 price) to quote decimals
    function _toQuote(Market memory m, uint256 tokens, uint64 mark, uint256 factor, bool up) internal pure returns (uint256) {
        uint256 num = uint256(mark) * factor * (10 ** m.quoteDec);
        uint256 den = 1e8 * 1e4 * (10 ** m.tokenDec);
        return up ? FullMath.mulDivRoundingUp(tokens, num, den) : FullMath.mulDiv(tokens, num, den);
    }

    /// @dev tokens = quote / (mark * factor / 1e4), same rescaling
    function _toToken(Market memory m, uint256 q, uint64 mark, uint256 factor, bool up) internal pure returns (uint256) {
        uint256 num = 1e8 * 1e4 * (10 ** m.tokenDec);
        uint256 den = uint256(mark) * factor * (10 ** m.quoteDec);
        return up ? FullMath.mulDivRoundingUp(q, num, den) : FullMath.mulDiv(q, num, den);
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    // ----------------------------------------------------------------- burns

    /// @notice Burns tokens sold into the engine. Anyone can call it; supply caps already
    ///         count these as gone (see outstanding).
    function sweep(address token) external {
        uint256 amt = pendingBurn[token];
        if (amt == 0) return;
        poolManager.unlock(abi.encode(token, amt));
    }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (address token, uint256 amt) = abi.decode(data, (address, uint256));
        pendingBurn[token] -= amt;
        Currency c = Currency.wrap(token);
        poolManager.burn(address(this), c.toId(), amt);
        poolManager.take(c, address(this), amt);
        IMintToken(token).burn(address(this), amt);
        emit Swept(token, amt);
        return "";
    }

    /// @notice Tokens held by people: total supply minus sold tokens waiting for sweep.
    function outstanding(IMintToken token) public view returns (uint256) {
        return token.totalSupply() - pendingBurn[address(token)];
    }

    // ----------------------------------------------------------------- views

    /// @notice Whether the US cash session is open (Mon–Fri, openMin..closeMin UTC). Holidays are
    ///         not modelled: on a holiday the market simply quotes the tighter spread.
    function isOpen(uint256 ts) public view returns (bool) {
        uint256 day = (ts / 86_400 + 4) % 7; // 0 = Sunday (1970-01-01 was a Thursday)
        if (day == 0 || day == 6) return false;
        uint256 minute = (ts % 86_400) / 60;
        return minute >= openMin && minute < closeMin;
    }

    /// @notice What a trade would get right now, for front ends and routers.
    /// @param buy true = pay quote, receive the token
    /// @param exactIn true = `amount` is the input
    /// @return out the other side of the trade, spreadBps the spread applied, mark the oracle price
    function quote(PoolKey calldata key, bool buy, bool exactIn, uint256 amount)
        external
        view
        returns (uint256 out, uint16 spreadBps, uint64 mark)
    {
        Market memory m = markets[key.toId()];
        if (!m.set) revert NotRegistered();
        mark = feed.markPx(m.asset);
        if (mark == 0) revert StalePrice();
        spreadBps = isOpen(block.timestamp) ? m.openBps : m.closedBps;
        if (buy) out = exactIn ? _toToken(m, amount, mark, 10_000 + spreadBps, false) : _toQuote(m, amount, mark, 10_000 + spreadBps, true);
        else out = exactIn ? _toQuote(m, amount, mark, 10_000 - spreadBps, false) : _toToken(m, amount, mark, 10_000 - spreadBps, true);
    }

    // ----------------------------------------------------------------- Troy

    function setTroy(address _treasury, uint16 _cutBps, uint16 _openMin, uint16 _closeMin) external {
        if (msg.sender != owner) revert NotOwner();
        if (_cutBps > MAX_TROY_CUT_BPS || _openMin >= _closeMin || _closeMin > 1440 || _treasury == address(0)) revert BadMarket();
        (treasury, troyCutBps, openMin, closeMin) = (_treasury, _cutBps, _openMin, _closeMin);
        emit TroyParams(_treasury, _cutBps, _openMin, _closeMin);
    }

    function setOwner(address o) external {
        if (msg.sender != owner) revert NotOwner();
        owner = o;
        emit OwnerSet(o);
    }
}
