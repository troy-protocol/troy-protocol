# Troy Hidden Orders

`src/orders/TroyHiddenOrders.sol`. Status: built, unit-tested, fork-tested. **Not deployed.**

Stop-losses nobody can see. Troy Hidden Orders puts stop-loss, limit-buy and dip-bid orders on chain
without the trigger price. Nobody watching the chain knows where the stop sits, so nobody can push
the price there to hunt it. The trigger shows up only when the order fills.

It is a separate contract that sits next to the live Troy Orders (`0x0b70...6c9c`, not upgradeable,
left untouched). It reuses Troy Orders' two deployed price adapters, and its escrow, swap, fee and
price checks are copied from Troy Orders with every audit fix kept (`docs/orders.md`).

## In plain words: hidden from the chain, not from the filler

| Who | Sees the trigger, kind and slippage? |
|---|---|
| Anyone reading the chain (explorers, bots, stop hunters) | **No**, not until the fill |
| The approved keeper (Troy's filler) | **Yes.** It has to know the trigger to fill at the right moment |
| Troy's contract owner | Yes for new orders, because it chooses the keeper and the key orders are encrypted to |
| The order owner | Yes (the app keeps the secret) |
| Everyone, once the keeper sends the fill | Yes. The trigger is in the fill transaction |

The keeper **cannot change your terms**. The contract checks the revealed trigger, kind and
slippage against a hash you committed to when you placed the order. The keeper chooses only *when*
to fill, as in Troy Orders. It can never move funds anywhere except to you.

## How it works

1. **The app** picks the secret: trigger price, kind (stop / limit / dip) and max slippage, plus a
   32-byte random `salt`. It computes
   `commitment = keccak256(abi.encode(COMMIT_TAG, chainId, contract, owner, keccak256(abi.encode(PlaceParams)), triggerPx, kind, maxSlippageBps, salt))`.
   It also encrypts the secret to the keeper's published key (`keeperEncryptionKey`).
2. **place(params, commitment, ciphertext)** escrows the input, exactly as Troy Orders does. It
   stores the public fields and the commitment, reads the source price once (`placePx`, for every
   order), and emits `OrderPlaced(..., order, ciphertext)`. The contract never decrypts anything.
   The ciphertext lives only in the event, so the keeper needs no off-chain API.
3. **The keeper** decrypts the secret from the event. It checks the secret against the commitment
   on its own machine. It watches `priceOf(id)`, a view that needs no secret, and compares that
   price with the trigger off-chain.
4. **execute(id, reveal, minOutFloor)**: only the keeper or the order owner can call it. It checks
   that the reveal matches the commitment, then sanity-checks the secret: salt ≠ 0, trigger ≠ 0,
   kind ≤ 2, slippage ≤ 30%. After that it runs the same trigger, freshness and slippage checks
   as Troy Orders. A dip bid must also not have been crossed at `placePx`. It emits `OrderFilled`
   and `SecretRevealed`.
5. **cancel / cancelTo / refundExpired** work as in Troy Orders and need no reveal. Cancelling
   never reveals the trigger.

The rule for when an order fires is unchanged: "at or below" when `(kind == STOP_LOSS) == zeroForOne`,
otherwise "at or above". A fuzz test checks it against the live Troy Orders logic. One consequence
matters for privacy: **on the same escrow, STOP and LIMIT fire in opposite directions.** If you
escrow HYPE to sell for USDC, the order can be a stop-loss (sell if HYPE falls) or a take-profit
(sell if HYPE rises). If you escrow USDC, it can be a dip buy or a breakout buy. The chain cannot
tell which.

### What stays public

The owner, the pool, the input token (direction), the amount, the price source and its params,
`maxPriceAge`, the expiry, the source price at placement, the fee snapshot, the commitment and the
ciphertext.

## Encryption (scripts/hidden-orders/hidden.mjs)

The helper uses only the Node standard library. No package is installed. The browser can do the
same with WebCrypto.

- ECIES over **X25519**. Each order gets a fresh ephemeral key, then HKDF-SHA256, then AES-256-GCM.
  The envelope is `0x01 ‖ ephPub(32) ‖ nonce(12) ‖ ct(128) ‖ tag(16)` = 189 bytes.
- AAD = `"TroyHiddenOrders.v1" ‖ chainId ‖ contract ‖ owner`. If someone copies the envelope into
  another owner's order, it does not decrypt. That means nobody can trick the keeper into
  publishing your secret on someone else's order.
- `keccak256` is written in JS because Node has none. It is checked against the standard vectors
  and against the contract: `test_commitment_matchesHelper` asserts the helper's vector.
- `node scripts/hidden-orders/hidden.mjs selftest` / `keygen`. `verifyOrder()` and `crossed()` are
  the keeper's checks.

The keeper's private key must stay off chain and must never be the keeper's wallet key. If the key
is rotated, keep the old key until every order encrypted to it has closed.

## Leak analysis

| Possible leak | Result |
|---|---|
| Storage / `OrderPlaced` | Hold only the commitment. A test records every slot written by `place` and every log: the trigger and salt appear in neither. |
| Kind / direction from the escrow token | Not visible. A stop and a take-profit on the same escrow produce identical orders except for the commitment (tested). With a stable quote, the input token still shows "selling" or "buying"; only above/below is hidden. |
| Price read at placement | Done for **every** order, so reading it reveals nothing about the kind. Reading it only for dip bids would have revealed them. |
| Brute force of the commitment | The salt has 256 bits, so this is infeasible. **The app must use a CSPRNG and a fresh salt for every order.** If a salt is reused, the second order falls to a search over trigger × kind × slippage once the first one fills. A zero salt is refused at execute. The contract cannot measure entropy, so this is only a tripwire. |
| Reveal in the mempool | Unavoidable. The fill transaction publishes the trigger a block before it lands, and an `execute` that **reverts** publishes it too while the order stays open. The keeper sends `execute` only after a successful simulation, and only when the trigger is already crossed. That limits the leak to a price that has already been hit. |
| Forced reveal | A front-runner can push the pool so the keeper's fill reverts on its floor. The secret becomes public, but nothing is lost: the order stays open and the next simulated attempt fills it (tested). Each forced revert costs the attacker two swaps. If the price then bounces, the user can cancel and re-place with a new salt. |
| Sandwich of the fill | Same as Troy Orders audit M-1: the keeper passes `minOutFloor` (the simulated output less ~10 bps). |
| Oracle moves between the keeper's read and inclusion | A `NotTriggered` revert leaks the trigger. The keeper fills right after a pusher push, simulates on the latest block, and can require a small margin past the trigger. |
| RPC provider | Anything sent through an RPC (`eth_call` of `commitmentOf` or `execute`, or the transaction itself) shows the secret to that provider. Compute commitments locally with the helper. Simulate on the keeper's own node where possible. Poll `priceOf` for all orders, not only those near their trigger. |
| Trigger inferred from non-fills | Inherent. If the keeper is live, the trigger lies outside the price range traded since placement. |
| Copy attacks | Copying a commitment or ciphertext into another order gives nothing. The commitment binds the owner, chain, contract and every public field (tested). The AAD stops decryption. Commitment reuse is blocked per owner, not globally, so nobody can front-run a `place` to block it (tested). |
| Keeper key / contract owner | Whoever holds the keeper's decryption key reads every open trigger. The contract owner can point *new* orders at a key it controls. This is the honest trust boundary. The app should show the key's fingerprint and alert on `KeeperEncryptionKeySet`. |

## Kept from Troy Orders (audited)

- The deployed price adapters are reused as-is: OracleSource `0xc8b9...bd1e` (H-3 `ticks().at`) and
  PoolTwapSource `0x21cb...c554` (H-1 dense history, H-2 capped feeds). The deploy script checks
  that their feed, history, window and gap match, and that the live Troy Orders allowlists them.
- `minOutFloor` (M-1), `cancelTo` (L-2), the overflow-safe `_fairOut` (L-1), a fee snapshot with
  a 50 bps hard cap, per-token `maxOrderIn` caps, a transient reentrancy guard on every entry point,
  an `unlockCallback` that runs only inside `execute`, partial fills reverting, and fee-on-transfer
  input refused.
- **Dropped:** `check(id)`, `quote(id)` and `execute(id)` without a floor. The first two would need
  the secret sent to an RPC. In this contract every fill takes a floor, and the owner passes 0.

## What changes for users

- **Checks that move to fill time.** Placement cannot check the trigger, slippage or kind, because
  it never sees them. An order with a bad secret can never fill, and its owner cancels it. The
  keeper flags such orders as soon as it decrypts them (`verifyOrder`).
- **Dip bids.** If the dip bid was already crossed at placement, it does not revert at `place`;
  it can just never fill (`AlreadyTriggered`). If the source gave no price at placement (stale
  oracle tick, sleeping TWAP feed), a dip bid can never fill (`NoPlacePrice`). The app should
  show the market first and place only when the source answers.
- **Self-fill.** Self-fill needs the secret. If the app loses it, the owner can still cancel.
  The app can encrypt a second copy to the owner.

## Deploy (run by the user)

```sh
cd troy-protocol
export ELYSIUM_RPC_URL=https://rpc.elysium.kinetiq.xyz

# 0. keeper encryption key: run once, keep privateKey offline (NOT the keeper wallet key)
node scripts/hidden-orders/hidden.mjs keygen
export KEEPER_ENC_KEY=0x<publicKey from keygen>

# 1. tests
forge test --offline --out out-hidden --cache-path cache-hidden --match-path 'test/orders/hidden/*.t.sol'
forge test --out out-hidden --cache-path cache-hidden --match-path 'test/orders/hidden/fork/*' -vv

# 2. dry run (simulation only; forge writes a dry-run record under broadcast/)
forge script script/orders/DeployHiddenOrders.s.sol --out out-hidden --cache-path cache-hidden \
  --rpc-url "$ELYSIUM_RPC_URL" --sender 0xc975eaAD1412338AA882506C39114B82c00654eD

# 3. deploy (password prompt)
forge script script/orders/DeployHiddenOrders.s.sol --out out-hidden --cache-path cache-hidden \
  --rpc-url "$ELYSIUM_RPC_URL" --account troy-deployer --sender 0xc975eaAD1412338AA882506C39114B82c00654eD \
  --broadcast --slow
```

The script sends 8 transactions: the deploy, both adapters, the keeper, 3 caps (25 HYPE /
1,500 USDC / 4M TROY) and the encryption key. It sets the same fee recipient `0xb6FD...46D9`, the
same keeper `0x3390...c37D` and a 10 bps fee. On the fork, the deployer's nonce was 234, which gives
`0x660F46EAefF4B40DfC1690cfd6922cF47E04b374`. Use the address the script prints.

### Cost

- **Deploy:** about **4.3M gas**: 17.2 KB of runtime code, plus 7 admin calls. At the fork's
  0.50 gwei base fee that is about **0.0022 HYPE**, and about 0.0043 HYPE at forge's 1 gwei
  ceiling. Pool feeds already exist (`CreateOrderFeeds`), and the keeper's poke loop is shared
  with Troy Orders, so there is no extra running cost.

**Per order (fork):**

| Action | Oracle stop (hookless HYPE/USDC) | TWAP dip bid (Hermes v2 TROY) |
|---|---|---|
| `place` | 304k gas | 399k gas |
| `execute` | 190k gas (vs 180k Troy Orders) | 578k gas (vs 574k) |

Placement costs more than in Troy Orders because of the price read for every order, the
commitment and the reuse slot.

## Tests

- **`test/orders/hidden/TroyHiddenOrders.t.sol`: 44 unit tests** on a local PoolManager. They
  cover:
  - leaks: storage, logs, kind/direction;
  - commitment vector = helper;
  - wrong reveal, and a reveal for another owner, order, chain or contract;
  - zero salt and bad secret fields;
  - each kind in both directions, take-profit, dip bid resting / crossed / no place price;
  - trigger-rule fuzz against Troy Orders;
  - stale feed and max age, oracle holding through a pool wick;
  - TWAP: wick and sustained move, H-1 dormant feed, H-2 uncapped feed;
  - caps, cancel / cancelTo / expiry edges;
  - keeper-only execution with owner self-fill, keeper floor against a sandwich, forced-reveal
    recovery, a keeper holding every secret;
  - partial fill, fee cap and snapshot, encryption-key admin, fee-on-transfer, reentrancy through
    the token and through the hook, escrow accounting.
- **`test/orders/hidden/fork/TroyHiddenOrders.fork.t.sol`: 4 fork tests** on current mainnet. The
  deploy script runs against the deployed adapters. A hidden HYPE stop on Troy Oracle fills
  (52 bps short of the oracle). A hidden take-profit on the same escrow does not fire. A hidden
  TROY dip bid on the Hermes v2 TWAP fills after a dip. The tests also cover the deploy state and
  the deploy gas.
- `node scripts/hidden-orders/hidden.mjs selftest`: keccak vectors, the encrypt/decrypt round
  trip, AAD binding, and the commitment vector.

## Open points

- **No private mempool on Elysium.** A reverted or pending fill publishes the trigger. A private
  relay, if Elysium gets one, would close most of what remains.
- **Keeper bot work.** It must:
  - index `OrderPlaced` ciphertexts;
  - decrypt and `verifyOrder` them, and flag unfillable orders to the owner;
  - fill only after a simulation, always with a floor;
  - keep old encryption keys;
  - never log secrets.
- **App work.** It must:
  - generate a CSPRNG salt for every order and never retry `place` with a fresh salt for the same
    intent without cancelling;
  - pin and show the keeper key;
  - place dip bids only when the source answers;
  - optionally store an owner-encrypted copy of the secret.
- **The contract owner is trusted** for the privacy of new orders, as it is for keepers in Troy
  Orders. Move ownership to a multisig after launch.
