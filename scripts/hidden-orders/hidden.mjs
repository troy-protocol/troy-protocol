#!/usr/bin/env node
// Troy Hidden Orders: client-side secret handling. Node.js standard library only (node:crypto).
//
//   app    : makeSecret() -> commitment() -> encryptSecret() -> place(params, commitment, ciphertext)
//   keeper : decryptSecret() from OrderPlaced -> verifyOrder() -> watch priceOf(id) -> simulate -> execute
//
// Encryption scheme "v1" (ECIES over X25519, no library needed; the browser can do the same with
// WebCrypto X25519 + HKDF + AES-GCM):
//   eph            = fresh X25519 key pair per order
//   shared         = X25519(eph.priv, keeperPub)
//   key            = HKDF-SHA256(ikm = shared, salt = ephPub || keeperPub, info = "TroyHiddenOrders.v1 aes-256-gcm", 32)
//   nonce          = 12 random bytes
//   aad            = "TroyHiddenOrders.v1" || chainId (32 bytes) || contract (20) || owner (20)
//   plaintext      = abi.encode(triggerPx, kind, maxSlippageBps, salt)  (128 bytes)
//   envelope       = 0x01 || ephPub (32) || nonce (12) || ciphertext (128) || tag (16)   = 189 bytes
// The AAD binds the envelope to one owner on one contract: copied into another owner's order it
// does not decrypt, so a keeper cannot be tricked into revealing it on someone else's order.
//
// Never call the contract's `commitmentOf` view through a third-party RPC: it would show the
// secret to the RPC. Compute it here.
//
//   node scripts/hidden-orders/hidden.mjs selftest   # keccak vectors + round trip + test vector
//   node scripts/hidden-orders/hidden.mjs keygen     # keeper X25519 key pair (store the private key offline)

import crypto from "node:crypto";
import { pathToFileURL } from "node:url";

// ------------------------------------------------------------------ keccak-256 (Ethereum)

const RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];
const ROT = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14];
const M64 = (1n << 64n) - 1n;
const rotl = (x, n) => (n === 0 ? x : ((x << BigInt(n)) | (x >> BigInt(64 - n))) & M64);

function keccakF(s) {
  for (let r = 0; r < 24; r++) {
    const c = [0, 1, 2, 3, 4].map((x) => s[x] ^ s[x + 5] ^ s[x + 10] ^ s[x + 15] ^ s[x + 20]);
    for (let x = 0; x < 5; x++) {
      const d = c[(x + 4) % 5] ^ rotl(c[(x + 1) % 5], 1);
      for (let y = 0; y < 25; y += 5) s[x + y] ^= d;
    }
    const b = new Array(25);
    for (let x = 0; x < 5; x++)
      for (let y = 0; y < 5; y++) b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl(s[x + 5 * y], ROT[x + 5 * y]);
    for (let x = 0; x < 5; x++)
      for (let y = 0; y < 25; y += 5) s[x + y] = b[x + y] ^ (~b[((x + 1) % 5) + y] & M64 & b[((x + 2) % 5) + y]);
    s[0] ^= RC[r];
  }
}

export function keccak256(data) {
  const rate = 136;
  const msg = Buffer.from(data);
  const padLen = rate - (msg.length % rate);
  const p = Buffer.concat([msg, Buffer.alloc(padLen)]);
  p[msg.length] ^= 0x01;
  p[p.length - 1] ^= 0x80;
  const s = new Array(25).fill(0n);
  for (let off = 0; off < p.length; off += rate) {
    for (let i = 0; i < rate / 8; i++) s[i] ^= p.readBigUInt64LE(off + i * 8);
    keccakF(s);
  }
  const out = Buffer.alloc(32);
  for (let i = 0; i < 4; i++) out.writeBigUInt64LE(s[i], i * 8);
  return out;
}

// ------------------------------------------------------------------ abi words

const hex = (b) => "0x" + Buffer.from(b).toString("hex");
const unhex = (h) => Buffer.from(h.replace(/^0x/, ""), "hex");

function word(v) {
  // uint/int (two's complement), bool, address or bytes32 as one 32-byte word
  if (Buffer.isBuffer(v)) {
    if (v.length !== 32) throw new Error("buffer word must be 32 bytes");
    return v;
  }
  if (typeof v === "boolean") v = v ? 1n : 0n;
  if (typeof v === "string") {
    const b = unhex(v);
    if (b.length > 32) throw new Error("word too long");
    return b.length === 32 ? b : Buffer.concat([Buffer.alloc(32 - b.length), b]); // address: left-pad
  }
  v = BigInt(v);
  if (v < 0n) v = (1n << 256n) + v;
  if (v < 0n || v >= 1n << 256n) throw new Error("out of range");
  return Buffer.from(v.toString(16).padStart(64, "0"), "hex");
}
const encode = (...vals) => Buffer.concat(vals.map(word));

export const COMMIT_TAG = hex(keccak256(Buffer.from("TroyHiddenOrders.v1.commitment")));
export const KIND = { STOP_LOSS: 0, LIMIT_BUY: 1, DIP_BID: 2 };
const MAX_SLIPPAGE_BPS = 3000;

/// PlaceParams, exactly as passed to `place` (key = {currency0, currency1, fee, tickSpacing, hooks}).
export function publicHash(p) {
  const k = p.key;
  return keccak256(
    encode(k.currency0, k.currency1, k.fee, k.tickSpacing, k.hooks, p.zeroForOne, p.amountIn, p.source, p.sourceParams, p.maxPriceAge, p.expiry),
  );
}

/// keccak256(abi.encode(COMMIT_TAG, chainId, contract, owner, keccak256(abi.encode(params)), secret))
export function commitment({ chainId, contract, owner }, params, s) {
  return hex(keccak256(encode(COMMIT_TAG, chainId, contract, owner, publicHash(params), s.triggerPx, s.kind, s.maxSlippageBps, s.salt)));
}

/// A new secret. The salt MUST come from a CSPRNG and be fresh per order: with a known or reused
/// salt the trigger falls to a brute force over plausible prices in seconds.
export function makeSecret(triggerPx, kind, maxSlippageBps) {
  let salt;
  do salt = hex(crypto.randomBytes(32));
  while (/^0x0+$/.test(salt));
  return { triggerPx: BigInt(triggerPx), kind, maxSlippageBps, salt };
}

// ------------------------------------------------------------------ ECIES (X25519 + HKDF + AES-256-GCM)

const INFO = Buffer.from("TroyHiddenOrders.v1 aes-256-gcm");
const b64u = (b) => Buffer.from(b).toString("base64url");

function pubKeyObj(raw) {
  return crypto.createPublicKey({ key: { kty: "OKP", crv: "X25519", x: b64u(raw) }, format: "jwk" });
}
function privKeyObj(rawPriv, rawPub) {
  return crypto.createPrivateKey({ key: { kty: "OKP", crv: "X25519", d: b64u(rawPriv), x: b64u(rawPub) }, format: "jwk" });
}
function rawPub(keyObj) {
  return Buffer.from(keyObj.export({ format: "jwk" }).x, "base64url");
}
function aad({ chainId, contract, owner }) {
  return Buffer.concat([Buffer.from("TroyHiddenOrders.v1"), word(chainId), unhex(contract), unhex(owner)]);
}
function kdf(shared, ephPub, keeperPub) {
  return Buffer.from(crypto.hkdfSync("sha256", shared, Buffer.concat([ephPub, keeperPub]), INFO, 32));
}

/// Keeper key pair; publish `publicKey` with setKeeperEncryptionKey, keep `privateKey` off chain.
export function keygen() {
  const { publicKey, privateKey } = crypto.generateKeyPairSync("x25519");
  return { publicKey: hex(rawPub(publicKey)), privateKey: hex(Buffer.from(privateKey.export({ format: "jwk" }).d, "base64url")) };
}

/// App side: the `ciphertext` argument of `place`.
export function encryptSecret(keeperPublicKey, ctx, s) {
  const kp = unhex(keeperPublicKey);
  if (kp.length !== 32) throw new Error("keeper key must be 32-byte X25519");
  const eph = crypto.generateKeyPairSync("x25519");
  const ephPub = rawPub(eph.publicKey);
  const shared = crypto.diffieHellman({ privateKey: eph.privateKey, publicKey: pubKeyObj(kp) });
  const nonce = crypto.randomBytes(12);
  const c = crypto.createCipheriv("aes-256-gcm", kdf(shared, ephPub, kp), nonce);
  c.setAAD(aad(ctx));
  const ct = Buffer.concat([c.update(encode(s.triggerPx, s.kind, s.maxSlippageBps, s.salt)), c.final()]);
  return hex(Buffer.concat([Buffer.from([1]), ephPub, nonce, ct, c.getAuthTag()]));
}

/// Keeper side. Throws if the envelope is not for this owner/contract/chain or was tampered with.
export function decryptSecret(keeper, ctx, envelope) {
  const e = unhex(envelope);
  if (e.length !== 189 || e[0] !== 1) throw new Error("unknown envelope");
  const ephPub = e.subarray(1, 33), nonce = e.subarray(33, 45), ct = e.subarray(45, 173), tag = e.subarray(173);
  const kp = unhex(keeper.publicKey);
  const shared = crypto.diffieHellman({ privateKey: privKeyObj(unhex(keeper.privateKey), kp), publicKey: pubKeyObj(ephPub) });
  const d = crypto.createDecipheriv("aes-256-gcm", kdf(shared, ephPub, kp), nonce);
  d.setAAD(aad(ctx));
  d.setAuthTag(tag);
  const pt = Buffer.concat([d.update(ct), d.final()]);
  const w = (i) => BigInt(hex(pt.subarray(i * 32, i * 32 + 32)));
  return { triggerPx: w(0), kind: Number(w(1)), maxSlippageBps: Number(w(2)), salt: hex(pt.subarray(96, 128)) };
}

/// Keeper side, right after OrderPlaced: is this a fillable secret for this exact order? An order
/// that fails can never be filled by anyone; tell the owner to cancel. NEVER send `execute` for an
/// order that fails here: a reverted execute still publishes the reveal.
export function verifyOrder(ctx, params, commitmentOnChain, s) {
  if (commitment(ctx, params, s).toLowerCase() !== commitmentOnChain.toLowerCase()) return "commitment mismatch";
  if (/^0x0+$/.test(s.salt)) return "zero salt";
  if (s.triggerPx === 0n) return "zero trigger";
  if (s.kind > 2) return "bad kind";
  if (s.maxSlippageBps > MAX_SLIPPAGE_BPS) return "slippage above 30%";
  return "ok";
}

/// Keeper side, every price update: has the revealed trigger crossed? (same rule as the contract)
export function crossed(s, zeroForOne, px) {
  const below = (s.kind === KIND.STOP_LOSS) === zeroForOne;
  return below ? px <= s.triggerPx : px >= s.triggerPx;
}

// ------------------------------------------------------------------ CLI

// Fixed vector, also asserted by test/orders/hidden/TroyHiddenOrders.t.sol (test_commitment_matchesHelper).
export const VECTOR = {
  ctx: { chainId: 99901n, contract: "0x00000000000000000000000000000000000000aa", owner: "0x00000000000000000000000000000000000000bb" },
  params: {
    key: { currency0: "0x0000000000000000000000000000000000000000", currency1: "0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65", fee: 3000, tickSpacing: -60, hooks: "0x0000000000000000000000000000000000000000" },
    zeroForOne: true,
    amountIn: 10n ** 18n,
    source: "0xc8b978582eCdECcf85D2BC7B8D1EAC81cb31bD1E",
    sourceParams: "0x0000000000000000000000000000000000000000000000000000020000009f01",
    maxPriceAge: 60,
    expiry: 1900000000,
  },
  secret: { triggerPx: 55n * 10n ** 18n, kind: 0, maxSlippageBps: 150, salt: "0x" + "11".repeat(32) },
};

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const cmd = process.argv[2];
  if (cmd === "keygen") {
    console.log(JSON.stringify(keygen(), null, 2));
  } else if (cmd === "selftest") {
    const eq = (a, b, m) => { if (a !== b) throw new Error(`${m}: ${a} != ${b}`); };
    eq(hex(keccak256(Buffer.alloc(0))), "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470", "keccak('')");
    eq(hex(keccak256(Buffer.from("abc"))), "0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45", "keccak('abc')");
    eq(hex(keccak256(Buffer.alloc(200, 0x61))).length, 66, "multi-block");
    const k = keygen();
    const s = makeSecret(55n * 10n ** 18n, KIND.STOP_LOSS, 150);
    const env = encryptSecret(k.publicKey, VECTOR.ctx, s);
    eq(unhex(env).length, 189, "envelope size");
    const back = decryptSecret(k, VECTOR.ctx, env);
    eq(JSON.stringify(back, (_, v) => (typeof v === "bigint" ? v.toString() : v)), JSON.stringify(s, (_, v) => (typeof v === "bigint" ? v.toString() : v)), "round trip");
    let refused = false;
    try { decryptSecret(k, { ...VECTOR.ctx, owner: "0x00000000000000000000000000000000000000cc" }, env); } catch { refused = true; }
    eq(refused, true, "envelope copied to another owner must not decrypt");
    const c = commitment(VECTOR.ctx, VECTOR.params, VECTOR.secret);
    eq(verifyOrder(VECTOR.ctx, VECTOR.params, c, VECTOR.secret), "ok", "verify");
    eq(verifyOrder({ ...VECTOR.ctx, owner: "0x00000000000000000000000000000000000000cc" }, VECTOR.params, c, VECTOR.secret), "commitment mismatch", "other owner");
    console.log("COMMIT_TAG     ", COMMIT_TAG);
    console.log("vector commitment", c);
    console.log("selftest ok");
  } else {
    console.log("usage: node scripts/hidden-orders/hidden.mjs selftest | keygen");
  }
}
