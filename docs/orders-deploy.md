# Troy Orders: mainnet deployment (Elysium, chain 99901)

Status: prepared and rehearsed on a fork of mainnet (block ~20,054,700, 2026-12-08). **Not broadcast.**
Design and audit: `docs/orders.md`.

## What gets deployed

| Item | Value |
|---|---|
| TroyOrders owner | deployer `0xc975eaAD1412338AA882506C39114B82c00654eD` (`Ownable2Step`) |
| Fee | 10 bps (contract default, checked by the script) |
| Fee recipient | `0xb6FDded98A8315c02f58918e29c4F39972C546D9`, the `treasury()` of Hermes v2 (`0x2378...20c0`), labelled "burn" in the app and ledger |
| Keeper | `0x339066429e076CD40E4e59fD1A2624181f65c37D`, the gap keeper and gap-agent mandate agent (`script/mandates/CreateGapAgent.s.sol`, `ui4/assets/bots.js`) |
| OracleSource | one adapter on Troy Oracle `0x289e...dB22`; the asset is chosen per order in `sourceParams` |
| PoolTwapSource | on the **live** PriceHistory `0x48De...BD63`, window 600 s, maxGap 60 s |
| Guarded launch | per-order input caps: 25 HYPE, 1,500 USDC, 4,000,000 TROY (`GUARDED=false` skips; `CAP_HYPE`, `CAP_USDC`, `CAP_TROY` override) |
| Pool feeds | TROY/HYPE Hermes v2, TROY/HYPE Montra, YTR/HYPE Hermes v2, UNSEEN/HYPE Hermes v2, BLOB/KNTQ Hermes v2; `minInterval` 10, `maxTickMove` 500, cardinality 128 |

If the deployer sends nothing else first (nonce 219 on 2026-12-08), the addresses are:
TroyOrders `0x0B706909fdF3D31c99aaEF0A203Ca8dCbd186C9c`, OracleSource
`0xc8b978582eCdECcf85D2BC7B8D1EAC81cb31bD1E`, PoolTwapSource `0x21CB9471c75d4dbf4e630515e4164c6Bec7ec554`.
Use the addresses the script prints, not these.

### Why the live PriceHistory is reused

`0x48De455540928f19e152cC15136Da9B1F666BD63` (deployed by `script/DeployTroyHistory.s.sol` with
5 CoreOracle feeds) has runtime bytecode identical to `src/oracle/PriceHistory.sol` (immutables and
metadata aside, checked against the local build). It has no owner; `createPoolFeedWith(key,
minInterval, maxTickMove, cardinality)` is permissionless and accepts `maxTickMove` up to 887272 and
`minInterval` up to 3600, so feeds that meet PoolTwapSource's rules (`maxTickMove` 1..500,
`window/120 <= minInterval <= maxGap`) can be created on it. Its `poolManager()` is the Elysium
PoolManager. Its `reader` (the PoseidonFeedReader) only matters for core feeds. The older fork test
(`test/orders/fork/TroyOrders.fork.t.sol`) deployed its own PriceHistory with a mock reader because
it only needed pool feeds; `DeployTroyOrders.fork.t.sol` runs against the live one.

## Commands (run by the user)

```sh
cd troy-protocol
export ELYSIUM_RPC_URL=https://rpc.elysium.kinetiq.xyz

# 0. local tests + fork rehearsal (no transactions)
forge test --offline --out out-orders --cache-path cache-orders --match-path 'test/orders/*'
forge test --out out-orders --cache-path cache-orders --match-path test/orders/fork/DeployTroyOrders.fork.t.sol -vv

# 1. dry runs (simulate against mainnet, nothing is sent)
forge script script/orders/DeployTroyOrders.s.sol --out out-orders --cache-path cache-orders \
  --rpc-url $ELYSIUM_RPC_URL --sender 0xc975eaAD1412338AA882506C39114B82c00654eD
forge script script/orders/CreateOrderFeeds.s.sol --out out-orders --cache-path cache-orders \
  --rpc-url $ELYSIUM_RPC_URL --sender 0xc975eaAD1412338AA882506C39114B82c00654eD

# 2. deploy TroyOrders + sources + keeper + caps (password prompt)
forge script script/orders/DeployTroyOrders.s.sol --out out-orders --cache-path cache-orders \
  --rpc-url $ELYSIUM_RPC_URL --account troy-deployer --sender 0xc975eaAD1412338AA882506C39114B82c00654eD \
  --broadcast --slow

# 3. create the pool TWAP feeds (password prompt)
forge script script/orders/CreateOrderFeeds.s.sol --out out-orders --cache-path cache-orders \
  --rpc-url $ELYSIUM_RPC_URL --account troy-deployer --sender 0xc975eaAD1412338AA882506C39114B82c00654eD \
  --broadcast --slow
```

Step 3 does not depend on step 2 and can run first. Start the keeper's feed pokes right after
step 3: a feed answers only after a full 10-minute window of pokes at most 60 s apart.

## Expected cost

From the dry runs on 2026-12-08 (base fee 0.50 gwei):

| Step | Gas | HYPE at 0.5 gwei | forge's max estimate (1 gwei) |
|---|---|---|---|
| DeployTroyOrders (3 deploys, 6 admin calls) | 6.55M | ~0.0033 | 0.0066 |
| CreateOrderFeeds (5 feeds x 128 slots) | 20.6M | ~0.0103 | 0.0206 |
| **Total** | 27.2M | **~0.014** | 0.027 |

The deployer held 3.87 HYPE. Block gas limit is not a constraint (largest tx ~4.1M).

**Running cost: feed pokes.** `pokeMany` of the 5 feeds measured 145k gas (+21k base). Every 30 s
that is ~480M gas a day, **about 0.24 HYPE/day** at 0.5 gwei. The keeper wallet held 0.276 HYPE on
2026-12-08: top it up before launch, or poke every 45 s (~0.16/day, still under the 60 s gap with
margin for one missed block), or poke only the feeds that have open orders or a UI user (a feed
that stopped needs 10 minutes of pokes before it answers again; dip bids also read it at placement).

## Fork rehearsal results (`test/orders/fork/DeployTroyOrders.fork.t.sol`, 4/4 pass)

Both scripts run as the deployer on a fork of current mainnet; fills go through the keeper wallet
with `execute(id, minOutFloor)` after a simulation; each flow also cancels a resting order.

| Flow | Source | Result | Execute gas | Shortfall vs source |
|---|---|---|---|---|
| HYPE stop-loss, sell 1 HYPE, hookless HYPE/USDC 0.30% | Troy Oracle (HYPE $59.66, 4 s old) | 59.38 USDC; 26 HYPE refused by the cap | 180,201 | 0.48% |
| TROY dip bid, 0.2 HYPE, Hermes v2 TROY | TWAP 10 min | refused at the market; rests; pool dips ~6%, TWAP follows; filled 32,045 TROY | 573,764 | 0.92% |
| TROY limit buy, 0.3 HYPE, Montra TROY | TWAP 10 min | 2% slippage reverts `BelowMinOut`; 5% fills 45,783 TROY | 383,349 | 3.13% |

Fees went to the burn wallet in the output token. Escrow ends at 0.

## Off-chain checklist (describe only; no server/, api/, app or indexer files were changed)

### Keeper bot (wallet `0x3390...c37D`)

- **Feed loop.** Every ~30 s: `PriceHistory(0x48De...BD63).pokeMany(feedIds)` with the ids printed by
  `CreateOrderFeeds` (also `CreateOrderFeeds.feedIds()`). `pokeMany` never reverts on one feed.
  Alert if any feed's newest observation is older than 50 s.
- **Order discovery.** Index `OrderPlaced` (full `Order` struct in the event); drop on
  `OrderFilled`, `OrderCancelled`, `OrderExpired`.
- **Fill loop.** For each open order: `check(id)` (never reverts) -> if `ready`, `eth_call`
  `execute(id)` from the keeper address to get `out`; skip on revert (bad hook, owner refuses HYPE,
  `PartialFill`, `BelowMinOut`). Send `execute(id, out * (10000 - tol) / 10000)` with `tol` ~10 bps.
  **Always pass `minOutFloor`** (audit M-1): the public mempool is sandwiched on Elysium.
  Simulate on the latest block, send at once, do not retry with a lower floor.
- **Oracle orders** need a Troy Oracle tick under 30 s old (feed) and under the order's
  `maxPriceAge`: run the fill loop right after each pusher push.
- **Cleanup.** After `expiry`, `refundExpired(id)` (anyone may call; nothing is paid to the caller).
- **Gas.** Fills cost 180k to 575k gas; pokes ~0.24 HYPE/day. Keep the keeper above ~1 HYPE.

### Indexer

Events on TroyOrders: `OrderPlaced(id, owner, poolId, order)`, `OrderFilled(id, owner, keeper,
tokenIn, tokenOut, amountIn, amountOut, protocolFee, sourcePx, minOut)`, `OrderCancelled`,
`OrderExpired`, `RefundRedirected`, `KeeperSet`, `SourceSet`, `FeeSet`, `FeeRecipientSet`,
`MaxOrderInSet`. Protocol fees land in the burn wallet in the output token (add to the burn ledger).
PriceHistory: `FeedCreated`, `Poked` for the five feeds.

### api/official.json

Today it lists only VOLTA. For Orders the app needs, per official pool: the full PoolKey, the
PriceHistory feed id (TWAP orders) or the OracleSource `sourceParams` (oracle orders), and a
default `maxSlippageBps` (Hermes 300, Montra **500**, hookless 0.30% 100 to 200). Add
`orders: {address, oracleSource, twapSource, history, feeBps}` at the top level.

### App Orders UI

- Price unit is currency1 per currency0 (1e18, decimals-adjusted): for HYPE/TROY pools that is TROY per
  HYPE, so "buy TROY at a lower price" means a *higher* trigger. Convert in the UI.
- Kinds: stop-loss, limit buy, dip bid (refused if it would fill now: show the market first).
- Show the fee read in the same block (the owner can raise it to 50 bps for new orders).
- Enforce the caps client-side from `maxOrderIn(token)` (0 = none).
- Montra pools: default slippage 5% and say why (~3% a side). Oracle orders: `maxPriceAge` 60.
- Cancel is always available; `cancelTo` for contract wallets that cannot receive HYPE.

### OracleSource `sourceParams` (asset vs a $1 stable leg, asset = currency0)

| Asset | id | params |
|---|---|---|
| HYPE | 159 | `0x...020000009f01` |
| xyz:NVDA | 110002 | `0x...020001adb201` |
| xyz:SP500 | 110052 | `0x...020001ade401` |
| xyz:GOLD | 110003 | `0x...020001adb301` |
| xyz:TSLA | 110001 | `0x...020001adb101` |

(`OracleSource.encode(1, id, 2, 0)`; if the stable is currency0, swap the legs: `encode(2, 0, 1, id)`.)
The stock legs need an Elysium pool of a token that tracks the stock (e.g. eNVDA/USDC) to be useful.

## After launch

- Raise or remove caps with `setMaxOrderIn(token, 0)` once fills have run cleanly.
- Move ownership to a multisig with `transferOwnership` + `acceptOwnership`.
- Add more feeds to `CreateOrderFeeds` as Hermes pools gain depth (the other sisters held under 0.1 HYPE).
