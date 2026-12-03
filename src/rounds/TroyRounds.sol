// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ITroyFeed} from "./ITroyFeed.sol";

/// @title TroyRounds
/// @notice Pari-mutuel up/down rounds on Troy Oracle prices, staked in native HYPE.
///
/// @dev Round model
///      - A market is (asset, period). The period is fixed when the market is added; a 15 or
///        60 minute version of an asset is a separate market. Rounds are aligned to period
///        boundaries: round `L` locks at `L` (a multiple of the period) and closes at `L + P`.
///      - Exactly one round per market takes entries at any time: round `L` is open while
///        `L - cutoff - P < now <= L - cutoff`.
///      - Prices are recorded once per boundary, not per round. The print recorded at boundary
///        `B` is the close price of round `B - P` and the lock price of round `B`, so one
///        `advance(market)` call settles round N and locks round N+1.
///      - A boundary takes the feed's latest print if that print's own timestamp `at` is in
///        `[B, B + maxLag]`. If the print is older than `B` and `B + maxLag` has passed, or the
///        print is newer than `B + maxLag` (nobody recorded in time), the boundary is void and
///        every round using it refunds. Freshness is judged from `at`, never from block time;
///        block time only decides that a missing print can no longer arrive.
///      - Outcome: close > lock = Up, close < lock = Down. A tie, a one-sided round, a void
///        boundary or a round voided by a pause refunds everyone in full, with no rake.
///
///      Money
///      - Rake = min(totalPool * rakeBps / 1e4, losingPool), so a winner never gets back less
///        than their stake. Winners split totalPool - rake pro rata to their winning stake.
///      - Referrers earn `refBps` of the rake attributable to the stake they brought
///        (rake * referredStake / totalPool). The rest of the rake accrues to the treasury.
///      - rakeBps and refBps are snapshotted into a round at its first stake.
///      - Everything is pull based. Rounding leaves at most a few wei per round in the
///        contract (one wei per winner / referrer at most); it is never withdrawable.
///
///      Owner powers (two-step ownership, cannot be renounced)
///      - add markets, set caps, set rake within RAKE_CAP / REF_CAP, set the treasury, pause.
///      - Pausing stops new stakes and refunds the rounds that are not locked yet. Rounds that
///        are already locked run to the oracle as normal. The owner cannot move user funds,
///        cannot pick prices and cannot change the outcome of a locked round. maxLag and the
///        entry cutoff are immutable so the owner cannot widen or narrow what counts as a valid
///        print after people have staked.
contract TroyRounds is Ownable2Step, ReentrancyGuardTransient {
    // ------------------------------------------------------------------ types

    enum Status {
        Pending,
        Up,
        Down,
        Refund
    }

    /// Result of trying to record a boundary.
    enum Rec {
        Recorded,
        Voided,
        NotYet,
        Already
    }

    struct Market {
        uint32 asset; // Troy Oracle asset id
        uint32 period; // seconds, fixed
        bool exists;
        bool paused;
        uint96 minStake; // wei, per stake call
        uint120 maxWallet; // wei, per wallet per round (both sides together)
        uint120 maxSide; // wei, per side per round
    }

    /// Two slots. Pools are bounded by maxSide (uint120).
    struct Round {
        uint128 up;
        uint128 down;
        uint128 referred; // stake that came with a referrer
        uint16 rakeBps; // snapshot at first stake
        uint16 refBps; // snapshot at first stake
        Status status;
        bool snap; // rake snapshot taken
    }

    struct Position {
        uint120 up;
        uint120 down;
        bool claimed;
    }

    /// A recorded boundary print. state: 0 none, 1 price, 2 void.
    struct Print {
        uint64 price;
        uint40 at;
        uint8 state;
    }

    // ---------------------------------------------------------------- constants

    uint16 public constant RAKE_CAP = 500; // 5% of the pool, hard ceiling
    uint16 public constant REF_CAP = 5000; // referrers get at most half the rake
    uint32 public constant MIN_PERIOD = 60;
    uint32 public constant MAX_PERIOD = 1 days;
    uint8 internal constant P_NONE = 0;
    uint8 internal constant P_PRICE = 1;
    uint8 internal constant P_VOID = 2;

    // ---------------------------------------------------------------- immutables

    ITroyFeed public immutable feed;
    /// @notice Largest accepted gap between a boundary and the print that records it.
    uint32 public immutable maxLag;
    /// @notice Entries for a round close this many seconds before its lock.
    uint32 public immutable entryCutoff;

    // ---------------------------------------------------------------- storage

    address public treasury;
    uint16 public rakeBps = 300;
    uint16 public refBps = 2000;
    /// @notice Booked treasury rake not yet sent.
    uint256 public rakeAccrued;

    Market[] internal _markets;
    mapping(uint256 roundId => Round) internal _rounds;
    mapping(uint256 roundId => mapping(address user => Position)) internal _positions;
    mapping(uint256 roundId => mapping(address referrer => uint256)) public referredBy;
    mapping(uint256 market => mapping(uint256 boundary => Print)) internal _prints;

    // ------------------------------------------------------------------ events

    event MarketAdded(uint256 indexed market, uint32 asset, uint32 period);
    event MarketPaused(uint256 indexed market, bool paused);
    event CapsSet(uint256 indexed market, uint96 minStake, uint120 maxWallet, uint120 maxSide);
    event RakeSet(uint16 rakeBps, uint16 refBps);
    event TreasurySet(address treasury);
    event Staked(uint256 indexed roundId, address indexed user, bool up, uint256 amount, address indexed referrer);
    /// @notice A boundary print was recorded: the lock of round `roundId` (and the close of the
    ///         round before it). `ok` false = void boundary, both rounds refund.
    event RoundLocked(uint256 indexed roundId, uint64 price, uint40 at, bool ok);
    event RoundSettled(uint256 indexed roundId, Status status, uint64 lockPrice, uint64 closePrice, uint256 rake);
    event RoundVoided(uint256 indexed roundId);
    event Claimed(uint256 indexed roundId, address indexed user, uint256 amount, bool refund);
    event ReferralClaimed(uint256 indexed roundId, address indexed referrer, uint256 amount);
    event RakeWithdrawn(address indexed to, uint256 amount);

    // ------------------------------------------------------------------ errors

    error ZeroAddress();
    error BadParams();
    error UnknownMarket();
    error MarketIsPaused();
    error BadRound();
    error EntriesClosed();
    error RoundNotOpen();
    error StakeTooSmall();
    error WalletCap();
    error SideCap();
    error NotYet();
    error AlreadyRecorded();
    error NothingToClaim();
    error TransferFailed();
    error NoRenounce();

    // ------------------------------------------------------------- constructor

    /// @param feed_ Troy Oracle (PoseidonFeed)
    /// @param owner_ admin (two-step transfer)
    /// @param treasury_ receives the treasury share of the rake
    /// @param maxLag_ seconds a print may trail its boundary, 5..300
    /// @param entryCutoff_ seconds before lock that entries close, 0..600
    constructor(ITroyFeed feed_, address owner_, address treasury_, uint32 maxLag_, uint32 entryCutoff_)
        Ownable(owner_)
    {
        if (address(feed_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (maxLag_ < 5 || maxLag_ > 300 || entryCutoff_ > 600) revert BadParams();
        feed = feed_;
        maxLag = maxLag_;
        entryCutoff = entryCutoff_;
        treasury = treasury_;
        emit TreasurySet(treasury_);
        emit RakeSet(300, 2000);
    }

    // ------------------------------------------------------------------- admin

    /// @notice Add a market. The period must be long enough that a round's lock and close
    ///         windows never overlap and entries are open for at least one maxLag.
    function addMarket(uint32 asset, uint32 period, uint96 minStake, uint120 maxWallet, uint120 maxSide)
        external
        onlyOwner
        returns (uint256 market)
    {
        if (period < MIN_PERIOD || period > MAX_PERIOD || period < 2 * maxLag || period <= entryCutoff) {
            revert BadParams();
        }
        _checkCaps(minStake, maxWallet, maxSide);
        market = _markets.length;
        if (market > type(uint32).max) revert BadParams();
        _markets.push(Market(asset, period, true, false, minStake, maxWallet, maxSide));
        emit MarketAdded(market, asset, period);
        emit CapsSet(market, minStake, maxWallet, maxSide);
    }

    /// @notice Change the launch caps of a market. Applies to new stakes only.
    function setCaps(uint256 market, uint96 minStake, uint120 maxWallet, uint120 maxSide) external onlyOwner {
        Market storage mk = _market(market);
        _checkCaps(minStake, maxWallet, maxSide);
        (mk.minStake, mk.maxWallet, mk.maxSide) = (minStake, maxWallet, maxSide);
        emit CapsSet(market, minStake, maxWallet, maxSide);
    }

    /// @notice Pause or resume a market. Pausing stops new stakes and refunds every round of the
    ///         market that is not locked yet (the open round, and the round in its entry cutoff).
    ///         Locked rounds still settle from the oracle; claims are never paused.
    function setPaused(uint256 market, bool paused) external onlyOwner {
        Market storage mk = _market(market);
        if (mk.paused == paused) return;
        mk.paused = paused;
        if (paused) {
            uint256 p = mk.period;
            uint256 open = _openLock(p, block.timestamp);
            _void(_id(market, open));
            if (open - p > block.timestamp) _void(_id(market, open - p));
        }
        emit MarketPaused(market, paused);
    }

    /// @notice Set the rake (bps of the pool, <= RAKE_CAP) and the referrer share (bps of the
    ///         rake, <= REF_CAP). Rounds keep the values they had at their first stake.
    function setRake(uint16 rakeBps_, uint16 refBps_) external onlyOwner {
        if (rakeBps_ > RAKE_CAP || refBps_ > REF_CAP) revert BadParams();
        (rakeBps, refBps) = (rakeBps_, refBps_);
        emit RakeSet(rakeBps_, refBps_);
    }

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert ZeroAddress();
        treasury = t;
        emit TreasurySet(t);
    }

    /// @notice Ownership can be handed over (two steps) but never dropped: a market with no
    ///         owner could not be paused.
    function renounceOwnership() public view override onlyOwner {
        revert NoRenounce();
    }

    // ------------------------------------------------------------------- stake

    /// @notice Stake msg.value on Up or Down in round `roundId`, which must be the open round of
    ///         its market (see `currentRounds`). Naming the round protects a slow transaction from
    ///         landing in the next one.
    /// @param referrer optional builder / referrer address (0 = none; your own address is ignored)
    function stake(uint256 roundId, bool up, address referrer) external payable {
        (uint256 m, uint256 lockAt) = _split(roundId);
        Market memory mk = _marketView(m);
        if (mk.paused) revert MarketIsPaused();
        if (lockAt % mk.period != 0 || lockAt < entryCutoff + mk.period) revert BadRound();
        uint256 deadline = lockAt - entryCutoff;
        if (block.timestamp > deadline) revert EntriesClosed();
        if (block.timestamp <= deadline - mk.period) revert RoundNotOpen();
        uint256 amount = msg.value;
        if (amount == 0 || amount < mk.minStake) revert StakeTooSmall();

        Round storage r = _rounds[roundId];
        if (r.status != Status.Pending) revert RoundNotOpen(); // voided by a pause
        Position storage pos = _positions[roundId][msg.sender];
        if (uint256(pos.up) + pos.down + amount > mk.maxWallet) revert WalletCap();
        if (up) {
            uint256 side = uint256(r.up) + amount;
            if (side > mk.maxSide) revert SideCap();
            r.up = uint128(side);
            pos.up += uint120(amount);
        } else {
            uint256 side = uint256(r.down) + amount;
            if (side > mk.maxSide) revert SideCap();
            r.down = uint128(side);
            pos.down += uint120(amount);
        }
        if (!r.snap) {
            r.snap = true;
            r.rakeBps = rakeBps;
            r.refBps = refBps;
        }
        if (referrer == msg.sender) referrer = address(0);
        if (referrer != address(0)) {
            r.referred += uint128(amount);
            referredBy[roundId][referrer] += amount;
        }
        emit Staked(roundId, msg.sender, up, amount, referrer);
    }

    // ------------------------------------------------------------ lock & settle

    /// @notice Keeper entry point: record the latest boundary of a market, which settles the
    ///         round closing there and locks the round starting there. Also voids the previous
    ///         boundary if nobody recorded it, so an older round cannot stay pending.
    function advance(uint256 market) external {
        Rec r = _advance(market);
        if (r == Rec.NotYet) revert NotYet();
        if (r == Rec.Already) revert AlreadyRecorded();
    }

    /// @notice `advance` for several markets; markets that are not ready or already done are
    ///         skipped. Returns how many boundaries were recorded (priced or void).
    function advanceMany(uint256[] calldata markets) external returns (uint256 done) {
        for (uint256 i; i < markets.length; ++i) {
            Rec r = _advance(markets[i]);
            if (r == Rec.Recorded || r == Rec.Voided) ++done;
        }
    }

    /// @notice Record the lock print of a round (permissionless).
    function lock(uint256 roundId) external {
        (uint256 m, uint256 l) = _split(roundId);
        Market memory mk = _marketView(m);
        if (l % mk.period != 0) revert BadRound();
        Rec r = _record(m, l, mk);
        if (r == Rec.NotYet) revert NotYet();
        if (r == Rec.Already) revert AlreadyRecorded();
    }

    /// @notice Record the close print of a round (and its lock print if nobody did), settling it.
    function settle(uint256 roundId) external {
        (uint256 m, uint256 l) = _split(roundId);
        Market memory mk = _marketView(m);
        if (l % mk.period != 0) revert BadRound();
        if (_prints[m][l].state == P_NONE) {
            if (_record(m, l, mk) == Rec.NotYet) revert NotYet();
        }
        Rec r = _record(m, l + mk.period, mk);
        if (r == Rec.NotYet) revert NotYet();
        if (r == Rec.Already) revert AlreadyRecorded();
    }

    // ------------------------------------------------------------------- claims

    /// @notice Pay out winnings and refunds of the caller in the given rounds. Rounds that are
    ///         pending, lost or already claimed are skipped. Reverts if nothing is paid.
    function claim(uint256[] calldata roundIds) external nonReentrant returns (uint256 total) {
        for (uint256 i; i < roundIds.length; ++i) {
            uint256 id = roundIds[i];
            Position storage pos = _positions[id][msg.sender];
            if (pos.claimed) continue;
            Round memory r = _rounds[id];
            (uint256 amount, bool refund) = _owed(r, pos.up, pos.down);
            if (amount == 0) continue;
            pos.claimed = true;
            total += amount;
            emit Claimed(id, msg.sender, amount, refund);
        }
        if (total == 0) revert NothingToClaim();
        _send(msg.sender, total);
    }

    /// @notice Pay the caller's referrer share in the given settled rounds.
    function claimReferral(uint256[] calldata roundIds) external nonReentrant returns (uint256 total) {
        for (uint256 i; i < roundIds.length; ++i) {
            uint256 id = roundIds[i];
            uint256 brought = referredBy[id][msg.sender];
            if (brought == 0) continue;
            Round memory r = _rounds[id];
            if (r.status == Status.Pending) continue;
            referredBy[id][msg.sender] = 0;
            if (r.status == Status.Refund) continue;
            uint256 amount = _refShare(r, brought);
            if (amount == 0) continue;
            total += amount;
            emit ReferralClaimed(id, msg.sender, amount);
        }
        if (total == 0) revert NothingToClaim();
        _send(msg.sender, total);
    }

    /// @notice Send the booked treasury rake to the treasury. Anyone can call.
    function withdrawRake() external nonReentrant {
        uint256 amount = rakeAccrued;
        if (amount == 0) revert NothingToClaim();
        rakeAccrued = 0;
        address to = treasury;
        emit RakeWithdrawn(to, amount);
        _send(to, amount);
    }

    // -------------------------------------------------------------------- views

    function marketCount() external view returns (uint256) {
        return _markets.length;
    }

    function marketInfo(uint256 market) external view returns (Market memory) {
        return _marketView(market);
    }

    /// @notice Round id of (market, lockTime).
    function idOf(uint256 market, uint256 lockTime) external pure returns (uint256) {
        return _id(market, lockTime);
    }

    /// @notice The round taking entries, the live round (locked, not closed) and the round that
    ///         closed last (settles at the next boundary record), plus when entries close.
    function currentRounds(uint256 market)
        external
        view
        returns (uint256 openId, uint256 liveId, uint256 closingId, uint256 entryDeadline)
    {
        uint256 p = _marketView(market).period;
        uint256 open = _openLock(p, block.timestamp);
        uint256 live = (block.timestamp / p) * p; // latest boundary <= now
        openId = _id(market, open);
        liveId = _id(market, live);
        closingId = _id(market, live >= p ? live - p : 0);
        entryDeadline = open - entryCutoff;
    }

    /// @notice Everything the UI shows for a round.
    function roundInfo(uint256 id)
        external
        view
        returns (
            Round memory r,
            uint256 lockTime,
            uint256 closeTime,
            Print memory lockPrint,
            Print memory closePrint,
            Status outcome
        )
    {
        (uint256 m, uint256 l) = _split(id);
        uint256 p = _marketView(m).period;
        r = _rounds[id];
        lockTime = l;
        closeTime = l + p;
        lockPrint = _prints[m][l];
        closePrint = _prints[m][l + p];
        outcome = r.status;
        // A round without stakes is never written; report what it resolved to.
        if (outcome == Status.Pending && lockPrint.state != P_NONE && closePrint.state != P_NONE) {
            outcome = _outcome(r, lockPrint, closePrint);
        }
    }

    function boundaryPrint(uint256 market, uint256 boundary) external view returns (Print memory) {
        return _prints[market][boundary];
    }

    /// @notice What 1 HYPE staked on each side would return if that side wins, 1e18 = 1x, at
    ///         the current pools. 0 when that side has no stake (it cannot win anything yet).
    function multipliers(uint256 id) external view returns (uint256 upX, uint256 downX) {
        Round memory r = _rounds[id];
        (uint16 rb,) = _bps(r);
        uint256 total = uint256(r.up) + r.down;
        if (r.up != 0) upX = Math.mulDiv(total - _rake(total, r.down, rb), 1e18, r.up);
        if (r.down != 0) downX = Math.mulDiv(total - _rake(total, r.up, rb), 1e18, r.down);
    }

    /// @notice Payout if `amount` more is staked on `up` and that side wins, at current pools.
    function quote(uint256 id, bool up, uint256 amount) external view returns (uint256 payout) {
        Round memory r = _rounds[id];
        (uint16 rb,) = _bps(r);
        uint256 mine = uint256(up ? r.up : r.down) + amount;
        uint256 other = up ? r.down : r.up;
        if (mine == 0) return 0;
        uint256 total = mine + other;
        payout = Math.mulDiv(amount, total - _rake(total, other, rb), mine);
    }

    function positionOf(uint256 id, address user)
        external
        view
        returns (Position memory pos, uint256 claimableNow, bool refund)
    {
        pos = _positions[id][user];
        if (!pos.claimed) (claimableNow, refund) = _owed(_rounds[id], pos.up, pos.down);
    }

    /// @notice Total claimable by `user` over `ids` right now.
    function claimable(address user, uint256[] calldata ids) external view returns (uint256 total) {
        for (uint256 i; i < ids.length; ++i) {
            Position memory pos = _positions[ids[i]][user];
            if (pos.claimed) continue;
            (uint256 a,) = _owed(_rounds[ids[i]], pos.up, pos.down);
            total += a;
        }
    }

    /// @notice Referral share claimable by `referrer` over `ids` right now.
    function referralClaimable(address referrer, uint256[] calldata ids) external view returns (uint256 total) {
        for (uint256 i; i < ids.length; ++i) {
            Round memory r = _rounds[ids[i]];
            if (r.status == Status.Up || r.status == Status.Down) total += _refShare(r, referredBy[ids[i]][referrer]);
        }
    }

    // ---------------------------------------------------------------- internals

    function _advance(uint256 m) internal returns (Rec) {
        Market memory mk = _marketView(m);
        uint256 p = mk.period;
        uint256 b = (block.timestamp / p) * p;
        // A boundary nobody recorded would leave its rounds pending: it can only be void now.
        if (b >= p && _prints[m][b - p].state == P_NONE) _record(m, b - p, mk);
        return _record(m, b, mk);
    }

    /// @dev Records boundary `b` of market `m` from the feed's latest print, then settles the
    ///      rounds that this boundary completes.
    function _record(uint256 m, uint256 b, Market memory mk) internal returns (Rec res) {
        if (_prints[m][b].state != P_NONE) return Rec.Already;
        if (b > block.timestamp) return Rec.NotYet;
        (bool ok, uint64 px, uint40 at) = _read(mk.asset);
        uint256 lagEnd = b + maxLag;
        Print memory pr;
        if (ok && at >= b && at <= lagEnd && px != 0) {
            pr = Print(px, at, P_PRICE);
            res = Rec.Recorded;
        } else if (block.timestamp > lagEnd) {
            // No valid print can still arrive: a later push carries at >= now > lagEnd.
            pr = Print(0, ok ? at : 0, P_VOID);
            res = Rec.Voided;
        } else {
            return Rec.NotYet; // the feed has not printed past the boundary yet
        }
        _prints[m][b] = pr;
        emit RoundLocked(_id(m, b), pr.price, pr.at, res == Rec.Recorded);

        uint256 p = mk.period;
        if (b >= p) _finalize(m, b - p, p); // round closing at b
        if (_prints[m][b + p].state != P_NONE) _finalize(m, b, p); // late lock record
    }

    /// @dev Latest feed print. A reverting or malformed feed reads as no print.
    function _read(uint32 asset) internal view returns (bool ok, uint64 px, uint40 at) {
        (bool s, bytes memory d) = address(feed).staticcall(abi.encodeCall(ITroyFeed.ticks, (asset)));
        if (!s || d.length < 160) return (false, 0, 0);
        uint256 mark;
        uint256 t;
        assembly {
            mark := mload(add(d, 32))
            t := mload(add(d, 160))
        }
        if (mark > type(uint64).max || t > type(uint40).max) return (false, 0, 0);
        return (true, uint64(mark), uint40(t));
    }

    /// @dev Settle round `l` once both of its prints are recorded.
    function _finalize(uint256 m, uint256 l, uint256 p) internal {
        uint256 id = _id(m, l);
        Round storage rs = _rounds[id];
        Round memory r = rs;
        if (r.status != Status.Pending) return;
        Print memory a = _prints[m][l];
        Print memory z = _prints[m][l + p];
        if (a.state == P_NONE || z.state == P_NONE) return;
        Status s = _outcome(r, a, z);
        uint256 rake;
        if (uint256(r.up) + r.down != 0) {
            rs.status = s;
            if (s == Status.Up || s == Status.Down) {
                uint256 total = uint256(r.up) + r.down;
                rake = _rake(total, s == Status.Up ? r.down : r.up, r.rakeBps);
                uint256 carve = r.referred == 0 ? 0 : Math.mulDiv(rake * r.refBps, r.referred, 10_000 * total);
                rakeAccrued += rake - carve;
            }
        }
        emit RoundSettled(id, s, a.price, z.price, rake);
    }

    function _outcome(Round memory r, Print memory a, Print memory z) internal pure returns (Status) {
        if (a.state != P_PRICE || z.state != P_PRICE) return Status.Refund;
        if (r.up == 0 || r.down == 0) return Status.Refund;
        if (z.price > a.price) return Status.Up;
        if (z.price < a.price) return Status.Down;
        return Status.Refund;
    }

    /// @dev What a position is owed in a settled round. Pending or lost = 0.
    function _owed(Round memory r, uint256 up, uint256 down) internal pure returns (uint256, bool) {
        if (r.status == Status.Refund) return (up + down, true);
        if (r.status == Status.Pending) return (0, false);
        uint256 total = uint256(r.up) + r.down;
        if (r.status == Status.Up) {
            if (up == 0) return (0, false);
            return (Math.mulDiv(up, total - _rake(total, r.down, r.rakeBps), r.up), false);
        }
        if (down == 0) return (0, false);
        return (Math.mulDiv(down, total - _rake(total, r.up, r.rakeBps), r.down), false);
    }

    function _refShare(Round memory r, uint256 brought) internal pure returns (uint256) {
        uint256 total = uint256(r.up) + r.down;
        uint256 rake = _rake(total, r.status == Status.Up ? r.down : r.up, r.rakeBps);
        return Math.mulDiv(rake * r.refBps, brought, 10_000 * total);
    }

    /// @dev Rake on the whole pool, capped at the losing pool so winners never lose money.
    function _rake(uint256 total, uint256 losing, uint256 bps) internal pure returns (uint256 rk) {
        rk = total * bps / 10_000;
        if (rk > losing) rk = losing;
    }

    /// @dev The rake a round uses: its snapshot, or the live values before its first stake.
    function _bps(Round memory r) internal view returns (uint16, uint16) {
        return r.snap ? (r.rakeBps, r.refBps) : (rakeBps, refBps);
    }

    function _void(uint256 id) internal {
        Round storage r = _rounds[id];
        if (r.status != Status.Pending) return;
        r.status = Status.Refund;
        emit RoundVoided(id);
    }

    /// @dev The round taking entries at time t: the smallest lock L (multiple of p) with
    ///      L - cutoff >= t.
    function _openLock(uint256 p, uint256 t) internal view returns (uint256) {
        return ((t + entryCutoff + p - 1) / p) * p;
    }

    function _send(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    function _checkCaps(uint96 minStake, uint120 maxWallet, uint120 maxSide) internal pure {
        if (maxWallet == 0 || maxSide == 0 || minStake > maxWallet || maxWallet > maxSide) revert BadParams();
    }

    function _market(uint256 m) internal view returns (Market storage mk) {
        if (m >= _markets.length) revert UnknownMarket();
        mk = _markets[m];
    }

    function _marketView(uint256 m) internal view returns (Market memory) {
        if (m >= _markets.length) revert UnknownMarket();
        return _markets[m];
    }

    function _id(uint256 m, uint256 lockTime) internal pure returns (uint256) {
        return (m << 64) | lockTime;
    }

    function _split(uint256 id) internal pure returns (uint256 m, uint256 lockTime) {
        m = id >> 64;
        lockTime = uint64(id);
    }
}
