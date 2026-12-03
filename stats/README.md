# stats

`update.mjs` reads the $TIX buyback-and-burn numbers from the chain and writes `site/tokenomics.json`, the feed `site/index.html` renders. Node 20+, ESM, one dependency (ethers v6), no external services, no telemetry. Every read completes before anything is written, so an RPC failure exits non-zero and leaves the previous JSON untouched; the write goes to a temp file and is renamed into place.

## Install

```sh
cd stats
npm install
```

## Configure

Set environment variables or create `stats/config.json` (env wins over the file). `OUT` and `CACHE` are resolved relative to the `stats/` directory.

```json
{
  "RPC_URL": "https://rpc.example",
  "TIX": "0xTIX_CONTRACT_ADDRESS",
  "BUYBACK_BURNER": "0xBUYBACK_BURNER_ADDRESS",
  "SPLITTER": "0xSPLITTER_ADDRESS",
  "USDG": "0xUSDG_ADDRESS",
  "OUT": "../site/tokenomics.json",
  "FROM_BLOCK": 0,
  "CHUNK_SIZE": 5000,
  "REORG_BUFFER": 64,
  "HOLDERS_MODE": "none"
}
```

| Key | Required | Meaning |
|---|---|---|
| `RPC_URL` | yes | JSON-RPC endpoint of the chain the contracts live on. |
| `TIX` | yes | $TIX ERC20. |
| `BUYBACK_BURNER` | yes | BuybackBurner address (from `script/DeployTokenomics.s.sol`). |
| `SPLITTER` | yes | Splitter address. |
| `USDG` | yes | Quote asset both contracts hold. |
| `OUT` | no | Output path. Default `../site/tokenomics.json`. |
| `CACHE` | no | Cache path. Default `cache.json` (git-ignored). |
| `FROM_BLOCK` | no | First block scanned for logs. Use the BuybackBurner deployment block, or the $TIX deployment block when `HOLDERS_MODE=logs` (holder balances are replayed from Transfer logs and need the token's whole history). Default `0`. |
| `CHUNK_SIZE` | no | Blocks per `eth_getLogs` call. Lower it if the RPC rejects large ranges. Default `5000`. |
| `REORG_BUFFER` | no | Newest blocks treated as not yet final. Their logs count toward the output but are not cached, so every run scans them again; raise it on a chain with slow finality, set `0` to cache everything. Default `64`. |
| `HOLDERS_MODE` | no | `none` writes `holders: null`. `logs` counts addresses with a nonzero $TIX balance by replaying Transfer logs (the zero and dead addresses are not counted). Default `none`. |

## Run

```sh
node update.mjs
```

Reruns are incremental: `cache.json` stores the last scanned block, the burn tally and, in `logs` mode, every address balance, so each run only fetches new blocks. Only blocks at least `REORG_BUFFER` behind the head are cached; the newest ones are re-scanned on the next run, so a `Burn` or `Transfer` dropped by a reorg never stays in the tally. The cache is keyed to the chain id, the contract addresses and `FROM_BLOCK`; change any of them and it rescans from scratch, as it does when the cached block is ahead of the chain head (a reset local chain). Delete the file to force a full rescan.

Cron, every 5 minutes (adjust the path):

```cron
*/5 * * * * cd /path/to/cryptomemes/stats && /usr/bin/env node update.mjs >> update.log 2>&1
```

## Output

```json
{
  "updatedAt": "2026-10-18T12:00:00.000Z",
  "token": { "symbol": "TIX", "address": "0x...", "totalSupply": "1000000000", "circulating": "999980258.5" },
  "burn": {
    "totalBurned": "19741.5",
    "burnCount": 1,
    "lastBurnAt": "2026-10-18T11:58:12.000Z",
    "lastBurnTx": "0x...",
    "nextBuybackAt": "2026-10-18T17:58:12.000Z",
    "pendingQuote": "796"
  },
  "holders": null
}
```

Amounts are decimal strings in whole token units (decimals read on-chain, no trailing zeros); timestamps are ISO-8601 UTC; `null` where unknown.

| Field | Meaning |
|---|---|
| `updatedAt` | When this file was written. |
| `token.symbol`, `token.address` | $TIX symbol and address. |
| `token.totalSupply` | `totalSupply()` of $TIX. |
| `token.circulating` | `totalSupply` minus the balance of `0x000…dEaD`. |
| `burn.totalBurned` | `BuybackBurner.totalBurned()`: all $TIX the burner has delivered to the dead address. |
| `burn.burnCount` | Number of `Burn` events the burner has emitted since `FROM_BLOCK` (one per `execute()` or milestone). |
| `burn.lastBurnAt`, `burn.lastBurnTx` | Block time and transaction hash of the latest `Burn`; `null` before the first. |
| `burn.nextBuybackAt` | `BuybackBurner.nextExecutionAt()`: the earliest time anyone may call `execute()` again. A burner that has never executed reports the current time (it is already due). |
| `burn.pendingQuote` | USDG held by the burner plus USDG waiting in the Splitter: fees not yet spent on buybacks. |
| `holders` | Addresses with a nonzero $TIX balance in `logs` mode, otherwise `null`. |
