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
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TroyMintFactory, MintPoolTerms} from "./TroyMintFactory.sol";

/// @notice Price source: the Troy Oracle (PoseidonFeed). 1e8 USD, 0 when there is no price.
interface IMintFeed {
    function markPx(uint32 asset) external view returns (uint64);
}

/// @notice A market's token. Only its minter (this hook) can mint or burn.
interface IMintToken {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    function totalSupply() external view returns (uint256);
    function decimals() external view returns (uint8);
}

/// @notice A market's vault. Holds the float as ERC-6909 quote claims inside the PoolManager
///         and makes this hook an operator, so a sell can pay out of it inside the swap.
///         A public pool also keeps its own count of the float and is told about every swap.
interface IMintVault {
    function onBuy(uint256 quoteIn, uint256 liabilityAfter) external;
    function onSell(uint256 quoteOut) external;
}

/// @title TroyMintHook
/// @notice The Troy Mint engine. A Uniswap v4 pool of MARKET TOKEN / QUOTE (e.g. eNVDA / USDC)
///         with no liquidity providers: every swap mints or burns the market's token at the
///         Troy Oracle price plus a spread, against the market's vault.
///           - buy:  the trader pays quote, the hook mints the token. Quote goes to the vault.
///           - sell: the trader gives the token, the hook burns it. The vault pays the quote.
///         The spread is tighter while the US market is open and wider when it is closed.
///         Troy keeps a set share of every spread; the vault keeps the rest.
///         Every mint and burn emits an event the issuer's hedger follows on Hyperliquid.
///
///         Markets are created here and nowhere else. createPoolMarket / createVaultMarket take
///         parameters only: the hook has its own factory deploy a new token and a new vault,
///         wired to this hook, its PoolManager and its feed, records the market and initialises
///         the v4 pool in the same transaction. No function takes the address of a token or a
///         vault, so every contract a market runs on is one this hook deployed. Who may create
///         a market, which quote tokens and which oracle assets it may use are lists kept by
///         the Troy owner.
/// @dev Swaps revert when there is no price. A paused market and the caps stop buys only: a
///      holder can always sell while there is a price and the float covers the payout.
///      Custom-curve accounting: beforeSwap returns a delta that takes the whole swap, so the
///      pool's own curve never runs and the pool never holds liquidity. Inside a swap the
///      trader has not paid yet, so the hook never `take`s real tokens: input is booked as
///      ERC-6909 claims (quote to the vault and the treasury, sold tokens to the hook, burned
///      later by `sweep`), and a sell's output is paid by burning the vault's quote claims.
contract TroyMintHook is BaseHook, IUnlockCallback {
    using PoolIdLibrary for PoolKey;

    struct Market {
        address vault;
        uint32 asset;           // Troy Oracle asset id (e.g. 110002 = xyz:NVDA)
        bool tokenIs0;          // the market token is currency0
        uint8 tokenDec;
        uint8 quoteDec;
        uint16 openBps;         // spread while the US market is open
        uint16 closedBps;       // spread at night, on weekends
        bool paused;            // no buys; sells continue
        IMintToken token;
        bool set;
        bool pooled;            // the vault is a public pool that counts its own float
        uint128 maxSwapQuote;   // largest single buy, quote units at mark (0 = none)
        uint128 maxBlockQuote;  // all buys in one block, quote units at mark (0 = none)
        uint128 maxSupply;      // token units outstanding, never 0
    }

    /// @notice What a creator chooses for a new market. Addresses of the token and the vault
    ///         are not among it: both are deployed by the hook's factory.
    struct Listing {
        string name;            // token name, e.g. "Elysium NVDA"
        string symbol;          // token symbol, e.g. "eNVDA"
        uint32 asset;           // Troy Oracle asset id, from the owner's list
        address quote;          // quote token, from the owner's list
        uint16 openBps;
        uint16 closedBps;
        uint128 maxSwapQuote;   // 0 = no cap
        uint128 maxBlockQuote;  // 0 = no cap
        uint128 maxSupply;      // required
    }

    /// @notice A change of terms waiting for its delay.
    struct PendingParams {
        uint16 openBps;
        uint16 closedBps;
        uint40 eta;             // 0 = nothing waiting
        uint128 maxSwapQuote;
        uint128 maxBlockQuote;
        uint128 maxSupply;
    }

    struct BlockUse {
        uint64 blk;
        uint128 used;
    }

    uint16 public constant MAX_SPREAD_BPS = 500;  // 5%
    uint16 public constant MAX_TROY_CUT_BPS = 5000; // Troy never takes more than half the spread
    /// @notice A change of terms that is worse for holders or for a pool's depositors takes
    ///         effect this long after the issuer asks (see setParams).
    uint32 public constant PARAM_DELAY = 1 days;
    /// @dev Every market's v4 pool: fee 0, tick spacing 60, price 1:1 (the curve never runs).
    int24 internal constant TICK_SPACING = 60;
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    IMintFeed public immutable feed;
    /// @notice Deploys every market's token and vault. Created by this hook's constructor and
    ///         callable by this hook only.
    TroyMintFactory public immutable factory;
    address public owner;     // Troy: lists, cut, treasury, schedule, pause
    address public treasury;
    uint16 public troyCutBps = 2000; // 20% of every spread
    uint16 public openMin = 870;     // 14:30 UTC, NYSE open in winter (owner moves it for DST)
    uint16 public closeMin = 1260;   // 21:00 UTC

    mapping(PoolId => Market) internal markets;
    mapping(PoolId => PendingParams) public pendingParams;
    mapping(PoolId => BlockUse) public blockUse;
    mapping(address => uint256) public pendingBurn; // sold tokens held as claims, burned by sweep
    /// @notice The vault that backs a token's market. Set once, at creation.
    mapping(address => address) public vaultOf;
    /// @notice The issuer of a vault's market: sets its terms, pauses it, and for a plain vault
    ///         moves its float.
    mapping(address => address) public issuerOf;
    /// @notice Addresses besides the owner that may create markets.
    mapping(address => bool) public creators;
    /// @notice Quote tokens a market may use.
    mapping(address => bool) public quotes;
    /// @notice Troy Oracle asset ids a market may use.
    mapping(uint32 => bool) public assets;

    event MarketCreated(PoolId indexed id, address indexed issuer, address token, address vault, uint32 asset, address quote, bool pooled);
    event MarketParams(PoolId indexed id, uint16 openBps, uint16 closedBps, uint128 maxSwapQuote, uint128 maxBlockQuote, uint128 maxSupply);
    event ParamsQueued(PoolId indexed id, uint16 openBps, uint16 closedBps, uint128 maxSwapQuote, uint128 maxBlockQuote, uint128 maxSupply, uint256 eta);
    event Paused(PoolId indexed id, bool paused, address by);
    event IssuerSet(PoolId indexed id, address issuer);
    /// @notice The hedger's feed: what was minted or burned, at what mark, for how much quote.
    ///         `id` is the PoolId the PoolManager called this hook with, and a PoolId maps to
    ///         one token and one vault for good, so filtering on `id` is enough to follow a market.
    event Minted(PoolId indexed id, address indexed trader, uint256 tokens, uint256 quotePaid, uint64 mark, uint16 spreadBps, uint256 troyCut);
    event Burned(PoolId indexed id, address indexed trader, uint256 tokens, uint256 quoteOut, uint64 mark, uint16 spreadBps, uint256 troyCut);
    event Swept(address indexed token, uint256 amount);
    event TroyParams(address treasury, uint16 troyCutBps, uint16 openMin, uint16 closeMin);
    event OwnerSet(address owner);
    event CreatorSet(address indexed creator, bool allowed);
    event QuoteSet(address indexed quote, bool allowed);
    event AssetSet(uint32 indexed asset, bool allowed);

    error NotOwner();
    error NotIssuer();
    error NotAllowed();
    error BadMarket();
    error NotRegistered();
    error NoLiquidity();
    error StalePrice();
    error MarketPaused();
    error SwapTooLarge();
    error BlockCapHit();
    error SupplyCapHit();
    error ZeroAmount();
    error NotReady();

    constructor(IPoolManager _pm, IMintFeed _feed, address _owner, address _treasury) BaseHook(_pm) {
        feed = _feed;
        owner = _owner;
        treasury = _treasury;
        factory = new TroyMintFactory();
        emit OwnerSet(_owner);
        emit TroyParams(_treasury, troyCutBps, openMin, closeMin);
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeAddLiquidity = true;
        p.beforeSwap = true;
        p.beforeSwapReturnDelta = true;
    }

    // --------------------------------------------------------------- creation

    /// @notice Opens a market backed by a public pool anyone can fund (a TroyMintPool).
    ///         Deploys the token and the pool, records the market and initialises its v4 pool.
    ///         The caller becomes the market's issuer.
    /// @param t the pool's coverage, delay and fee, each within the pool's hard limits
    function createPoolMarket(Listing calldata l, MintPoolTerms calldata t)
        external
        returns (PoolKey memory key, address token, address pool)
    {
        return _create(l, true, t);
    }

    /// @notice Opens a market backed by a plain vault that only its issuer funds and draws on
    ///         (a TroyMintVault). Same steps as createPoolMarket.
    function createVaultMarket(Listing calldata l) external returns (PoolKey memory key, address token, address vault) {
        return _create(l, false, MintPoolTerms(0, 0, 0));
    }

    function _create(Listing calldata l, bool pooled, MintPoolTerms memory t)
        internal
        returns (PoolKey memory key, address token, address vault)
    {
        if (msg.sender != owner && !creators[msg.sender]) revert NotAllowed();
        if (!quotes[l.quote] || !assets[l.asset]) revert NotAllowed();
        _checkParams(l.openBps, l.closedBps, l.maxSupply);
        (token, vault) = factory.deploy(l.name, l.symbol, l.quote, l.asset, pooled, t);
        bool tokenIs0 = token < l.quote;
        key = PoolKey(
            Currency.wrap(tokenIs0 ? token : l.quote), Currency.wrap(tokenIs0 ? l.quote : token), 0, TICK_SPACING, IHooks(address(this))
        );
        PoolId id = key.toId();
        Market storage m = markets[id];
        m.vault = vault;
        m.token = IMintToken(token);
        m.asset = l.asset;
        m.tokenIs0 = tokenIs0;
        m.tokenDec = IMintToken(token).decimals();
        m.quoteDec = IMintToken(l.quote).decimals();
        m.pooled = pooled;
        (m.openBps, m.closedBps, m.maxSwapQuote, m.maxBlockQuote, m.maxSupply) =
            (l.openBps, l.closedBps, l.maxSwapQuote, l.maxBlockQuote, l.maxSupply);
        m.set = true;
        vaultOf[token] = vault;
        issuerOf[vault] = msg.sender;
        // a call from the hook itself skips beforeInitialize, which refuses everyone else
        poolManager.initialize(key, SQRT_PRICE_1_1);
        emit MarketCreated(id, msg.sender, token, vault, l.asset, l.quote, pooled);
        emit MarketParams(id, l.openBps, l.closedBps, l.maxSwapQuote, l.maxBlockQuote, l.maxSupply);
    }

    // ---------------------------------------------------------------- issuers

    /// @notice The issuer changes spreads and caps (spreads bounded by MAX_SPREAD_BPS, the
    ///         supply cap never 0). A change that widens a spread or lowers a cap is worse for
    ///         holders; in a market backed by a public pool a tighter spread or a higher cap is
    ///         worse for the pool's depositors, who priced their risk on the old terms. So in a
    ///         pool market every change is queued, and in a single-issuer market every change
    ///         that widens a spread or lowers a cap is. A queued change takes effect through
    ///         applyParams after PARAM_DELAY; the rest apply at once. A new call replaces what
    ///         was queued.
    /// @return eta when the change can be applied, 0 when it already is
    function setParams(PoolKey calldata key, uint16 openBps, uint16 closedBps, uint128 maxSwapQuote, uint128 maxBlockQuote, uint128 maxSupply)
        external
        returns (uint256 eta)
    {
        PoolId id = key.toId();
        Market storage m = markets[id];
        if (!m.set) revert NotRegistered();
        if (issuerOf[m.vault] != msg.sender) revert NotIssuer();
        _checkParams(openBps, closedBps, maxSupply);
        PendingParams memory p = PendingParams(openBps, closedBps, 0, maxSwapQuote, maxBlockQuote, maxSupply);
        if (
            m.pooled || openBps > m.openBps || closedBps > m.closedBps || maxSupply < m.maxSupply
                || _lower(maxSwapQuote, m.maxSwapQuote) || _lower(maxBlockQuote, m.maxBlockQuote)
        ) {
            eta = block.timestamp + PARAM_DELAY;
            p.eta = uint40(eta);
            pendingParams[id] = p;
            emit ParamsQueued(id, openBps, closedBps, maxSwapQuote, maxBlockQuote, maxSupply, eta);
        } else {
            delete pendingParams[id];
            _setParams(id, m, p);
        }
    }

    /// @notice Puts a queued change into effect once its delay has passed. Anyone can call it.
    function applyParams(PoolKey calldata key) external {
        PoolId id = key.toId();
        PendingParams memory p = pendingParams[id];
        if (p.eta == 0 || block.timestamp < p.eta) revert NotReady();
        delete pendingParams[id];
        _setParams(id, markets[id], p);
    }

    function _setParams(PoolId id, Market storage m, PendingParams memory p) internal {
        (m.openBps, m.closedBps) = (p.openBps, p.closedBps);
        (m.maxSwapQuote, m.maxBlockQuote, m.maxSupply) = (p.maxSwapQuote, p.maxBlockQuote, p.maxSupply);
        emit MarketParams(id, p.openBps, p.closedBps, p.maxSwapQuote, p.maxBlockQuote, p.maxSupply);
    }

    /// @dev Whether cap `a` is tighter than cap `b`, where 0 means no cap.
    function _lower(uint128 a, uint128 b) internal pure returns (bool) {
        return a != 0 && (b == 0 || a < b);
    }

    /// @notice The issuer, or Troy, pauses or resumes a market, at once. A paused market mints
    ///         nothing; holders can still sell.
    function setPaused(PoolKey calldata key, bool p) external {
        PoolId id = key.toId();
        Market storage m = markets[id];
        if (!m.set) revert NotRegistered();
        if (msg.sender != owner && msg.sender != issuerOf[m.vault]) revert NotIssuer();
        m.paused = p;
        emit Paused(id, p, msg.sender);
    }

    /// @notice The issuer hands the market to another address that may create markets.
    function setIssuer(PoolKey calldata key, address to) external {
        PoolId id = key.toId();
        address vault = markets[id].vault;
        if (issuerOf[vault] != msg.sender || vault == address(0)) revert NotIssuer();
        if (to != owner && !creators[to]) revert NotAllowed();
        issuerOf[vault] = to;
        emit IssuerSet(id, to);
    }

    function _checkParams(uint16 openBps, uint16 closedBps, uint128 maxSupply) internal pure {
        if (openBps == 0 || openBps > MAX_SPREAD_BPS || closedBps < openBps || closedBps > MAX_SPREAD_BPS || maxSupply == 0) {
            revert BadMarket();
        }
    }

    // ------------------------------------------------------------------ pool

    /// @dev A market's pool is initialised by createPoolMarket / createVaultMarket. The
    ///      PoolManager does not call a hook back for its own calls, so this only ever answers
    ///      somebody else, and nobody else initialises a pool on this hook.
    function beforeInitialize(address, PoolKey calldata, uint160) external pure override returns (bytes4) {
        revert NotRegistered();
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
        int128 unspecified = _swap(key, params);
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

    function _swap(PoolKey calldata key, SwapParams calldata params) internal returns (int128) {
        PoolId id = key.toId();
        Market memory m = markets[id];
        if (!m.set) revert NotRegistered();
        if (params.amountSpecified == 0) revert ZeroAmount();
        Trade memory t;
        // input currency is currency0 when zeroForOne; the trader buys when the input is the quote
        t.buy = params.zeroForOne != m.tokenIs0;
        if (m.paused && t.buy) revert MarketPaused();
        t.mark = feed.markPx(m.asset);
        if (t.mark == 0) revert StalePrice();
        t.spread = isOpen(block.timestamp) ? m.openBps : m.closedBps;
        t.exactIn = params.amountSpecified < 0;
        _size(m, t, t.exactIn ? uint256(-params.amountSpecified) : uint256(params.amountSpecified));

        uint256 mid = _toQuote(m, t.tokens, t.mark, 10_000, false); // notional at mark
        uint256 spreadAmt = t.buy ? t.quoteAmt - _min(mid, t.quoteAmt) : mid - _min(mid, t.quoteAmt);
        t.cut = (spreadAmt * troyCutBps) / 10_000;

        uint256 qid = (m.tokenIs0 ? key.currency1 : key.currency0).toId();
        if (t.buy) _settleBuy(id, m, t, qid, mid);
        else _settleSell(id, m, t, qid);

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

    function _settleBuy(PoolId id, Market memory m, Trade memory t, uint256 qid, uint256 mid) internal {
        uint256 supplyAfter = outstanding(m.token) + t.tokens;
        _checkCaps(id, m, mid, supplyAfter);
        // quote in, booked as claims: Troy's cut to the treasury, the rest to the vault
        if (t.cut > 0) poolManager.mint(treasury, qid, t.cut);
        poolManager.mint(m.vault, qid, t.quoteAmt - t.cut);
        // a public pool counts the quote and refuses a mint its float would not cover
        if (m.pooled) IMintVault(m.vault).onBuy(t.quoteAmt - t.cut, _toQuote(m, supplyAfter, t.mark, 10_000, true));
        // token out: minted straight into the PoolManager
        Currency token = Currency.wrap(address(m.token));
        poolManager.sync(token);
        m.token.mint(address(poolManager), t.tokens);
        poolManager.settle();
        emit Minted(id, tx.origin, t.tokens, t.quoteAmt, t.mark, t.spread, t.cut);
    }

    /// @dev A sell passes no cap and no pause: it is limited only by what the vault holds.
    function _settleSell(PoolId id, Market memory m, Trade memory t, uint256 qid) internal {
        // token in, booked as the hook's claims and burned by sweep()
        poolManager.mint(address(this), Currency.wrap(address(m.token)).toId(), t.tokens);
        pendingBurn[address(m.token)] += t.tokens;
        // a public pool takes the payout off its own count first and refuses what it does not hold
        if (m.pooled) IMintVault(m.vault).onSell(t.quoteAmt + t.cut);
        // quote out: burn the vault's claims (the hook is its operator); Troy's cut moves as claims
        poolManager.burn(m.vault, qid, t.quoteAmt);
        if (t.cut > 0) poolManager.transferFrom(m.vault, treasury, qid, t.cut);
        emit Burned(id, tx.origin, t.tokens, t.quoteAmt, t.mark, t.spread, t.cut);
    }

    /// @dev Buys only.
    function _checkCaps(PoolId id, Market memory m, uint256 mid, uint256 supplyAfter) internal {
        if (m.maxSwapQuote != 0 && mid > m.maxSwapQuote) revert SwapTooLarge();
        if (m.maxBlockQuote != 0) {
            BlockUse memory u = blockUse[id];
            uint256 used = (u.blk == block.number ? u.used : 0) + mid;
            if (used > m.maxBlockQuote) revert BlockCapHit();
            blockUse[id] = BlockUse(uint64(block.number), uint128(used));
        }
        if (supplyAfter > m.maxSupply) revert SupplyCapHit();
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

    /// @notice Burns tokens sold into the engine. Anyone can call it; the supply cap already
    ///         counts these as gone (see outstanding).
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

    /// @notice A market's record: its vault, token, oracle asset, terms and pause flag.
    function market(PoolId id) external view returns (Market memory) {
        return markets[id];
    }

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
        if (m.paused && buy) revert MarketPaused();
        mark = feed.markPx(m.asset);
        if (mark == 0) revert StalePrice();
        spreadBps = isOpen(block.timestamp) ? m.openBps : m.closedBps;
        if (buy) out = exactIn ? _toToken(m, amount, mark, 10_000 + spreadBps, false) : _toQuote(m, amount, mark, 10_000 + spreadBps, true);
        else out = exactIn ? _toQuote(m, amount, mark, 10_000 - spreadBps, false) : _toToken(m, amount, mark, 10_000 - spreadBps, true);
    }

    // ----------------------------------------------------------------- Troy

    function _onlyOwner() internal view {
        if (msg.sender != owner) revert NotOwner();
    }

    /// @notice Lets an address create markets, or stops it. The owner always can.
    function setCreator(address who, bool allowed) external {
        _onlyOwner();
        creators[who] = allowed;
        emit CreatorSet(who, allowed);
    }

    /// @notice Lists or delists a quote token for new markets. Markets already open keep theirs.
    function setQuote(address q, bool allowed) external {
        _onlyOwner();
        quotes[q] = allowed;
        emit QuoteSet(q, allowed);
    }

    /// @notice Lists or delists a Troy Oracle asset for new markets.
    function setAsset(uint32 asset, bool allowed) external {
        _onlyOwner();
        assets[asset] = allowed;
        emit AssetSet(asset, allowed);
    }

    function setTroy(address _treasury, uint16 _cutBps, uint16 _openMin, uint16 _closeMin) external {
        _onlyOwner();
        if (_cutBps > MAX_TROY_CUT_BPS || _openMin >= _closeMin || _closeMin > 1440 || _treasury == address(0)) revert BadMarket();
        (treasury, troyCutBps, openMin, closeMin) = (_treasury, _cutBps, _openMin, _closeMin);
        emit TroyParams(_treasury, _cutBps, _openMin, _closeMin);
    }

    function setOwner(address o) external {
        _onlyOwner();
        owner = o;
        emit OwnerSet(o);
    }
}
