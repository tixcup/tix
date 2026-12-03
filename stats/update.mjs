#!/usr/bin/env node
// Reads $TIX buyback-and-burn stats from the chain and writes site/tokenomics.json in the schema the site renders.
//
// Config comes from env vars, falling back to stats/config.json (see README.md):
//   RPC_URL, TIX, BUYBACK_BURNER, SPLITTER, USDG         required
//   OUT            output path, relative to this directory   default ../site/tokenomics.json
//   CACHE          cache path, relative to this directory    default cache.json
//   FROM_BLOCK     first block to scan for logs              default 0
//   CHUNK_SIZE     blocks per eth_getLogs call               default 5000
//   REORG_BUFFER   newest blocks re-scanned on every run     default 64
//   HOLDERS_MODE   "none" | "logs"                           default none
//
// Every read happens before anything is written, so an RPC failure exits 1 and leaves the previous JSON in place.
// The output is written to a temp file and renamed into place. The cache makes log scans incremental: it persists
// totals only up to `latest - REORG_BUFFER`, so the newest blocks are scanned again next run and a log dropped or
// moved by a reorg never sticks in the tally. A cache ahead of the chain head (chain reset) is discarded.

import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { Contract, Interface, JsonRpcProvider, formatUnits, getAddress, id } from "ethers";

const HERE = dirname(fileURLToPath(import.meta.url));
const ZERO = "0x0000000000000000000000000000000000000000";
const DEAD = "0x000000000000000000000000000000000000dEaD";
const CACHE_VERSION = 1;

const ERC20_ABI = [
  "function symbol() view returns (string)",
  "function decimals() view returns (uint8)",
  "function totalSupply() view returns (uint256)",
  "function balanceOf(address) view returns (uint256)",
  "event Transfer(address indexed from, address indexed to, uint256 value)",
];
const BURNER_ABI = [
  "function totalBurned() view returns (uint256)",
  "function lastExecution() view returns (uint256)",
  "function nextExecutionAt() view returns (uint256)",
  "function pendingQuote() view returns (uint256)",
  "event Burn(uint256 amount)",
];

async function loadConfig() {
  let file = {};
  try {
    file = JSON.parse(await readFile(resolve(HERE, "config.json"), "utf8"));
  } catch (err) {
    if (err.code !== "ENOENT") throw err;
  }
  const get = (key, dflt) => {
    const v = process.env[key] ?? file[key];
    return v === undefined || v === "" ? dflt : v;
  };
  const required = (key) => {
    const v = get(key);
    if (v === undefined) throw new Error(`missing ${key} (set it in the environment or stats/config.json)`);
    return v;
  };
  const uint = (key, dflt) => {
    const n = Number(get(key, dflt));
    if (!Number.isInteger(n) || n < 0) throw new Error(`${key} must be a non-negative integer`);
    return n;
  };
  const holdersMode = String(get("HOLDERS_MODE", "none"));
  if (holdersMode !== "none" && holdersMode !== "logs") throw new Error('HOLDERS_MODE must be "none" or "logs"');
  const chunkSize = uint("CHUNK_SIZE", 5000);
  if (chunkSize === 0) throw new Error("CHUNK_SIZE must be positive");
  return {
    rpcUrl: String(required("RPC_URL")),
    tix: getAddress(required("TIX")),
    // BURNER_ADDRESS is the PonsBurner written by the launch; BUYBACK_BURNER is the older name for the same slot.
    burner: getAddress(get("BURNER_ADDRESS") ?? required("BUYBACK_BURNER")),
    // Only the earlier Splitter design has one; the PonsBurner needs none.
    splitter: get("SPLITTER") ? getAddress(get("SPLITTER")) : null,
    usdg: getAddress(required("USDG")),
    out: resolve(HERE, String(get("OUT", "../site/tokenomics.json"))),
    cache: resolve(HERE, String(get("CACHE", "cache.json"))),
    fromBlock: uint("FROM_BLOCK", 0),
    chunkSize,
    reorgBuffer: uint("REORG_BUFFER", 64),
    holdersMode,
  };
}

async function loadCache(path, key, latest) {
  try {
    const cache = JSON.parse(await readFile(path, "utf8"));
    const same = cache.version === CACHE_VERSION && cache.key
      && Object.keys(key).every((k) => String(cache.key[k]) === String(key[k]));
    if (!same) {
      console.error("cache is for a different chain/contracts or version; rescanning from FROM_BLOCK");
    } else if ((cache.lastScannedBlock ?? -1) > latest || (cache.holdersScannedBlock ?? -1) > latest) {
      console.error(`cache is ahead of the chain head (block ${latest}); chain reset? rescanning from FROM_BLOCK`);
    } else {
      return cache;
    }
  } catch (err) {
    if (err.code !== "ENOENT") console.error(`ignoring unreadable cache: ${err.message}`);
  }
  return { version: CACHE_VERSION, key };
}

/** Walk `[from, to]` in `chunk`-sized eth_getLogs calls, in order. */
async function scanLogs(provider, filter, from, to, chunk, onLog) {
  for (let start = from; start <= to; start += chunk) {
    const end = Math.min(start + chunk - 1, to);
    const logs = await provider.getLogs({ ...filter, fromBlock: start, toBlock: end });
    for (const log of logs) onLog(log);
  }
}

/** Decimal string in whole token units, no trailing zeros ("1990", "0.5"). */
function decimal(raw, decimals) {
  return formatUnits(raw, decimals).replace(/\.?0+$/, "");
}

function iso(unixSeconds) {
  return new Date(Number(unixSeconds) * 1000).toISOString();
}

async function writeAtomic(path, text) {
  await mkdir(dirname(path), { recursive: true });
  const tmp = `${path}.${process.pid}.tmp`;
  await writeFile(tmp, text);
  await rename(tmp, path);
}

async function main() {
  const cfg = await loadConfig();
  const provider = new JsonRpcProvider(cfg.rpcUrl, undefined, { staticNetwork: true, batchMaxCount: 1 });
  const network = await provider.getNetwork();
  const latest = await provider.getBlockNumber();
  const at = { blockTag: latest };

  const tix = new Contract(cfg.tix, ERC20_ABI, provider);
  const usdg = new Contract(cfg.usdg, ERC20_ABI, provider);
  const burner = new Contract(cfg.burner, BURNER_ABI, provider);

  const [symbol, decimals, totalSupply, deadBalance, totalBurned, lastExecution, nextExecutionAt] =
    await Promise.all([
      tix.symbol(at),
      tix.decimals(at),
      tix.totalSupply(at),
      tix.balanceOf(DEAD, at),
      burner.totalBurned(at),
      burner.lastExecution(at),
      burner.nextExecutionAt(at),
    ]);
  const [usdgDecimals, burnerQuote, splitterQuote] = await Promise.all([
    usdg.decimals(at),
    // The PonsBurner reports what it holds plus what it can claim from Pons; older burners only hold a balance.
    burner.pendingQuote(at).catch(() => usdg.balanceOf(cfg.burner, at)),
    cfg.splitter ? usdg.balanceOf(cfg.splitter, at) : 0n,
  ]);

  const cache = await loadCache(cfg.cache, {
    chainId: network.chainId.toString(),
    tix: cfg.tix,
    burner: cfg.burner,
    fromBlock: cfg.fromBlock,
  }, latest);

  // Blocks above `safe` may still be reorged: their logs count toward this run's output but are not persisted, so
  // the next run scans them again. On a chain younger than the buffer nothing is persisted yet (safe = FROM_BLOCK - 1).
  const safe = Math.max(cfg.fromBlock - 1, latest - cfg.reorgBuffer);

  // Burn events since the last scan. Each Burn(amount) is one buyback or milestone burn. `burns` is the tally over
  // every log up to `latest` (for the output); `safeBurns` stops at `safe` (for the cache).
  const burnFrom = cache.lastScannedBlock === undefined ? cfg.fromBlock : cache.lastScannedBlock + 1;
  const burns = { count: cache.burnCount ?? 0, lastAt: cache.lastBurnAt ?? null, lastTx: cache.lastBurnTx ?? null };
  const safeBurns = { ...burns };
  let lastBurnLog = null;
  let lastSafeBurnLog = null;
  await scanLogs(provider, { address: cfg.burner, topics: [id("Burn(uint256)")] }, burnFrom, latest, cfg.chunkSize, (log) => {
    burns.count += 1;
    lastBurnLog = log;
    if (log.blockNumber <= safe) {
      safeBurns.count += 1;
      lastSafeBurnLog = log;
    }
  });
  const stamp = async (tally, log) => {
    if (!log) return;
    tally.lastAt = iso((await provider.getBlock(log.blockNumber)).timestamp);
    tally.lastTx = log.transactionHash;
  };
  await stamp(burns, lastBurnLog);
  if (lastSafeBurnLog === lastBurnLog) Object.assign(safeBurns, { lastAt: burns.lastAt, lastTx: burns.lastTx });
  else await stamp(safeBurns, lastSafeBurnLog);

  // Holder count: replay Transfer logs into per-address balances, incrementally. Needs FROM_BLOCK at or before
  // the token's first transfer, or balances are wrong. The zero address and the dead address are not holders.
  // `balances` (persisted) stops at `safe`; the transfers in (safe, latest] are applied to a copy for the output.
  let holders = null;
  let balances = null;
  let holdersScannedBlock = cache.holdersScannedBlock;
  if (cfg.holdersMode === "logs") {
    balances = new Map(Object.entries(cache.balances ?? {}).map(([a, v]) => [a, BigInt(v)]));
    const iface = new Interface(ERC20_ABI);
    const from = holdersScannedBlock === undefined ? cfg.fromBlock : holdersScannedBlock + 1;
    const apply = (map, log) => {
      const { args } = iface.parseLog(log);
      const [sender, receiver, value] = [getAddress(args.from), getAddress(args.to), args.value];
      if (sender !== ZERO) map.set(sender, (map.get(sender) ?? 0n) - value);
      if (receiver !== ZERO) map.set(receiver, (map.get(receiver) ?? 0n) + value);
    };
    const unsafeLogs = [];
    await scanLogs(provider, { address: cfg.tix, topics: [id("Transfer(address,address,uint256)")] }, from, latest, cfg.chunkSize, (log) => {
      if (log.blockNumber <= safe) apply(balances, log);
      else unsafeLogs.push(log);
    });
    for (const [addr, bal] of balances) if (bal <= 0n) balances.delete(addr);
    const current = new Map(balances);
    for (const log of unsafeLogs) apply(current, log);
    holders = [...current].filter(([addr, bal]) => bal > 0n && addr !== DEAD).length;
    holdersScannedBlock = Math.max(safe, holdersScannedBlock ?? safe);
  }

  const now = new Date();
  // A burner that has never executed may run at any time; report "now" rather than 1970 + 6h.
  const nextBuybackAt = lastExecution === 0n ? now.toISOString() : iso(nextExecutionAt);

  const out = {
    updatedAt: now.toISOString(),
    token: {
      symbol,
      address: cfg.tix,
      totalSupply: decimal(totalSupply, decimals),
      circulating: decimal(totalSupply - deadBalance, decimals),
    },
    burn: {
      totalBurned: decimal(totalBurned, decimals),
      burnCount: burns.count,
      lastBurnAt: burns.lastAt,
      lastBurnTx: burns.lastTx,
      nextBuybackAt,
      pendingQuote: decimal(burnerQuote + splitterQuote, usdgDecimals),
    },
    holders,
  };

  await writeAtomic(cfg.out, `${JSON.stringify(out, null, 2)}\n`);

  // Persist only what is final: totals as of `safe`. If a reorg deeper than the buffer shrank the chain below the
  // cached block, nothing new qualifies and the cached values stand.
  const nextCache = {
    ...cache,
    lastScannedBlock: Math.max(safe, cache.lastScannedBlock ?? safe),
    burnCount: safeBurns.count,
    lastBurnAt: safeBurns.lastAt,
    lastBurnTx: safeBurns.lastTx,
    holdersScannedBlock,
    balances: balances ? Object.fromEntries([...balances].map(([a, v]) => [a, v.toString()])) : cache.balances,
  };
  await writeAtomic(cfg.cache, `${JSON.stringify(nextCache)}\n`);

  console.log(`wrote ${cfg.out} at block ${latest}: ${out.burn.totalBurned} ${symbol} burned in ${burns.count} burns, ${out.burn.pendingQuote} quote pending`);
}

main().catch((err) => {
  console.error(`update failed: ${err.shortMessage ?? err.message ?? err}`);
  process.exit(1);
});
