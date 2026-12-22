# Troy Protocol

Uniswap v4 hooks for Elysium (chain 99901), the L3 that settles to Hyperliquid's HyperEVM.
Troy's hooks pay liquidity providers what arbitrage bots used to take, price pools against
Hyperliquid, give AI agents an onchain account and a venue to trade, and give contracts a safe way to
trade on HyperCore.

> **Unaudited.** The contracts have been through internal adversarial reviews, not a third-party
> audit. Use small amounts. See [SECURITY.md](SECURITY.md) to report an issue.

## Contracts

| Contract | What it does | Status |
|---|---|---|
| `HermesHook` | A "sister" pool next to a token's main pool (any approved pad hook). When the two prices drift apart, the next swap closes the gap inside the same transaction and splits the profit: LPs 50%, Troy 40%, the swapper's cashback 10%. | **Live on mainnet** |
| `TroyLiquidity` | An owner-only position wallet: opens or joins a Hermes sister pool and withdraws. One per user. | Live, per user |
| `TroyLiquidityQ` | Same as `TroyLiquidity` for Hermes sister pools quoted in any token (KNTQ first), funded in native HYPE. | Live, per user |
| `WallsLocker` | Permanent full-range liquidity for one native-HYPE pool. No function removes liquidity or sends funds out; the keeper can only add, and only near the expected price. | **Live on mainnet** |
| `MandateFactory` + `MandateAccount` | Troy Mandates: an onchain account where an agent trades inside limits the owner sets (allowed tokens and pools, per-trade and daily USD caps, slippage against Troy Oracle, drawdown halt, cooldown, expiry) and can never withdraw. The owner can be any wallet, multisig or contract. See [docs/mandates.md](docs/mandates.md). | **Live on mainnet** |
| `AgentLaneHook` | Troy agent lane: a dynamic-fee v4 hook where swaps from a Troy Mandates account pay 0.15% and everyone else 0.30%. A swap that closes a gap to Troy Oracle pays a gap fee whoever sends it. See [docs/agent-lane.md](docs/agent-lane.md). | **Live on mainnet** |
| `TroyRounds` | Five-minute up/down rounds on HYPE, NVDA, Gold, the S&P 500 and Tesla. Players stake HYPE on either side; the losing side pays the winning side pro rata, and Troy never takes a side. Rounds lock and settle at Troy Oracle prices. A 3% rake goes to the treasury, which buys and burns $TROY. A tie, a one-sided round or a missed price refunds everyone in full, with no rake. The owner cannot move user funds or change the outcome of a locked round. | **Live on mainnet** |
| `TroyLiquidityZap` + `TroyLiquidityZ` | One-signature liquidity for the $TROY main pool: send HYPE, the zap swaps half to $TROY and opens a full-range position in a wallet only you control. | **Live on mainnet** |
| `TroyLiquidityZap2` + `TroyLiquidityZ2` | Same as above, plus `collect()` to take fees in one call and `compound()` to put them back into the position. Owner-only withdrawals. | **Live on mainnet** |
| `TroyMintHook` + `TroyMintFactory` + `TroyMintToken` + `TroyMintPool` + `TroyMintRouter` | Hector, the Troy Mint engine: a v4 hook that mints a stock token inside the swap at Troy Oracle's Hyperliquid price plus a spread, and burns it on the way back. Markets are created by the hook itself (`createPoolMarket`, `createVaultMarket`): the factory deploys each market's token and pool, so a token can only ever belong to its own market, and only Troy or a creator Troy approves can open one. `TroyMintPool` holds the USDC backing and mints LP shares. Caps per swap, per block and on supply; pause by issuer or Troy. | **v2 deployed, no market open** |
| `PoseidonHook` + `PoseidonFeed` | Pools priced against Hyperliquid's oracle price. A swap that closes a gap pays LPs part of that gap; a swap that opens one pays an opening charge. Fees are capped and live-pool changes wait one day. | v1 live (wNVDAx/USDC pool funded); **v2 in this repo, to redeploy** |
| `TroyClaims` | Redeems the ERC-6909 claims Hermes and Poseidon pay out (cashback, LP drips, Troy's share) to a normal wallet. | New, to deploy |
| `PriceHistory` + `PoseidonFeedReader` | A public, ownerless price history: Hyperliquid oracle/mark prices, funding and v4 pool prices. Anyone can record a reading; any contract can read averages over a window, funding since a time, freshness and pool-vs-Hyperliquid basis. See [docs/oracle.md](docs/oracle.md). | **Live on mainnet**, recording Troy Oracle (HYPE, NVDA, S&P 500, Gold, Tesla); HyperCore feeds with the read upgrade |
| `TroyGate` | Checks every order a contract sends to HyperCore against limits the account owner set: assets, order size, position, daily notional, drawdown halt, expiry. | Built, waits for the HyperCore write upgrade |
| `TroyHedgeHook` | A pool whose HYPE exposure is hedged on HyperCore through the gate. | Built, waits for the upgrade |
| `TroyTwap` | Splits an order between an Elysium pool and HyperCore, slice by slice. | Built, waits for the upgrade |
| `StockPoolDemo` | Owner-only wallet for a small stock-pool demonstration on the Poseidon hook. | Demo |
| `TroyQuoter` | Exact quotes for swaps through Troy pools (read-only, via `eth_call`). | Off-chain tool |

`src/interfaces/IElysiumCore.sol` and `src/oracle/EL1ReadAdapter.sol` model Kinetiq's HyperCore
read and write interfaces, which are not published yet. Only those files change when they are.

## Deployed on Elysium mainnet (chain 99901)

| Contract | Address | Verified |
|---|---|---|
| HermesHook (v1, retired) | [`0x36c08b0DFc91Ce8a0d47957bC428981F9939a0C0`](https://elysium.kinetiq.xyz/explorer/address/0x36c08b0DFc91Ce8a0d47957bC428981F9939a0C0) | Yes |
| HermesHook (v2, live since 2026-12-03) | [`0x2378c8F9c005c3F46545779E6219f37A4F9220c0`](https://elysium.kinetiq.xyz/explorer/address/0x2378c8F9c005c3F46545779E6219f37A4F9220c0) | No, source not published yet |
| PoseidonFeed (v1) | [`0x289eCEa47D1342EF099c1E46a3501b74B488dB22`](https://elysium.kinetiq.xyz/explorer/address/0x289eCEa47D1342EF099c1E46a3501b74B488dB22) | Yes |
| PoseidonHook (v1) | [`0x37B62C41D5eC37F34050dcf66c75630b104120c4`](https://elysium.kinetiq.xyz/explorer/address/0x37B62C41D5eC37F34050dcf66c75630b104120c4) | Yes |
| WallsLocker | [`0x4cb78afe6285916cdc3a36e872fe10e2547e25fb`](https://elysium.kinetiq.xyz/explorer/address/0x4cb78afe6285916cdc3a36e872fe10e2547e25fb) | Yes |
| PriceHistory | [`0x48de455540928f19e152cc15136da9b1f666bd63`](https://elysium.kinetiq.xyz/explorer/address/0x48de455540928f19e152cc15136da9b1f666bd63) | Yes |
| PoseidonFeedReader | [`0xe89b77b4271cf0d5605dbb7189d5914db1fb7a74`](https://elysium.kinetiq.xyz/explorer/address/0xe89b77b4271cf0d5605dbb7189d5914db1fb7a74) | Yes |
| MandateFactory | [`0x6f043507729D617c78235dE20Bd4812b44be5E46`](https://elysium.kinetiq.xyz/explorer/address/0x6f043507729D617c78235dE20Bd4812b44be5E46) | Yes |
| AgentLaneHook | [`0x98e560081FE827BB718160a0fe5530E87331E0C4`](https://elysium.kinetiq.xyz/explorer/address/0x98e560081FE827BB718160a0fe5530E87331E0C4) | Yes |
| TroyRounds | [`0x4fe00950da5c0e81726f418a99e5b01d60b64f67`](https://elysium.kinetiq.xyz/explorer/address/0x4fe00950da5c0e81726f418a99e5b01d60b64f67) | Not yet |
| TroyLiquidityZap | [`0xe6b74685d7793ec351d36e72d8f0f2480824c3a5`](https://elysium.kinetiq.xyz/explorer/address/0xe6b74685d7793ec351d36e72d8f0f2480824c3a5) | Not yet |
| TroyLiquidityZap2 | [`0x015be04d01504eaf6661412f0a6388b830285e53`](https://elysium.kinetiq.xyz/explorer/address/0x015be04d01504eaf6661412f0a6388b830285e53) | Not yet |
| TroyMintHook v2 (Hector, no market open yet) | [`0xC48618d5f51b44b11cA8CaDfE4182202b8986888`](https://elysium.kinetiq.xyz/explorer/address/0xC48618d5f51b44b11cA8CaDfE4182202b8986888) | Yes |
| TroyMintFactory (Hector v2) | [`0x8D28Dd778A1C0A58F872bc1D7B8a7965DCf9b81C`](https://elysium.kinetiq.xyz/explorer/address/0x8D28Dd778A1C0A58F872bc1D7B8a7965DCf9b81C) | Yes |
| TroyMintHook v1 (retired) | [`0xdae7d38a1793943F08A39908339D69150F6eA888`](https://elysium.kinetiq.xyz/explorer/address/0xdae7d38a1793943F08A39908339D69150F6eA888) | Yes |
| Uniswap v4 PoolManager | `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` | Uniswap's |

The verified source of the deployed contracts is the version they were deployed from. This
repository holds the current source, which includes the fixes listed in the changelog below.

## Build and test

Requires [Foundry](https://getfoundry.sh). Dependencies (`lib/`): forge-std, OpenZeppelin
Contracts, Uniswap v4-core and v4-periphery.

```sh
forge build
forge test --no-match-path "test/**/*.fork.t.sol"   # unit tests, no network
forge test --match-path "test/fork/*"                 # fork tests against Elysium mainnet
```

## Changelog

**2026-12-22, Hector v2**
- New: Hector v2 (`TroyMintHook` v2 and `TroyMintFactory`), deployed and verified on the Kinetiq explorer. `register()` is gone: markets are created by the hook through the factory, which deploys the market's own token and pool, so no market can bind another market's token or pool. Only Troy or an approved creator can open a market.
- No market is open on v2 yet. The first one opens after an external audit.
- Hector v1 is retired: its eNVDA market is paused onchain (tx `0xba36146d5c5bb370aa172aef0b8ff9f1da5eef6473f6abd4cc263140f20fc2f1`) and it is no longer used by the app or the site.
- Unit, fuzz and mainnet-fork tests updated (`test/mint`, `test/fork/TroyMint.fork.t.sol`).

**2026-12-08, Troy Orders and hidden stops**
- New, live: Troy Orders (`TroyOrders`), escrowed stop-loss, take-profit, limit buy and dip bid orders on any Uniswap v4 pool on Elysium, filled by approved keepers with a minimum payout. Stops trigger on Troy Oracle (Hyperliquid's price) or a 10-minute pool average (`OracleSource`, `PoolTwapSource`), so a wick on a thin pool does not fire them. 0.10% fee on fills to the burn wallet, launch caps per token.
- New, live: hidden stops (`TroyHiddenOrders`), the same orders with the trigger, type and slippage kept as a commitment until the fill; the secret is encrypted to the keeper's key (`scripts/hidden-orders/hidden.mjs`).
- All four verified on the Kinetiq explorer. Unit, fuzz and mainnet-fork tests. Docs: `docs/orders.md`, `docs/hidden-orders.md`.
- Fix: `PoseidonHook` drip clock restarts on every new charge and while no liquidity is in range (`test/PoseidonDripAudit.t.sol`). The deployed Poseidon v1 has no drip and was not affected.

**2026-12-04, Hector and live operations**
- New, live: Hector, the Troy Mint engine (`TroyMintHook`, `TroyMintToken`, `TroyMintPool`, `TroyMintRouter`), minting eNVDA inside the swap at Troy Oracle's price, hedged on Hyperliquid. All four verified on the Kinetiq explorer. Unit and mainnet-fork tests.
- Scripts and mainnet-fork tests: funding the Poseidon wNVDAx/USDC pool (`FundPoseidon`, `SetPoseidonCalm`), adding liquidity to Hermes sister pools (`AddHermesTop3`), a gap-keeper agent trading inside a Troy Mandate (`script/mandates`), Hector buy and sell (`script/mint`).

**2026-12-03, rounds and one-signature liquidity**
- New, live: `TroyRounds`, five-minute player-vs-player rounds settled at Troy Oracle prices, with a 3% rake that buys and burns $TROY. Unit and mainnet-fork tests.
- New, live: `TroyLiquidityZap` and `TroyLiquidityZap2`, one-signature liquidity for the $TROY main pool; v2 adds one-call fee collection and compounding. Unit and mainnet-fork tests.

**2026-11-30, agents**
- New, live: Troy Mandates (`MandateFactory`, `MandateAccount`), agent accounts with onchain limits that can never withdraw. Unit, fuzz and mainnet-fork tests.
- New, live: Troy agent lane (`AgentLaneHook`), a v4 hook pool where Troy Mandates accounts pay 0.15% and everyone else 0.30%; gap-closing swaps pay a gap fee. Unit and mainnet-fork tests.
- `PriceHistory` is live, recording Troy Oracle through `PoseidonFeedReader`.

**2026-11-30**
- New: `WallsLocker` (live), `TroyLiquidityQ`, `StockPoolDemo`, scripts to open sister pools and deploy `TroyClaims`.
- Fork tests against Elysium mainnet state: Walls, token-quoted sisters, keeper refuel, gap keeper, Montra pools, stock pools on Poseidon.

**2026-11-27, security pass**
- Poseidon: gap measured against the oracle price (configurable per pool); opening charge on swaps that move the pool away from Hyperliquid; hard caps on fees; live-pool config changes delayed one day; feed pushes clamped to 5% per push and 20% per 5 minutes.
- Hermes (next deployment): repointing a pool to the other side settles the pending LP drip first.
- TroyGate: only the account or a manager it names can set limits; sells count at the higher of limit and mark.
- TroyHedgeHook: one pool fixed by the owner; a failed price read can no longer block LP withdrawals.
- New: `TroyClaims`, `PriceHistory`.

## License

[Business Source License 1.1](LICENSE). Interfaces are MIT.
