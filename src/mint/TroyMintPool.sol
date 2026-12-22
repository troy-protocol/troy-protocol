// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

interface IMintPoolFeed {
    function markPx(uint32 asset) external view returns (uint64);
}

interface IMintPoolToken {
    function decimals() external view returns (uint8);
}

interface IMintPoolHook {
    function poolManager() external view returns (IPoolManager);
    function feed() external view returns (IMintPoolFeed);
    function outstanding(address token) external view returns (uint256);
    function vaultOf(address token) external view returns (address);
    function issuerOf(address vault) external view returns (address);
}

/// @notice What a pool sets for good when it is created.
struct MintPoolTerms {
    uint16 minCoverageBps; // the float stays >= liability x this after a mint and after a withdrawal
    uint32 delay;          // seconds between a request and its claim
    uint16 feeBps;         // charged on deposits and on withdrawals, kept by the pool
}

/// @title TroyMintPool
/// @notice A share-based vault for one Troy Mint market that anyone can fund. Depositors add
///         USDC and receive shares; the float pays sellers and collects buyers, so depositors
///         earn every spread (minus Troy's cut) and are the counterparty to the market.
///
///         Value of the pool (NAV) = float  -  tokens outstanding x oracle price
///
///         Traders who are up on the market are paid from the pool; traders who are down pay
///         into it. Until a hedger runs (TroyGate after Elysium's precompile), depositors carry
///         that exposure, like GMX's GLP.
///
///         The float is what the pool booked itself: claimed deposits, what buyers paid in,
///         fees, minus what sellers and leaving depositors were paid. Quote claims somebody
///         sends straight to the pool's PoolManager balance are not part of it. They never
///         enter NAV, never price a share and are never paid out, so nobody can set NAV to a
///         value of their choosing by sending the pool money.
///
///         Entering and leaving take two steps, `delay` seconds apart:
///           - requestDeposit escrows the USDC; claimDeposit turns it into shares.
///           - requestWithdraw escrows the shares; claimWithdraw pays the USDC.
///         Both are priced at NAV twice, at the request and at the claim, and the pool keeps the
///         better of the two for itself: a deposit receives the smaller share count, a
///         withdrawal the smaller payout. So the oracle mark known at the moment of a request
///         never decides the price alone, and money cannot step in for one trade or one oracle
///         update and step out again. A fee of `feeBps` on the way in and on the way out stays
///         in the float for the depositors who remain. Anyone may send a claim once it is due.
///
///         New money never covers old losses:
///           - A deposit claim is refused when a share is worth more than DROP_TOLERANCE_BPS
///             less than it was at the request. The depositor would be paying the request-time
///             price for shares that lost value in between, so instead the request stays open
///             and its owner can take the USDC back at once.
///           - Deposit requests and claims are refused while a share is worth less than
///             FLOOR_BPS of par (par = the price of the first share ever sold). That close to
///             empty, the pool's value is a thin remainder of two large numbers and a small
///             move of the mark decides who owns it; the people who carried it down keep it
///             until it is back above the floor.
///           - The hook mints a token only while the float covers everything holders are owed
///             times minCoverageBps, so the pool starts every position with that margin.
///
///         Nothing is ever priced without a mark, and a withdrawal can never leave the float
///         below the coverage ratio: it pays what the float can spare and the rest stays due.
/// @dev Deployed by the hook's factory, for one market: `token` priced by `asset`, with the
///      hook's own PoolManager and feed. The float sits as ERC-6909 USDC claims in the
///      PoolManager; the hook is this vault's operator so it can book buys and pay sells inside
///      the swap, and reports each one through onBuy / onSell. Shares use a virtual offset so a
///      first depositor cannot inflate the share price against the next one. Escrowed USDC sits
///      in this contract outside the float; escrowed shares stay in the supply, so they carry
///      losses until they are claimed. Pausing the market on the hook stops mints, not this pool.
contract TroyMintPool is ERC20, IUnlockCallback {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    /// @dev One slot. `shares` is the most the deposit can mint (its price at the request).
    struct DepositRequest {
        uint104 amount;  // USDC escrowed
        uint112 shares;
        uint40 readyAt;
    }

    /// @dev One slot. `amount` is the most the shares can pay (their value at the request).
    struct WithdrawRequest {
        uint112 shares;  // shares escrowed
        uint104 amount;
        uint40 readyAt;
    }

    uint256 internal constant OFFSET = 1e6; // virtual shares (and 1 virtual quote unit)
    uint32 public constant MIN_DELAY = 5 minutes;
    uint32 public constant MAX_DELAY = 7 days;
    uint16 public constant MAX_FEE_BPS = 100; // 1% each way
    /// @notice The float covers at least 110% of what holders are owed after every mint and
    ///         every withdrawal, so a mark move of up to 9% cannot take NAV below zero right
    ///         after either.
    uint16 public constant MIN_COVERAGE_BPS = 11_000;
    uint16 public constant MAX_COVERAGE_BPS = 30_000;
    /// @notice A deposit request nobody claimed this long after it was due can be taken back.
    uint32 public constant CANCEL_AFTER = 1 days;
    /// @notice A deposit claim goes through only while a share is worth at least 99.5% of its
    ///         value at the request. Half a percent lets ordinary ticks through; with the fee
    ///         (1% at most, 0.2% at launch) it bounds what a claim can cost its depositor.
    uint16 public constant DROP_TOLERANCE_BPS = 50;
    /// @notice No deposits while a share is worth less than half of par.
    uint16 public constant FLOOR_BPS = 5_000;

    IPoolManager public immutable pm;
    address public immutable hook;
    address public immutable quote;
    address public immutable token;      // the market's token, minted only by the hook
    IMintPoolFeed public immutable feed;
    uint32 public immutable asset;
    uint16 public immutable minCoverageBps;
    uint32 public immutable delay;       // seconds between a request and its claim
    uint16 public immutable feeBps;      // charged on deposits and on withdrawals, kept by the pool
    uint8 internal immutable qDec;
    uint8 internal immutable tDec;

    /// @notice The USDC float, in quote units: what this pool booked itself.
    uint256 public float;

    mapping(address => DepositRequest) public depositRequests;
    mapping(address => WithdrawRequest) public withdrawRequests;

    event DepositRequested(address indexed owner, uint256 amount, uint256 maxShares, uint256 readyAt);
    event DepositCancelled(address indexed owner, uint256 amount);
    event Deposit(address indexed from, uint256 amount, uint256 shares);
    event WithdrawRequested(address indexed owner, uint256 shares, uint256 maxAmount, uint256 readyAt);
    event Withdraw(address indexed to, uint256 shares, uint256 amount);

    error NotPoolManager();
    error NotHook();
    error StalePrice();
    error PoolUnderwater();
    error CoverageTooLow();
    error InsufficientFloat();
    error SharePriceFell();
    error BelowFloor();
    error ZeroAmount();
    error BadConfig();
    error NothingRequested();
    error NotReady();
    error NotMarketVault();

    /// @dev The PoolManager and the feed are read from the hook, never passed in.
    constructor(address _hook, address _quote, address _token, uint32 _asset, MintPoolTerms memory t, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
    {
        if (t.minCoverageBps < MIN_COVERAGE_BPS || t.minCoverageBps > MAX_COVERAGE_BPS) revert BadConfig();
        if (t.delay < MIN_DELAY || t.delay > MAX_DELAY || t.feeBps > MAX_FEE_BPS) revert BadConfig();
        IPoolManager _pm = IMintPoolHook(_hook).poolManager();
        pm = _pm;
        hook = _hook;
        quote = _quote;
        token = _token;
        feed = IMintPoolHook(_hook).feed();
        asset = _asset;
        minCoverageBps = t.minCoverageBps;
        delay = t.delay;
        feeBps = t.feeBps;
        qDec = IMintPoolToken(_quote).decimals();
        tDec = IMintPoolToken(_token).decimals();
        _pm.setOperator(_hook, true);
    }

    /// @notice Shares carry 6 more decimals than the quote (the virtual offset), like ERC-4626.
    function decimals() public view override returns (uint8) {
        return qDec + 6;
    }

    // ------------------------------------------------------------------ reads

    /// @notice The address that created the market and sets its terms on the hook.
    function issuer() external view returns (address) {
        return IMintPoolHook(hook).issuerOf(address(this));
    }

    /// @notice Quote claims held in this pool's name beyond the float. Sent to it directly,
    ///         counted nowhere and paid to no one.
    function surplus() external view returns (uint256) {
        return pm.balanceOf(address(this), Currency.wrap(quote).toId()) - float;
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
        return int256(float) - int256(liability());
    }

    /// @notice Quote value of one whole share (10^decimals units), 0 when underwater.
    function sharePrice() external view returns (uint256) {
        int256 v = nav();
        if (v <= 0) return 0;
        return FullMath.mulDiv(10 ** (uint256(qDec) + 6), uint256(v) + 1, totalSupply() + OFFSET);
    }

    /// @notice NAV value of `shares` right now, before the withdrawal fee, the request-time cap
    ///         and the coverage check.
    function previewWithdrawFor(uint256 shares) external view returns (uint256) {
        int256 v = nav();
        if (v <= 0) return 0;
        return FullMath.mulDiv(shares, uint256(v) + 1, totalSupply() + OFFSET);
    }

    /// @dev Deposits are open only to the pool the hook recorded as its token's vault.
    function _onlyMarketVault() internal view {
        if (IMintPoolHook(hook).vaultOf(token) != address(this)) revert NotMarketVault();
    }

    function _fee(uint256 amount) internal view returns (uint256) {
        return FullMath.mulDivRoundingUp(amount, feeBps, 10_000);
    }

    /// @dev Shares `amount` buys at today's NAV, after the fee. Reverts while the pool is
    ///      underwater or a share is worth less than FLOOR_BPS of par (par: OFFSET shares per
    ///      quote unit).
    function _sharesFor(uint256 amount) internal view returns (uint256) {
        int256 v = nav();
        if (v < 0) revert PoolUnderwater();
        uint256 supply = totalSupply() + OFFSET;
        if ((uint256(v) + 1) * OFFSET * 10_000 < supply * FLOOR_BPS) revert BelowFloor();
        return FullMath.mulDiv(amount - _fee(amount), supply, uint256(v) + 1);
    }

    /// @dev Whether `nowShares` (the count at today's NAV) shows a share lost more than
    ///      DROP_TOLERANCE_BPS since the request that was good for `thenShares`.
    function _fell(uint256 nowShares, uint256 thenShares) internal pure returns (bool) {
        return nowShares * (10_000 - DROP_TOLERANCE_BPS) > thenShares * 10_000;
    }

    // ------------------------------------------------------------------- swaps

    /// @notice The hook reports a buy: `quoteIn` joined the float, and holders are now owed
    ///         `liabilityAfter` at the mark. Refused when the float would not cover that
    ///         times minCoverageBps.
    function onBuy(uint256 quoteIn, uint256 liabilityAfter) external {
        if (msg.sender != hook) revert NotHook();
        uint256 f = float + quoteIn;
        if (f * 10_000 < liabilityAfter * minCoverageBps) revert CoverageTooLow();
        float = f;
    }

    /// @notice The hook reports a sell: `quoteOut` leaves the float. Refused when the float
    ///         does not hold it.
    function onSell(uint256 quoteOut) external {
        if (msg.sender != hook) revert NotHook();
        uint256 f = float;
        if (quoteOut > f) revert InsufficientFloat();
        float = f - quoteOut;
    }

    // ----------------------------------------------------------------- deposits

    /// @notice Step 1 of a deposit: escrow USDC. Shares are minted by claimDeposit after `delay`.
    ///         Refused while the pool is underwater or a share is under the floor.
    ///         Asking again adds to the request and restarts its delay.
    /// @return maxShares the most this request can mint: its share count at today's NAV
    function requestDeposit(uint256 amount) external returns (uint256 maxShares) {
        if (amount == 0) revert ZeroAmount();
        _onlyMarketVault();
        maxShares = _sharesFor(amount);
        if (maxShares == 0) revert ZeroAmount();
        DepositRequest storage r = depositRequests[msg.sender];
        r.amount = (uint256(r.amount) + amount).toUint104();
        r.shares = (uint256(r.shares) + maxShares).toUint112();
        r.readyAt = uint40(block.timestamp + delay);
        IERC20(quote).safeTransferFrom(msg.sender, address(this), amount);
        emit DepositRequested(msg.sender, amount, maxShares, r.readyAt);
    }

    /// @notice Step 2 of a deposit, open to anyone once it is due: the escrowed USDC joins the
    ///         float and `owner` receives shares at NAV, never more than the request allowed.
    ///         Refused, with the request left open, while the pool is underwater, a share is
    ///         under the floor, or a share is worth more than DROP_TOLERANCE_BPS less than at
    ///         the request.
    function claimDeposit(address owner) external returns (uint256 shares) {
        DepositRequest memory r = depositRequests[owner];
        if (r.amount == 0) revert NothingRequested();
        if (block.timestamp < r.readyAt) revert NotReady();
        _onlyMarketVault();
        shares = _sharesFor(r.amount);
        if (_fell(shares, r.shares)) revert SharePriceFell();
        if (shares > r.shares) shares = r.shares;
        if (shares == 0) revert ZeroAmount();
        delete depositRequests[owner];
        float += r.amount;
        pm.unlock(abi.encode(true, uint256(r.amount), address(0)));
        _mint(owner, shares);
        emit Deposit(owner, r.amount, shares);
    }

    /// @notice Whether `owner`'s deposit request can be taken back now: at any time while a
    ///         claim would be refused for the pool's state (underwater, under the floor, or a
    ///         share fell past the tolerance since the request), and in every case once the
    ///         request has stayed unclaimed for CANCEL_AFTER past its due time.
    function canCancelDeposit(address owner) public view returns (bool) {
        DepositRequest memory r = depositRequests[owner];
        if (r.amount == 0) return false;
        if (block.timestamp >= uint256(r.readyAt) + CANCEL_AFTER) return true;
        if (feed.markPx(asset) == 0) return false;
        int256 v = nav();
        if (v < 0) return true;
        uint256 supply = totalSupply() + OFFSET;
        if ((uint256(v) + 1) * OFFSET * 10_000 < supply * FLOOR_BPS) return true;
        return _fell(FullMath.mulDiv(r.amount - _fee(r.amount), supply, uint256(v) + 1), r.shares);
    }

    /// @notice Take back a deposit request (see canCancelDeposit). No fee.
    function cancelDeposit() external returns (uint256 amount) {
        if (depositRequests[msg.sender].amount == 0) revert NothingRequested();
        if (!canCancelDeposit(msg.sender)) revert NotReady();
        amount = depositRequests[msg.sender].amount;
        delete depositRequests[msg.sender];
        IERC20(quote).safeTransfer(msg.sender, amount);
        emit DepositCancelled(msg.sender, amount);
    }

    // -------------------------------------------------------------- withdrawals

    /// @notice Step 1 of a withdrawal: escrow shares. They stop earning from here on and still
    ///         carry losses until claimWithdraw pays them after `delay`. A request is final.
    ///         Asking again adds to the request and restarts its delay.
    /// @return maxAmount the most these shares can pay before the fee: their NAV value today
    function requestWithdraw(uint256 shares) external returns (uint256 maxAmount) {
        if (shares == 0) revert ZeroAmount();
        int256 v = nav();
        if (v <= 0) revert PoolUnderwater();
        maxAmount = FullMath.mulDiv(shares, uint256(v) + 1, totalSupply() + OFFSET);
        if (maxAmount == 0) revert ZeroAmount();
        WithdrawRequest storage r = withdrawRequests[msg.sender];
        r.shares = (uint256(r.shares) + shares).toUint112();
        r.amount = (uint256(r.amount) + maxAmount).toUint104();
        r.readyAt = uint40(block.timestamp + delay);
        _transfer(msg.sender, address(this), shares);
        emit WithdrawRequested(msg.sender, shares, maxAmount, r.readyAt);
    }

    /// @notice Step 2 of a withdrawal, open to anyone once it is due: burns `owner`'s escrowed
    ///         shares and pays their NAV value, never more than the request allowed, minus the
    ///         fee. The float left behind must still cover everything token holders are owed,
    ///         times minCoverageBps: when it cannot spare the whole payout, the claim pays the
    ///         part it can and the remaining shares stay due, claimable again at any time.
    function claimWithdraw(address owner) external returns (uint256 amount) {
        WithdrawRequest memory r = withdrawRequests[owner];
        if (r.shares == 0) revert NothingRequested();
        if (block.timestamp < r.readyAt) revert NotReady();
        uint256 f = float;
        uint256 owed = liability();
        if (f <= owed) revert PoolUnderwater();
        uint256 shares = r.shares;
        uint256 gross = FullMath.mulDiv(shares, f - owed + 1, totalSupply() + OFFSET);
        if (gross > r.amount) gross = r.amount;
        amount = gross - _fee(gross);

        uint256 keep = FullMath.mulDivRoundingUp(owed, minCoverageBps, 10_000);
        uint256 room = f > keep ? f - keep : 0;
        if (amount > room) {
            uint256 part = FullMath.mulDiv(shares, room, amount);
            if (part == 0) revert CoverageTooLow();
            gross = FullMath.mulDiv(gross, part, shares);
            amount = gross - _fee(gross);
            if (amount > room) amount = room;
            WithdrawRequest storage left = withdrawRequests[owner];
            left.shares = uint112(shares - part);
            left.amount = uint104(r.amount - FullMath.mulDivRoundingUp(r.amount, part, shares));
            shares = part;
        } else {
            delete withdrawRequests[owner];
        }
        if (amount == 0) revert ZeroAmount();
        _burn(address(this), shares);
        float = f - amount;
        pm.unlock(abi.encode(false, amount, owner));
        emit Withdraw(owner, shares, amount);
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
