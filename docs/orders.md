# Troy Orders

`src/orders/` — status: built and tested locally (`test/orders/`), **not deployed**.

Stop-loss, limit-buy and dip-bid orders for any coin on Elysium, in any Uniswap v4 pool,
including pools that belong to other launchpads and run their own hooks (Montra and the like).
The user escrows the input in the order. A keeper fills the order once its trigger price is
crossed. The output goes straight to the user. The keeper can fill an order; it can never
withdraw or redirect funds.

| File | Role |
|---|---|
| `TroyOrders.sol` | escrow, place / cancel / execute, swap through `PoolManager.unlock`, fee |
| `IPriceSource.sol` | the one read an order triggers on |
| `OracleSource.sol` | Troy Oracle adapter: Hyperliquid prices pushed onchain (PoseidonFeed) |
| `PoolTwapSource.sol` | memecoin adapter: the pool's own TWAP from `PriceHistory` |

## How it works

### Price unit

Every source returns the **price of one whole currency0 in whole currency1** of the order's
pool, decimals-adjusted, scaled 1e18. For a HYPE/USDC pool with HYPE at $65 that is `65e18`,
whatever the token decimals are. This is the same unit as `PriceHistory.twap` for pool feeds.
`triggerPx` is written in this unit. The UI converts "stop HYPE at $60" to it.

### Order kinds

| Kind | What the user means | Fires when (p = currency1 per currency0) |
|---|---|---|
| `STOP_LOSS`, selling currency0 | sell when it falls to X | p <= trigger |
| `STOP_LOSS`, selling currency1 | sell when it falls to X | p >= trigger (currency1 got cheaper) |
| `LIMIT_BUY`, buying currency0 | buy at X or better | p <= trigger |
| `LIMIT_BUY`, buying currency1 | buy at X or better | p >= trigger |
| `DIP_BID` | a resting bid below the market | same as `LIMIT_BUY` |

The rule in code is one line: the order fires "at or below" when `(kind == STOP_LOSS) == zeroForOne`,
otherwise "at or above".

`DIP_BID` uses the limit-buy mechanism with one extra check: at placement the source is read
and the order is refused (`AlreadyTriggered`) if it would fill at once. A `LIMIT_BUY` above the
market is allowed and fills at the next keeper pass. The separate kind keeps the intent visible
to indexers and UIs and protects the user from a bid that was meant to rest but would market-buy.

### Lifecycle

1. **place(PlaceParams)**: pool key, direction, kind, amountIn, triggerPx, price source
   (address from the allowlist) and its `sourceParams`, max slippage (<= 30%), max price age
   (<= 300 s) and expiry. Native HYPE: send `amountIn` as value. ERC20: approve first. The fee
   rate in force is copied into the order. Input token decimals are read once and stored.
2. **cancel(id)**: order owner only, any time, full refund. Works with the oracle dead, the
   source delisted, the contract owner gone. **cancelTo(id, to)** is the same with the refund
   sent to another address, for an owner that cannot receive it (a contract without a payable
   receive, an address the input token has blacklisted).
3. **execute(id)**: an approved keeper or the order's owner. It checks, in order: open, caller,
   not expired, source price fresh (`updatedAt` within `maxPriceAge` and not in the future),
   trigger crossed. It then computes `minOut = sourceImpliedOut x (1 - maxSlippageBps)`, marks
   the order filled, swaps the full `amountIn` exact-input in the order's own pool through
   `PoolManager.unlock`, sends the protocol fee to the fee recipient and the rest to the order
   owner, and reverts unless the owner's net output is >= `minOut`.
   **execute(id, minOutFloor)** is the form keepers should use: the fill must also meet the
   keeper's own floor (the output it has just simulated, less a small tolerance). The floor can
   only raise the bound. Without it, anyone who trades in front of the keeper's transaction can
   take the whole slippage allowance.
4. **refundExpired(id)**: after expiry anyone may send the input back to the order's owner
   (keeper cleanup; the caller gets nothing).

Slippage is measured after the pool fee, any hook fee and the protocol fee. Set it above their
sum (for a 0.3% pool with 0.1% protocol fee, at least ~0.5% plus price impact).

### Price sources

**OracleSource (majors, stocks).** Reads Troy Oracle (`PoseidonFeed.oraclePx` for the price and `ticks(asset).at` for the push time; the feed deployed
on Elysium has no `updatedAt` getter).
`sourceParams` packs two legs, one per pool currency: a Hyperliquid asset id, or "stable at
$1.00". `OracleSource.encode(1, HYPE_ID, 2, 0)` prices a native-HYPE/USDC pool. Price =
leg0 / leg1. The pool is never read, so a wick in a thin Elysium pool cannot fire a stop
(`test_poolWick_oracleHolds_stopDoesNotFire`). PoseidonFeed returns 0 once a tick is older
than its own maxAge (30 s), which the adapter turns into `NoPrice`; the order's own
`maxPriceAge` applies on top.

**PoolTwapSource (memecoins).** Reads `PriceHistory.twap(feedId, window)` of a pool feed of the
order's own pool (checked: a feed of another pool is refused with `WrongPool`). The window and
`maxGap` are fixed per adapter instance (`new PoolTwapSource(history, window, maxGap)`); deploy
one per window you want to offer (e.g. 5 and 15 minutes). The adapter enforces three things
about the feed, because PriceHistory is sampled (a poke records the tick, and that sample
stands until the next poke):

- **capped** (`FeedNotCapped`): `maxTickMove` must be 1 to 500, so a push-poke-push-back in one
  transaction moves the record by at most ~5%;
- **dense** (`SparseHistory`): every gap between consecutive observations across the window,
  and from the newest one to now, must be <= `maxGap`. A feed that slept needs a full window of
  pokes before it answers again. The keeper pokes the feeds of the orders it watches, at least
  every `maxGap` seconds;
- **interval** (`BadInterval`): the feed's `minInterval` must be between `window / 120` and
  `maxGap`, which bounds the gas of the density check (one read per observation in the window)
  and keeps the feed able to be dense. For a 600 s window and a 60 s gap: `minInterval` 5 to 60,
  e.g. `createPoolFeedWith(key, 10, 500, 128)`.
 A 30-second wick to
twice the price does not fire a 20% stop on a 10-minute TWAP (`test_twap_wickDoesNotFireStop`);
a sustained move does.

## Trust assumptions

| Actor | Can | Cannot |
|---|---|---|
| Order owner | place, cancel any time (to itself or another address), fill own order | touch other orders |
| Keeper | choose *when* to fill a triggered order | choose recipient, amount, pool, price floor; cancel; withdraw |
| Contract owner (`Ownable2Step`) | set keepers, allowlist sources for new orders, set fee for new orders (<= 50 bps), set fee recipient | move escrow, change an open order's source, params or fee, block cancel |
| Price source | decide whether an order is triggered and its minOut | move funds (read through a `view` call) |
| Pool hook (third party) | charge fees, refuse swaps | make the order pay more than `amountIn` (checked) or deliver less than `minOut` (checked) |

There is no `sweep`, no upgrade, no pause and no function that sends escrowed funds anywhere
except to the order's owner or into that order's own swap. `escrowed[token]` tracks the open
input per token for monitoring.

What users do trust:

- **The price source they picked.** A wrong or manipulated price can trigger an order early
  and set a low `minOut`. Sources are allowlisted by the contract owner, chosen per order and
  frozen in it; delisting only affects new orders.
- **Troy Oracle's pusher and owner.** OracleSource is only as good as PoseidonFeed. The feed's
  owner can `reseed` any price without bounds, which fires stops and sets their `minOut`. Its per-push and
  per-window bounds limit how fast a bad pusher can move a price, but a compromised pusher
  can still walk a price over a few pushes and fire stops. This is the main centralised
  dependency until HyperCore reads ship.
- **Keepers for liveness.** Fills need someone to call `execute`. If keepers stop, the order
  owner can fill their own order or cancel it.

## Keeper design: permissioned, with owner self-fill

Chosen over "permissionless with a tip" because:

- **MEV.** Elysium's mempool is public and sandwich bots are active on it. Anyone who may call
  `execute` can push the pool against the order, fill it, and back-run, extracting up to the
  full slippage allowance on every fill. A permissionless executor has every reason to do
  exactly that; a named keeper is accountable and can be removed. The `minOut` bound holds in
  both designs; this choice only decides who is likely to use the room it leaves.
- **No tip asset.** A tip would be paid in the input token or native HYPE per order and priced
  by someone; the keeper is paid from the protocol fee instead.
- **Liveness stays with the user.** The order owner can always call `execute` on their own
  order, and `cancel` never depends on a keeper or the contract owner.

## Fee

`feeBps`, default 10 (0.10%), owner-settable, hard cap `MAX_FEE_BPS = 50`. Taken in the
output token, from the swap output, inside the unlock (`take` to the fee recipient). The rate
is snapshotted at placement, so raising the fee never touches open orders. Fee 0 is allowed.

## Known limits (v1)

- **All-or-nothing fills.** No partial fills: if the pool consumes less than `amountIn`
  (liquidity runs out) `execute` reverts with `PartialFill`. Large orders in thin pools
  simply wait or are cancelled.
- **Stops are stop-limits.** In a crash where the pool trades further below the source price
  than `maxSlippageBps`, the stop does not fill (`BelowMinOut`). No order type can guarantee a
  fill at the trigger; this one guarantees the floor instead.
- **Single-hop.** One pool per order; no multi-hop routing.
- **Fee-on-transfer and rebasing tokens.** Fee-on-transfer input is refused at placement (the
  received amount must equal `amountIn`). A fee-on-transfer *output* token reaches the owner
  net of its own tax, after the `minOut` check. Rebasing input tokens are not supported: a
  negative rebase leaves the last orders of that token underfunded.
- **Recipients that refuse funds.** An owner that cannot receive native HYPE (or a token that
  blacklists the owner) cannot be filled or refunded by `cancel` / `refundExpired`; the owner
  gets the input back with `cancelTo`. A fee recipient that refuses the output token blocks
  fills (not cancels) until the contract owner changes it.
- **Hooks that refuse foreign routers.** A launchpad hook that only allows swaps from its own
  router will revert every fill; such pools cannot be used. Montra's hook does accept direct
  PoolManager swaps from a contract (fork-tested), at about 3% per side all-in, so orders in
  Montra pools need `maxSlippageBps` above ~350.
- **TWAP needs pokes and history.** `PoolTwapSource` reverts until the feed's buffer covers a
  full window (`TooOld`) and whenever a gap in the window exceeds `maxGap` (`SparseHistory`). A capped feed lags a real move larger
  than its cap by `move / maxTickMove` pokes, which delays stops on the way down.
- **Stable legs.** An OracleSource leg marked stable is assumed to be exactly $1.00; a depeg
  of that token is invisible to the order.
- **Keeper timing.** Within the slippage band, the keeper decides the moment and can, if
  malicious, arrange the pool against the order. Bound: `maxSlippageBps`.

## After the HyperCore upgrade

When Elysium ships native HyperCore reads (`EL1Read`, see `src/oracle/IHyperCoreReader.sol`
and `EL1ReadAdapter.sol`):

- Add a `CoreOracleSource` adapter that reads `oraclePx` from the precompile adapter and
  returns `coreTimestamp()` as `updatedAt`. Allowlist it; new orders pick it. Nothing in
  `TroyOrders` changes, and orders already open keep the source they were placed with (users
  can cancel and re-place to move).
- PoseidonFeed's pusher then stops being a trust assumption for new orders; what remains is
  HyperCore's own oracle.
- Majors with HyperCore spot liquidity could fill there instead of in an Elysium pool. That is
  a new execution path (via TroyGate, as TroyTwap does), not a change to triggers or escrow,
  and is out of scope for v1.
- PriceHistory core feeds (`CoreOracle`) become available as a TWAP-of-Hyperliquid source for
  users who want a stop that ignores Hyperliquid wicks too; same adapter pattern as
  `PoolTwapSource`.

## Audit (adversarial review, December 2026)

Method: each finding got a failing test first, then a fix in `src/orders/`, then green.
Tests: `test/orders/TroyOrdersAudit.t.sol` (local) and `test/orders/fork/TroyOrders.fork.t.sol`
(Elysium mainnet fork).

### Findings, all fixed

| # | Severity | What | Fix |
|---|---|---|---|
| H-1 | High | **Dormant TWAP feed reads as fresh.** PriceHistory holds a sample until the next poke. A feed nobody poked for hours carries its last sample across the whole window, and one poke by anyone makes the newest observation "now". A stop then fires on an hours-old dip with `minOut` set from that old price; whoever trades in front of the fill takes the difference. The realistic case is the first order on a pool whose feed already existed. | `PoolTwapSource` walks the observations in the window and reverts with `SparseHistory` if any gap exceeds `maxGap`. |
| H-2 | High | **Uncapped feeds were accepted.** The cap was only advice. On an uncapped feed, swap-poke-swap-back in one transaction records any price for the cost of swap fees. | `PoolTwapSource` refuses feeds whose `maxTickMove` is 0 or above 500 (`FeedNotCapped`) and bounds `minInterval` (`BadInterval`). |
| H-3 | High (function, no loss) | **OracleSource could not read the deployed Troy Oracle.** It called `updatedAt(uint32)`, which the feed at `0x289e...dB22` does not have: every oracle-priced fill and every oracle dip-bid placement would have reverted on mainnet. Cancels were unaffected. Found by the fork test. | The adapter reads `ticks(asset).at`, present on the deployed feed and in `src/PoseidonFeed.sol`. |
| M-1 | Medium | **Fills were open to third-party sandwiches up to the full slippage allowance** (plus any gap between pool and source), because `minOut` is anchored to the source and `execute` took no other bound. The mempool is public. | `execute(id, minOutFloor)`: the keeper passes what it simulated; the fill must meet the higher bound. `execute(id)` is kept for owners. |
| L-1 | Low | `check()` could revert (it promises not to) and `execute` could never succeed when price x decimals-gap overflowed in `_fairOut` (`px * 10^(d1-d0)`). | The decimals factor is applied to the amount, which is bounded; `check` wraps the whole quote in its `try`. New view `quote(id)`. |
| L-2 | Low | An owner that cannot receive the refund (blacklisted by the input token, contract without receive) had its escrow locked. | `cancelTo(id, to)`, owner only. |

### Checked, no issue found

- **Escrow theft across orders.** A fill settles exactly its own `amountIn` of its own input
  token; the pool key, direction and amount come from storage. Two owners in the same token,
  donations to the contract, replay of a closed order, cancel by a non-owner: all tested.
- **Reentrancy.** Every entry point is `nonReentrant` (transient). Tested: an input token that
  calls back during `place`, an owner contract that calls back when paid native HYPE, a hook
  that calls `execute` / `refundExpired` / `unlockCallback` in the middle of the fill.
  `unlockCallback` needs `msg.sender == PoolManager` and the guard set; the PoolManager only
  calls back whoever called `unlock`, and a nested `unlock` is impossible.
- **Foreign hooks.** Output-side fee via afterSwap delta, input-side fee via beforeSwap delta
  (both directions, native and ERC20 input), a hook that reverts (fill fails, cancel works).
  The order pays exactly `amountIn` and the owner's net is checked against `minOut`.
- **Trigger direction.** All four kind/side combinations plus a fuzz test; fork fills on pools
  where the traded token is currency1.
- **Decimals.** 0-decimal against 30-decimal token (exact `minOut`, real fills), 6/18 on the
  fork, above 36 or no `decimals()` refused, fuzz of `check` over 0..36 decimals and any price.
- **Token behaviour.** No-return-value (USDT style) in and out, fee-on-transfer input refused,
  blacklist (see L-2), ERC20 order with `msg.value` refused, plain HYPE sends refused (no
  `receive`), wrapped HYPE is an ordinary ERC20 here (no wrap/unwrap path).
- **PoolManager accounting.** take-then-settle inside one unlock, `sync` immediately before the
  ERC20 transfer, native settled by value; partial fill reverts with escrow intact.
- **Expiry races.** At the expiry second an order is fillable and not refundable; one second
  later the reverse; a closed order is neither.
- **Admin.** Fee cap 50 bps, fee snapshot, delisting a source or removing every keeper does not
  touch open orders (the owner self-fills), admin cannot cancel or redirect.
- **OracleSource params.** Junk bits, unknown leg kind, stable leg with an asset id, an asset
  never pushed: all revert. Two feed legs use the older timestamp.
- **Ids and events.** Sequential ids, no reuse. `OrderFilled.amountOut` is the swap output net
  of the protocol fee (a fee-on-transfer output token delivers less than it says).

### Still open (accepted or operational)

- **Keeper discipline.** The M-1 floor only helps if the keeper uses it. A malicious keeper can
  still fill at the edge of the order's own band. Keep keepers few and named.
- **Capped TWAP can still be walked.** Someone who wins the poke in every `minInterval` with a
  swap-poke-swap-back moves the record ~5% per observation at the cost of swap fees. With the
  keeper floor the fill itself is at the real pool price, so what remains is a forced fill, not
  a discounted one. Thin pools with a short window are the weak case; prefer 10 minutes or more.
- **PoseidonFeed owner** can `reseed` without bounds (see trust assumptions).
- **Fee front-run.** The contract owner can raise the fee to the 50 bps cap in front of a
  `place`. `PlaceParams` has no max-fee field; the UI should show the fee read in the same block.
- **Gas griefing of keepers.** An order's owner (native output), its hook or its token can burn
  gas or revert. Keepers must simulate and skip; nothing is lost but the keeper's gas.
- **Stable legs** read $1.00 always; rebasing inputs unsupported (both as before).

### Fork results (Elysium mainnet, block 20,041,970)

| Pool | Source | Order | Execute gas | Owner's shortfall vs source |
|---|---|---|---|---|
| Montra TROY/HYPE (Montra hook, dynamic fee) | pool TWAP 10 min | stop-loss, sell TROY | 331,444 | 3.17% |
| same | same | limit buy TROY with HYPE | 341,738 | 2.99% |
| Hermes sister TROY/HYPE (`0x2378...20c0`) | pool TWAP 10 min | stop-loss, sell TROY | 533,946 | 0.65% |
| same | same | limit buy TROY with HYPE | 527,338 | 0.14% |
| hookless HYPE/USDC 0.30% | Troy Oracle (deployed feed, HYPE $59.96, 7 s old) | stop-loss, sell 1 HYPE | 182,447 | 0.83% |
| same | same | limit buy HYPE with USDC | 197,692 | -0.03% |

Gas is the `execute` call alone (no 21k base, cold-access costs as the fork test sees them).
TWAP fills include the density walk over ~20 observations. Shortfall = pool fee + hook fee +
10 bps protocol fee + price impact.

**Montra's hook accepts direct PoolManager swaps from a contract.** Buy and sell both went
through with v4-core's plain test router and through TroyOrders, with empty `hookData`. A
0.2 HYPE round trip cost 5.88%, about 3% per side, so the default slippage for Montra pools
must sit above that.

## Tests

```
forge test --offline --out out-orders --cache-path cache-orders --match-path 'test/orders/**'
# fork tests (skipped unless the RPC is set; never commit the URL)
export ELYSIUM_RPC_URL=...
forge test --out out-orders --cache-path cache-orders --match-path 'test/orders/fork/*' -vv
```

`test/orders/TroyOrders.t.sol` on a local PoolManager with a mock Troy Oracle and a real
`PriceHistory`: each kind fires only when triggered (both pool sides), pool wick with the oracle
holding does not fire a stop, TWAP wick does not fire / sustained move does, stale prices
(feed-expired and order max age), slippage revert, cancel refunds (native and ERC20, also with a
dead oracle and delisted source), expiry and third-party refund, keeper cannot redirect or
cancel, callback cannot be called outside execute, fee cap, fee snapshot, zero fee, native HYPE
in and out, fee-on-transfer rejection, a third-party hook that skims output, escrow accounting,
and a fuzz test of the trigger direction. `TroyOrdersAudit.t.sol` and the fork suite are described in
the audit section above.
