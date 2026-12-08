// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {BaseHook} from "./hooks/BaseHook.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {ICoreRead} from "./interfaces/IElysiumCore.sol";

/// @title PoseidonHook
/// @notice Arbitrage capture against Hyperliquid, plus storm pricing. Poseidon built the walls of
///         Troy and rules the storms.
///
///         1. ARBITRAGE CAPTURE. When Hyperliquid's price moves, the pool's price is stale and an
///            arbitrageur can trade the pool back toward it for a riskless profit taken from
///            LPs (LVR). Poseidon reads the gap before every swap and charges the trade that closes
///            it `captureBps` of the gap (e.g. 50%) as fee. The arbitrageur still earns the rest,
///            so the pool still gets re-priced; LPs keep most of what bots used to take.
///         2. OPENING CHARGE. The reference price can lag Hyperliquid (a pushed feed is always a
///            little behind), so an informed trader can move the pool before the reference moves
///            and would pay only the base fee. Poseidon therefore measures every swap after it
///            ran: a swap that pushes the pool away from the reference pays `openBps` of the gap
///            it opened. A gap that swaps opened is remembered as "credit" and is free to close,
///            so nobody is charged for trading the pool back to a reference that was merely late.
///         3. STORM PRICING. Book imbalance and price speed form a "storm" pressure. The side
///            trading with the storm (selling into a dump, buying into a squeeze) pays
///            slope x pressure on top.
///         Everyone else pays the base fee. Read-only: no orders.
///         Protocol cut: Troy keeps `cutBps` of the SURCHARGE only (never the base fee), taken in
///         afterSwap from the unspecified side. LPs keep the rest.
/// @dev Pools use LPFeeLibrary.DYNAMIC_FEE_FLAG. A pool is configured either by the owner
///      (setConfig) or, permissionlessly, at initialize when one side is a listed Hyperliquid
///      asset and the other a listed USD token (tokens + template set by the owner).
///      Any failed read falls back to the base fee; a swap is never blocked.
///      The capture and storm parts are charged as the pool's LP fee. The opening charge is only
///      known after the swap, so it is taken from the unspecified side, held as ERC-6909 claims
///      and donated to LPs over DRIP_SECS; liquidity added later never shares what vested before
///      it joined (beforeAddLiquidity settles the drip first).
contract PoseidonHook is BaseHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    /// Which Hyperliquid price a pool is measured against.
    enum PriceSource {
        Oracle, // the index price: the right reference for a spot pool (default)
        Mark    // the perp mark: carries the perp's premium, kept for markets without an oracle read
    }

    struct Config {
        uint32 asset;        // HyperCore asset id read for this pool
        bool baseIs0;        // the HyperCore asset is currency0 (else currency1); the other side is USD
        uint8 dec0;
        uint8 dec1;
        uint24 baseFee;      // pips (3000 = 0.30%)
        uint24 maxFee;       // pips, cap on base + every surcharge
        uint16 calmBps;      // gap or storm below this is noise
        uint16 slope;        // storm: fee pips added per bp of storm pressure above calm
        uint16 depthBps;     // book window for the imbalance read
        uint16 imbalanceBps; // storm pressure from a fully one-sided book
        uint32 sampleSecs;   // speed window
        uint16 captureBps;   // share of the gap BEYOND the base fee charged to the trade closing it
        uint16 openBps;      // share of a swap-opened gap charged to the swap opening it (0 = off)
        PriceSource source;  // reference price
    }

    struct TokenInfo {
        uint32 asset; // HyperCore asset id (ignored for USD tokens)
        uint8 dec;
        bool listed;
        bool usd;     // a USD quote token (USDC); otherwise a Hyperliquid-listed asset
    }

    /// Two speed samples of the reference price: `prev` is always at least one window older than
    /// `cur` when both exist, so speed is measured against a sample a same-tx dust swap cannot
    /// overwrite.
    struct Sample {
        uint64 prevMark;
        uint40 prevAt;
        uint64 curMark;
        uint40 curAt;
    }

    /// Opening charges owed to LPs, held as this hook's ERC-6909 claims until donated.
    struct Drip {
        uint104 pending0;
        uint104 pending1;
        uint40 last;
    }

    uint256 internal constant READ_GAS = 100_000;
    /// @notice Troy never takes more than half the surcharge.
    uint16 public constant MAX_CUT_BPS = 5000;
    /// @notice The fee is base + capture x (gap - base), so an arbitrageur nets (1 - capture) x
    ///         (gap - base) on any gap wider than the base fee: pools always re-price. Each swap
    ///         closes about (1 - capture) of the excess (the fee is set on the pre-swap gap), so
    ///         50% is the default.
    uint16 public constant MAX_CAPTURE_BPS = 9000;
    /// @notice Hard ceilings no config can exceed, live pool or not.
    uint24 public constant HARD_MAX_FEE = 100_000;     // 10%
    uint24 public constant HARD_MAX_BASE_FEE = 10_000; // 1%
    uint32 public constant MAX_SAMPLE_SECS = 1 days;
    /// @notice A config change that can raise any fee on a live pool waits this long.
    uint32 public constant CONFIG_DELAY = 1 days;
    /// @notice Opening charges reach LPs over this many seconds.
    uint32 public constant DRIP_SECS = 600;

    int256 internal constant CREDIT_CAP = 1e9; // bps, keeps the stored credit inside int32
    bytes32 internal constant CTX_SLOT = keccak256("poseidon.swap.context");

    address public owner;
    address public treasury;
    uint16 public cutBps;
    mapping(address => TokenInfo) public tokens;
    mapping(PoolId => Sample) public samples;
    /// @notice When a pool's scheduled config can be applied (0 = nothing scheduled).
    mapping(PoolId => uint40) public pendingConfigAt;
    // read through template(), configs() and pendingConfigs() below
    Config internal _template;
    mapping(PoolId => Config) internal _configs;
    mapping(PoolId => Config) internal _pendingConfigs;
    /// @notice Signed part of the current gap (bps, same sign as the gap) that swaps opened and
    ///         already paid for. Closing it costs the base fee only.
    mapping(PoolId => int32) public credits;
    mapping(PoolId => Drip) public drips;
    /// @notice The price reader: PoseidonFeed today, the native HyperCore precompile later.
    ICoreRead public immutable coreRead;

    event PoseidonFee(PoolId indexed id, int256 gapBps, int256 stormBps, uint24 fee);
    event OpeningCharge(PoolId indexed id, int256 gapAfterBps, uint24 pips);
    event LPCharge(PoolId indexed id, Currency currency, uint256 amount);
    event ProtocolCut(PoolId indexed id, Currency currency, uint256 amount);
    event Configured(PoolId indexed id, Config cfg);
    event ConfigScheduled(PoolId indexed id, Config cfg, uint40 applyAt);
    event ConfigCancelled(PoolId indexed id);
    event TemplateSet(Config cfg);
    event TokenListed(address indexed token, TokenInfo info);
    event TreasurySet(address treasury, uint16 cutBps);
    event OwnerSet(address owner);

    error NotOwner();
    error NotConfigured();
    error NotDynamicFee();
    error BadConfig();
    error PoolIsLive();
    error NothingScheduled();
    error TooEarly();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param _pm the Uniswap v4 PoolManager
    /// @param _coreRead the price reader (PoseidonFeed, later the HyperCore precompile)
    /// @param _owner configures pools, the template and listed tokens
    /// @param _treasury receives Troy's cut as ERC-6909 claims (zero = no cut)
    /// @param _cutBps Troy's share of the surcharge, at most MAX_CUT_BPS
    constructor(IPoolManager _pm, ICoreRead _coreRead, address _owner, address _treasury, uint16 _cutBps) BaseHook(_pm) {
        if (_cutBps > MAX_CUT_BPS) revert BadConfig();
        coreRead = _coreRead;
        owner = _owner;
        treasury = _treasury;
        cutBps = _cutBps;
        emit OwnerSet(_owner);
        emit TreasurySet(_treasury, _cutBps);
    }

    /// @inheritdoc BaseHook
    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeAddLiquidity = true;
        p.beforeSwap = true;
        p.afterSwap = true;
        p.afterSwapReturnDelta = true;
    }

    // ---------------------------------------------------------------- config

    function _check(Config memory cfg) internal pure {
        if (
            cfg.maxFee == 0 || cfg.baseFee > cfg.maxFee || cfg.maxFee > HARD_MAX_FEE || cfg.baseFee > HARD_MAX_BASE_FEE
                || cfg.sampleSecs == 0 || cfg.sampleSecs > MAX_SAMPLE_SECS || cfg.dec0 > 24 || cfg.dec1 > 24
                || cfg.captureBps > MAX_CAPTURE_BPS || cfg.openBps > MAX_CAPTURE_BPS
        ) revert BadConfig();
    }

    /// @dev Decimals are read from the token, never trusted from the caller: a wrong value would
    ///      misprice the pool by a power of ten. Native HYPE is 18.
    function _decimalsMatch(Currency cur, uint8 dec) internal view returns (bool) {
        if (cur.isAddressZero()) return dec == 18;
        (bool ok, bytes memory r) = Currency.unwrap(cur).staticcall{gas: READ_GAS}(abi.encodeWithSignature("decimals()"));
        return ok && r.length >= 32 && abi.decode(r, (uint256)) == dec;
    }

    /// @dev True when `n` cannot charge any swap more than `o` does.
    function _onlyLowers(Config memory o, Config memory n) internal pure returns (bool) {
        return n.source == o.source && n.sampleSecs == o.sampleSecs && n.depthBps == o.depthBps
            && n.baseFee <= o.baseFee && n.maxFee <= o.maxFee && n.calmBps >= o.calmBps && n.slope <= o.slope
            && n.imbalanceBps <= o.imbalanceBps && n.captureBps <= o.captureBps && n.openBps <= o.openBps
            && (n.openBps != 0) == (o.openBps != 0);
    }

    /// @notice Owner sets a pool's config. Before the pool is initialised it applies at once.
    ///         On a live pool the asset, the side and the decimals can never change; a config
    ///         that only lowers fees applies at once, anything else is scheduled and can be
    ///         applied by anyone after CONFIG_DELAY (see applyConfig). Fees are bounded by the
    ///         hard ceilings either way.
    function setConfig(PoolKey calldata key, Config calldata cfg) external onlyOwner {
        _check(cfg);
        if (!_decimalsMatch(key.currency0, cfg.dec0) || !_decimalsMatch(key.currency1, cfg.dec1)) revert BadConfig();
        PoolId id = key.toId();
        (uint160 sqrtP,,,) = poolManager.getSlot0(id);
        if (sqrtP != 0) {
            Config memory old = _configs[id];
            if (cfg.asset != old.asset || cfg.baseIs0 != old.baseIs0 || cfg.dec0 != old.dec0 || cfg.dec1 != old.dec1) {
                revert PoolIsLive();
            }
            if (!_onlyLowers(old, cfg)) {
                uint40 applyAt = uint40(block.timestamp + CONFIG_DELAY);
                _pendingConfigs[id] = cfg;
                pendingConfigAt[id] = applyAt;
                emit ConfigScheduled(id, cfg, applyAt);
                return;
            }
        }
        _configs[id] = cfg;
        emit Configured(id, cfg);
    }

    /// @notice Apply a scheduled config once its delay has passed. Anyone can call.
    function applyConfig(PoolKey calldata key) external {
        PoolId id = key.toId();
        uint40 applyAt = pendingConfigAt[id];
        if (applyAt == 0) revert NothingScheduled();
        if (block.timestamp < applyAt) revert TooEarly();
        Config memory cfg = _pendingConfigs[id];
        delete _pendingConfigs[id];
        delete pendingConfigAt[id];
        _configs[id] = cfg;
        emit Configured(id, cfg);
    }

    /// @notice Owner drops a scheduled config.
    function cancelConfig(PoolKey calldata key) external onlyOwner {
        PoolId id = key.toId();
        if (pendingConfigAt[id] == 0) revert NothingScheduled();
        delete _pendingConfigs[id];
        delete pendingConfigAt[id];
        emit ConfigCancelled(id);
    }

    /// @notice Default settings for permissionless pools. asset/baseIs0/decimals are filled per
    ///         pool. Applies to pools initialised from now on; live pools keep their config.
    function setTemplate(Config calldata cfg) external onlyOwner {
        Config memory c = cfg;
        c.dec0 = 0;
        c.dec1 = 0;
        _check(c);
        _template = c;
        emit TemplateSet(c);
    }

    /// @notice List (or unlist) a token for permissionless pools. Decimals must match the token.
    function setToken(address token, TokenInfo calldata info) external onlyOwner {
        if (info.dec > 24 || (info.listed && !_decimalsMatch(Currency.wrap(token), info.dec))) revert BadConfig();
        tokens[token] = info;
        emit TokenListed(token, info);
    }

    /// @dev Permissionless path: a listed Hyperliquid asset against a listed USD token gets the
    ///      template. Anything else needs an owner config first.
    function beforeInitialize(address, PoolKey calldata key, uint160) external override onlyPoolManager returns (bytes4) {
        if (!LPFeeLibrary.isDynamicFee(key.fee)) revert NotDynamicFee();
        PoolId id = key.toId();
        if (_configs[id].maxFee == 0) {
            Config memory c = _template;
            if (c.maxFee == 0) revert NotConfigured();
            TokenInfo memory t0 = tokens[Currency.unwrap(key.currency0)];
            TokenInfo memory t1 = tokens[Currency.unwrap(key.currency1)];
            if (!t0.listed || !t1.listed || t0.usd == t1.usd) revert NotConfigured();
            c.baseIs0 = !t0.usd;
            c.asset = c.baseIs0 ? t0.asset : t1.asset;
            c.dec0 = t0.dec;
            c.dec1 = t1.dec;
            _configs[id] = c;
            emit Configured(id, c);
        }
        return BaseHook.beforeInitialize.selector;
    }

    // ------------------------------------------------------------- liquidity

    /// @dev Settles the vested part of the LP drip before new liquidity joins, so a position
    ///      added for one block cannot collect charges that vested before it existed.
    function beforeAddLiquidity(address, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4)
    {
        _flush(key, key.toId());
        return BaseHook.beforeAddLiquidity.selector;
    }

    // ------------------------------------------------------------------ swap

    /// @dev Sets the LP fee for this swap (base + capture or storm, less Troy's cut) and leaves
    ///      the context afterSwap needs in transient storage.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        _flush(key, id);
        Config memory c = _configs[id];
        (uint24 fee, uint24 cut) = _priceSwap(id, c, c.baseIs0 ? params.zeroForOne : !params.zeroForOne);
        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, (fee - cut) | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @return fee the pre-swap fee in pips, cut Troy's part of it
    function _priceSwap(PoolId id, Config memory c, bool sellsBase) internal returns (uint24 fee, uint24 cut) {
        (uint64 ref, uint64 px, int256 gap, int256 storm) = _signals(id, c);
        fee = _fee(c, gap, _owed(id, c, gap), storm, sellsBase);
        cut = treasury == address(0) ? 0 : uint24((uint256(fee - c.baseFee) * cutBps) / 10_000);
        // context: set flag | cut | surcharge | pool price before | reference price
        uint256 ctx = 1 | (uint256(cut) << 8) | (uint256(fee - c.baseFee) << 32) | (uint256(px) << 56) | (uint256(ref) << 120);
        bytes32 slot = CTX_SLOT;
        assembly { tstore(slot, ctx) }
        emit PoseidonFee(id, gap, storm, fee);
    }

    /// @dev Takes Troy's cut and the opening charge from the unspecified side (the output on
    ///      exact-in swaps, the input on exact-out swaps). The returned delta makes the swapper
    ///      cover both.
    function afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, int128)
    {
        uint256 ctx = _takeContext();
        if (ctx == 0) return (BaseHook.afterSwap.selector, 0);
        PoolId id = key.toId();
        (uint256 open, int256 gapAfter) = _openingPips(id, ctx);
        if (open > 0) emit OpeningCharge(id, gapAfter, uint24(open));
        bool unspecIs1 = (params.amountSpecified < 0) == params.zeroForOne;
        int128 raw = unspecIs1 ? delta.amount1() : delta.amount0();
        uint256 taken = _collect(
            id, unspecIs1 ? key.currency1 : key.currency0, unspecIs1, uint256(uint128(raw < 0 ? -raw : raw)), (ctx >> 8) & 0xFFFFFF, open
        );
        return (BaseHook.afterSwap.selector, int128(int256(taken)));
    }

    /// @dev Reads and clears the context beforeSwap left for this swap.
    function _takeContext() internal returns (uint256 ctx) {
        bytes32 slot = CTX_SLOT;
        assembly {
            ctx := tload(slot)
            tstore(slot, 0)
        }
    }

    /// @dev Takes `cut` pips of `amt` for Troy and `open` pips for LPs (less Troy's share), both
    ///      as ERC-6909 claims, never a transfer: a treasury that cannot receive the token (e.g.
    ///      native HYPE to a non-payable contract) can never block a swap. Troy redeems through
    ///      TroyClaims; the LP part is donated over time (see _flush).
    /// @return taken the total charged to the swapper, in `cur`
    function _collect(PoolId id, Currency cur, bool is1, uint256 amt, uint256 cut, uint256 open) internal returns (uint256 taken) {
        if (cut == 0 && open == 0) return 0;
        uint256 toTroy = (amt * cut) / LPFeeLibrary.MAX_LP_FEE;
        uint256 toLPs = (amt * open) / LPFeeLibrary.MAX_LP_FEE;
        if (toLPs > 0) {
            uint256 share = treasury == address(0) ? 0 : (toLPs * cutBps) / 10_000;
            toTroy += share;
            toLPs = _addDrip(id, is1, toLPs - share);
            if (toLPs > 0) {
                poolManager.mint(address(this), cur.toId(), toLPs);
                emit LPCharge(id, cur, toLPs);
            }
        }
        if (toTroy > 0) {
            poolManager.mint(treasury, cur.toId(), toTroy);
            emit ProtocolCut(id, cur, toTroy);
        }
        return toTroy + toLPs;
    }

    /// @dev Opening charge of the swap that just ran, in pips, net of the surcharge it already
    ///      paid and capped so base + surcharges never exceed maxFee. Also rolls the credit.
    function _openingPips(PoolId id, uint256 ctx) internal returns (uint256 open, int256 gapAfter) {
        Config memory c = _configs[id];
        if (c.openBps == 0) return (0, 0);
        uint256 sur = (ctx >> 32) & 0xFFFFFF;
        (open, gapAfter) = _rollCredit(id, c, uint64(ctx >> 56), uint64(ctx >> 120));
        // one move is charged once: the opening part only counts above what the swap already paid
        open = open > sur ? open - sur : 0;
        uint256 cap = uint256(c.maxFee) - c.baseFee;
        uint256 room = cap > sur ? cap - sur : 0;
        if (open > room) open = room;
    }

    // ------------------------------------------------------------------ views

    /// @notice The config of a pool (maxFee 0 = not configured).
    function configs(PoolId id) external view returns (Config memory) {
        return _configs[id];
    }

    /// @notice The config scheduled for a live pool, if any (see pendingConfigAt).
    function pendingConfigs(PoolId id) external view returns (Config memory) {
        return _pendingConfigs[id];
    }

    /// @notice The default config given to permissionless pools.
    function template() external view returns (Config memory) {
        return _template;
    }

    /// @notice What a swap would pay right now before its own price impact. `sellsBase` = the
    ///         swap sells the Hyperliquid asset. A swap large enough to push the pool away from
    ///         the reference pays the opening charge on top (simulate the swap to see it).
    /// @return fee in pips, the gap to Hyperliquid (bps, + = pool cheaper than Hyperliquid) and
    ///         the storm pressure (bps, - = selling storm)
    function quoteFee(PoolKey calldata key, bool sellsBase) external view returns (uint24 fee, int256 gapBps, int256 stormBps) {
        PoolId id = key.toId();
        Config memory c = _configs[id];
        (,, gapBps, stormBps,) = _readSignals(id, c);
        fee = _fee(c, gapBps, _owed(id, c, gapBps), stormBps, sellsBase);
    }

    /// @notice base + max(arbitrage part, storm part), capped at maxFee, for a gap nobody has
    ///         paid for yet.
    ///         arbitrage part: capture x (gap - base fee), only for the trade that closes the gap.
    ///         storm part: slope x (storm - calm), only for the side trading with the storm.
    ///         The larger one wins, so a fast move (seen as both gap and speed) is charged once.
    function feeFor(Config memory c, int256 gap, int256 storm, bool sellsBase) public pure returns (uint24) {
        return _fee(c, gap, _abs(gap), storm, sellsBase);
    }

    /// @notice Pool price of the Hyperliquid asset in USD, 1e8.
    function poolPx(PoolId id, Config memory c) public view returns (uint64) {
        (uint160 sqrtP,,,) = poolManager.getSlot0(id);
        if (sqrtP == 0) return 0;
        uint256 pX128 = FullMath.mulDiv(sqrtP, sqrtP, 1 << 64); // currency1 per currency0, Q128
        uint256 px = c.baseIs0
            ? FullMath.mulDiv(pX128, 10 ** c.dec0 * 1e8, (10 ** c.dec1) << 128)
            : FullMath.mulDiv(10 ** c.dec1 * 1e8, 1 << 128, pX128 * 10 ** c.dec0);
        return px > type(uint64).max ? type(uint64).max : uint64(px);
    }

    // ------------------------------------------------------------------- fee

    /// @param owed the part of |gap| (bps) that no swap has paid for: |gap| less the credit
    function _fee(Config memory c, int256 gap, uint256 owed, int256 storm, bool sellsBase) internal pure returns (uint24) {
        uint256 arb;
        uint256 g = _abs(gap); // bps
        uint256 baseBps = uint256(c.baseFee) / 100;
        // gap > 0: pool cheaper than Hyperliquid, buying closes it; gap < 0: selling closes it
        if (g > baseBps && g > c.calmBps && ((gap > 0 && !sellsBase) || (gap < 0 && sellsBase))) {
            uint256 excess = g - baseBps;
            if (excess > owed) excess = owed;
            arb = (excess * 100 * c.captureBps) / 10_000; // 1 bp = 100 pips
        }
        uint256 st;
        uint256 s = _abs(storm);
        if (s > c.calmBps && ((storm < 0 && sellsBase) || (storm > 0 && !sellsBase))) {
            st = (s - c.calmBps) * c.slope;
        }
        uint256 f = uint256(c.baseFee) + (arb > st ? arb : st);
        return f > c.maxFee ? c.maxFee : uint24(f);
    }

    /// @dev |gap| less the credit: the part of the gap Hyperliquid opened and nobody paid for.
    function _owed(PoolId id, Config memory c, int256 gap) internal view returns (uint256) {
        uint256 g = _abs(gap);
        if (c.openBps == 0) return g;
        return g - _abs(_clampCredit(credits[id], gap));
    }

    // ---------------------------------------------------------------- credit

    /// @dev Credit never exceeds the gap it sits in and never points the other way.
    function _clampCredit(int256 credit, int256 gap) internal pure returns (int256) {
        if (gap > 0 && credit > 0) return credit < gap ? credit : gap;
        if (gap < 0 && credit < 0) return credit > gap ? credit : gap;
        return 0;
    }

    /// @dev Rolls the credit over the swap that just ran and prices what it opened.
    ///      With a reference price: a swap that widens the gap (or flips its sign) adds the part
    ///      it opened to the credit and pays openBps of min(credit, gap - base fee), which is
    ///      what the capture would have been had the reference moved first. A swap that narrows
    ///      the gap uses up the unpaid part first and the credit last.
    ///      Without a reference (stale feed): no charge, but the pool's move is still booked as
    ///      credit so the trades that later undo it are not charged for it.
    /// @return pips the opening charge before netting, gapAfter the gap after the swap (bps)
    function _rollCredit(PoolId id, Config memory c, uint64 pxBefore, uint64 ref)
        internal
        returns (uint256 pips, int256 gapAfter)
    {
        uint64 pxAfter = _poolPx(id, c);
        if (pxBefore == 0 || pxAfter == 0) return (0, 0);
        int256 stored = credits[id];
        int256 credit;
        if (ref == 0) {
            credit = stored + _gapBps(pxBefore, pxAfter);
        } else {
            int256 g0 = _gapBps(ref, pxBefore);
            gapAfter = _gapBps(ref, pxAfter);
            uint256 a0 = _abs(g0);
            uint256 a1 = _abs(gapAfter);
            uint256 held = _abs(_clampCredit(stored, g0));
            bool opened;
            if (gapAfter == 0) {
                held = 0;
            } else if ((g0 > 0) == (gapAfter > 0) && g0 != 0) {
                if (a1 > a0) {
                    held += a1 - a0;
                    opened = true;
                } else if (held > a1) {
                    held = a1;
                }
            } else {
                held = a1;
                opened = true;
            }
            uint256 baseBps = uint256(c.baseFee) / 100;
            if (opened && a1 > baseBps && a1 > c.calmBps) {
                uint256 excess = a1 - baseBps;
                if (excess > held) excess = held;
                pips = (excess * 100 * c.openBps) / 10_000;
            }
            credit = gapAfter > 0 ? int256(held) : -int256(held);
        }
        if (credit > CREDIT_CAP) credit = CREDIT_CAP;
        if (credit < -CREDIT_CAP) credit = -CREDIT_CAP;
        if (credit != stored) credits[id] = int32(credit);
    }

    // ------------------------------------------------------------------ drip

    /// @dev Books `amount` of an opening charge for the pool's LPs.
    /// @return booked the amount accepted (the counter saturates rather than revert)
    function _addDrip(PoolId id, bool is1, uint256 amount) internal returns (uint256 booked) {
        Drip memory d = drips[id];
        // Always restart the clock (audit fix: stale drip clock). beforeSwap flushed whatever
        // had vested, so the clock is only behind when that flush was skipped (a remainder too small
        // to donate, or no in-range liquidity). Keeping the old clock would let a fresh charge count
        // as already vested, and a one-block LP could flush most of it to itself in the same block.
        d.last = uint40(block.timestamp);
        uint256 have = is1 ? d.pending1 : d.pending0;
        uint256 room = type(uint104).max - have;
        booked = amount > room ? room : amount;
        if (booked == 0) return 0;
        if (is1) d.pending1 = uint104(have + booked);
        else d.pending0 = uint104(have + booked);
        drips[id] = d;
    }

    /// @dev Donates the vested part of the drip to in-range LPs: pending x elapsed / DRIP_SECS.
    function _flush(PoolKey calldata key, PoolId id) internal {
        Drip memory d = drips[id];
        if (d.pending0 == 0 && d.pending1 == 0) return;
        uint256 elapsed = block.timestamp - d.last;
        if (elapsed == 0) return;
        if (poolManager.getLiquidity(id) == 0) {
            // Nobody is in range to earn it, so nothing vests (audit fix: vesting with no liquidity in range).
            // Without this restart the first dust position to appear would collect everything
            // "vested" while the range was empty.
            drips[id].last = uint40(block.timestamp);
            return;
        }
        uint256 a0 = elapsed >= DRIP_SECS ? d.pending0 : (uint256(d.pending0) * elapsed) / DRIP_SECS;
        uint256 a1 = elapsed >= DRIP_SECS ? d.pending1 : (uint256(d.pending1) * elapsed) / DRIP_SECS;
        if (a0 == 0 && a1 == 0) return;
        if (a0 > 0) poolManager.burn(address(this), key.currency0.toId(), a0); // claims -> credit
        if (a1 > 0) poolManager.burn(address(this), key.currency1.toId(), a1);
        poolManager.donate(key, a0, a1, "");
        drips[id] = Drip(uint104(d.pending0 - a0), uint104(d.pending1 - a1), uint40(block.timestamp));
    }

    // --------------------------------------------------------------- signals

    /// @dev Reads the signals and rolls the speed sample forward once per window.
    function _signals(PoolId id, Config memory c) internal returns (uint64 ref, uint64 px, int256 gap, int256 storm) {
        Sample memory s;
        (ref, px, gap, storm, s) = _readSignals(id, c);
        if (ref != 0 && (s.curAt == 0 || block.timestamp >= uint256(s.curAt) + c.sampleSecs)) {
            samples[id] = Sample(s.curMark, s.curAt, ref, uint40(block.timestamp));
        }
    }

    /// @return ref the reference price (0 = no data), px the pool price (0 = unreadable), the
    ///         gap and storm in bps, and the pool's speed samples
    function _readSignals(PoolId id, Config memory c)
        internal
        view
        returns (uint64 ref, uint64 px, int256 gap, int256 storm, Sample memory s)
    {
        px = _poolPx(id, c);
        ref = _refPx(c);
        if (ref == 0) return (0, px, 0, 0, s);
        s = samples[id];
        if (px > 0) gap = _gapBps(ref, px);
        storm = _storm(c, ref, gap, s);
    }

    function _storm(Config memory c, uint64 ref, int256 gap, Sample memory s) internal view returns (int256 storm) {
        // storm 1: book imbalance, a fully one-sided book = imbalanceBps
        (bool okD, bytes memory r) = _read(abi.encodeCall(ICoreRead.depth, (c.asset, c.depthBps)), 64);
        if (okD) {
            (uint64 bid, uint64 ask) = abi.decode(r, (uint64, uint64));
            uint256 tot = uint256(bid) + ask;
            if (tot > 0) storm += (int256(uint256(bid)) - int256(uint256(ask))) * int256(uint256(c.imbalanceBps)) / int256(tot);
        }
        // storm 2: speed vs a sample at least one window old (and at most three)
        uint256 w = c.sampleSecs;
        (uint64 refMark, uint40 refAt) = (s.curAt != 0 && block.timestamp >= uint256(s.curAt) + w)
            ? (s.curMark, s.curAt)
            : (s.prevMark, s.prevAt);
        if (refAt != 0 && refMark != 0 && block.timestamp <= uint256(refAt) + 3 * w) {
            int256 sp = _gapBps(ref, refMark);
            // the part of the move the pool has not followed yet is already priced as the gap:
            // count only the rest as storm, so one move is never charged twice
            if (sp > 0 && gap > 0) sp = sp > gap ? sp - gap : int256(0);
            else if (sp < 0 && gap < 0) sp = sp < gap ? sp - gap : int256(0);
            storm += sp;
        }
    }

    /// @dev (a - b) / b in bps. Both prices are non-zero uint64, so nothing here can overflow.
    function _gapBps(uint64 a, uint64 b) internal pure returns (int256) {
        return (int256(uint256(a)) - int256(uint256(b))) * 10_000 / int256(uint256(b));
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return x < 0 ? uint256(-x) : uint256(x);
    }

    /// @dev Self-call so an overflow at an extreme pool price only drops the price (0).
    function _poolPx(PoolId id, Config memory c) internal view returns (uint64) {
        try this.poolPx(id, c) returns (uint64 pp) {
            return pp;
        } catch {
            return 0;
        }
    }

    /// @dev The pool's reference price from its configured source, 0 when there is no data.
    function _refPx(Config memory c) internal view returns (uint64) {
        bytes memory call_ = c.source == PriceSource.Mark
            ? abi.encodeCall(ICoreRead.markPx, (c.asset))
            : abi.encodeCall(ICoreRead.oraclePx, (c.asset));
        (bool ok, bytes memory r) = _read(call_, 32);
        if (!ok) return 0;
        uint256 m = abi.decode(r, (uint256));
        if (m > type(uint64).max) return 0;
        return uint64(m);
    }

    /// @dev Low-level, gas-capped read. A call to an address with no code "succeeds" with empty
    ///      data, which the length check rejects (precompiles have no code, so code.length cannot
    ///      be the test). Any failure = "no data" = base fee.
    function _read(bytes memory data, uint256 minLen) internal view returns (bool, bytes memory) {
        (bool ok, bytes memory r) = address(coreRead).staticcall{gas: READ_GAS}(data);
        if (!ok || r.length < minLen) return (false, "");
        if (minLen == 64) {
            (uint256 a, uint256 b) = abi.decode(r, (uint256, uint256));
            if (a > type(uint64).max || b > type(uint64).max) return (false, "");
        }
        return (true, r);
    }

    // ---------------------------------------------------------------- admin

    /// @notice Set the treasury and Troy's share of the surcharge (at most MAX_CUT_BPS). A zero
    ///         treasury turns the cut off.
    function setTreasury(address t, uint16 _cutBps) external onlyOwner {
        if (_cutBps > MAX_CUT_BPS) revert BadConfig();
        treasury = t;
        cutBps = _cutBps;
        emit TreasurySet(t, _cutBps);
    }

    /// @notice Hand the hook to a new owner. The zero address gives up ownership for good.
    function setOwner(address o) external onlyOwner {
        owner = o;
        emit OwnerSet(o);
    }
}
