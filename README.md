# TicketHook

Uniswap v4 hook that turns event tickets into fungible per-tier ERC20s traded against USDG with a hard face-value price cap. Each tier is a fixed-supply 18-decimal `TicketTier` token (1e18 = one seat) in its own dynamic-fee pool behind `TicketHook`. The hook reverts any swap that would leave the pool priced above face value, switches the LP fee from the event's `baseFee` to its `scalpFee` (0.30% and 10% with the deploy script's defaults) once the price is above 90.25% of face, only lets the pool trade in `[saleOpen, eventStart)`, and can reserve the first stretch of a sale for wallets holding enough fan points. `TicketTier.redeem()` burns one ticket for a `SeatNFT`.

What this gives an organizer is a transparent primary-sale venue: the rules are code anyone can read, the pool cannot settle above face, ordinary buyers pay 0.30%, settlement is instant, and a redeemed seat is an NFT with on-chain provenance. What it does not give anyone is an end to scalping. Tickets are plain ERC20s, so the cap binds only inside pools behind this hook; anyone can resell OTC or on another venue at any price, and bots still win a primary sale on speed. The presale gate narrows who may buy early; it does not tell fans from bots.

This repo is the on-chain utility for $TIX, a memecoin launched on the Pons launchpad on Robinhood Chain (an Arbitrum Orbit L2) and paired with USDG. The hook is not attached to the Pons $TIX/USDG pool; it governs separate ticket pools the deployer creates. $TIX touches the hook through `FanPoints` only: holding it accrues points, and an event's presale window can require a minimum number of them. The fee contracts that buy back and burn $TIX live in `src/tokenomics/`; see [Tokenomics](#tokenomics).

## How the hook works

`TicketHook` requests three permissions: `beforeInitialize`, `beforeSwap`, `afterSwap` (`getHookPermissions`). It has no liquidity or donate permissions, so liquidity can be added or removed at any time. Every pool behind it pairs the immutable `quote` currency (USDG) with exactly one ticket token; the ticket may sort as `currency0` or `currency1`, and `ticketIsCurrency0(key)` (`key.currency1 == quote`) tells the hook which way to compare prices. Hook reverts reach the caller wrapped by `PoolManager` as `CustomRevert.WrappedError(hook, hookSelector, innerRevert, Hooks.HookCallFailed())`.

**Rule 1: dynamic fee only.** `_beforeInitialize` reverts `NotDynamicFee()` unless `key.fee == LPFeeLibrary.DYNAMIC_FEE_FLAG` (`0x800000`). `registerEvent` repeats the check. The hook sets the LP fee on every swap by returning `fee | LPFeeLibrary.OVERRIDE_FEE_FLAG` from `beforeSwap`.

**Rule 2: sale window.** `_beforeSwap` reverts `PoolNotRegistered()` if no `EventConfig` is stored for the pool, then reverts `TradingClosed(saleOpen, eventStart)` unless `saleOpen <= block.timestamp < eventStart`. `saleOpen` is inclusive, `eventStart` exclusive. `redeem()` is not time-gated.

**Rule 3: presale gate.** When `presaleUntil != 0` and `block.timestamp < presaleUntil`, a ticket buy (the swapper receives the ticket token: `!zeroForOne` when the ticket is `currency0`, `zeroForOne` when it is `currency1`) passes `_checkPresale`, which reverts, in order: `PresaleRouterOnly()` unless `sender == trustedRouter` and `trustedRouter != address(0)`; `PresaleNotConfigured()` if `fanPoints == address(0)`; `PresaleNotEligible(user, points, required)` if `fanPoints.pointsOf(user) < presaleMinPoints`, where `user` is decoded from the first 32 bytes of `hookData`. Sells are never gated, and nothing is gated once `presaleUntil` passes or when it is 0. The router restriction exists because `hookData` is caller-supplied: any router can name any address, and only `TicketRouter` always encodes its real caller. With `presaleMinPoints == 0` every wallet is eligible but buys must still come through the trusted router.

**Rule 4: scalp fee.** `_beforeSwap` reads the pre-swap `sqrtPriceX96` and returns `scalpFee` inside the scalp zone, `baseFee` outside it. The zone starts once the sqrt price passes `SCALP_ZONE_BPS = 9500` of `capSqrtPriceX96`: 95% in sqrt space, 90.25% of face in price. Ticket as `currency0`: zone when `sqrtP > cap * 9500 / 10000`. Ticket as `currency1`: zone when `sqrtP < cap * 10000 / 9500`. The comparison is strict, so a pool sitting exactly on the threshold quotes `baseFee`. The fee is fixed before the swap executes, so a swap that starts below the zone and ends inside it pays `baseFee`; every swap that starts inside the zone, buy or sell, pays `scalpFee`. Suggested values: `DEFAULT_BASE_FEE = 3000` (0.30%), `DEFAULT_SCALP_FEE = 100_000` (10%).

**Rule 5: face-value cap.** `_afterSwap` reads the post-swap `sqrtPriceX96` and reverts `AboveFaceValue(sqrtPriceX96, capSqrtPriceX96)` if it is on the expensive side of the cap: `sqrtP > cap` when the ticket is `currency0`, `sqrtP < cap` when it is `currency1`. The revert rolls back the whole swap and leaves the pool price unchanged. Landing exactly on the cap succeeds.

**Every swap** on every pool behind the hook emits `TicketSwap(poolId, user, delta0, delta1)` from `_afterSwap`. `user` is the address in the first 32 bytes of `hookData`, or zero; it is trustworthy only when the swap came through `trustedRouter`.

### Admin surface

- `registerEvent(PoolKey key, EventConfig cfg)`: `onlyOwner`, one-shot. Checks, in order: `WrongHook()` (`key.hooks != this`), `NotDynamicFee()`, `QuoteMismatch()` (exactly one currency must be `quote`), `AlreadyRegistered()`, `InvalidConfig()` (`eventStart <= block.timestamp`, `!active`, `organizer == address(0)`, `saleOpen >= eventStart`, `capSqrtPriceX96 <= TickMath.MIN_SQRT_PRICE`, `capSqrtPriceX96 >= TickMath.MAX_SQRT_PRICE`, `baseFee >= LPFeeLibrary.MAX_LP_FEE`, `scalpFee >= LPFeeLibrary.MAX_LP_FEE`, or `presaleUntil != 0` with `presaleUntil <= saleOpen` or `presaleUntil > eventStart`), then `AboveFaceValue(current, cap)` if the pool is already initialized on the expensive side of the cap. Emits `EventRegistered(poolId, cfg)`. No function changes or deactivates a stored config afterwards, owner included; the cap, the window and the presale terms are permanent.
- `setFanPoints(address)`: `onlyOwner`, reversible. Sets the meter consulted by Rule 3; zero makes every presale buy revert `PresaleNotConfigured`. Emits `FanPointsSet`.
- `setTrustedRouter(address)`: `onlyOwner`, reversible. Sets the only router whose swaps may buy during a presale; zero makes every presale buy revert `PresaleRouterOnly`. Emits `TrustedRouterSet`.
- `Ownable2Step`: `transferOwnership`, `acceptOwnership`, `renounceOwnership`.
- Views: `getEvent(PoolId)`, `ticketIsCurrency0(PoolKey)`, `quote()`, `fanPoints()`, `trustedRouter()`.
- Not present: withdraw, rescue, sweep, mint, tax, blacklist, pause, upgrade. The hook holds no funds.

### Components

- `TicketTier`: ERC20, 18 decimals, `TICKET = 1e18`. The constructor mints `supplyTickets * TICKET` to `organizer` and deploys a `SeatNFT` with itself as `minter`; it reverts `ZeroOrganizer()` or `ZeroSupply()`. `redeem()` burns `TICKET` from `msg.sender`, calls `seat.mint(msg.sender)`, emits `Redeemed(holder, tokenId)`. No mint function, no owner.
- `SeatNFT`: ERC721. `minter` is immutable; `mint(to)` reverts `NotMinter()` for anyone else, assigns ids from 1 (`nextId`), uses `_safeMint`, emits `SeatMinted(to, id)`. `tokenURI(id)` is the constructor's base URI followed by `id` (an empty base URI yields `""`; only `Deploy.s.sol` substitutes a default). No owner, no URI setter.
- `OrganizerLP`: `IUnlockCallback` router with immutable `manager` and `owner`. `modifyLiquidity(key, params)` reverts `NotOwner()` unless `msg.sender == owner`; `unlockCallback` reverts `NotManager()` unless called by the `PoolManager`. Positions are keyed to the router inside the `PoolManager`; tokens are pulled from `owner` on add (owner must `approve` the router) and paid to `owner` on remove, accrued fees included. ERC20 pools only. It exists because the v4-core test routers let anyone withdraw any position they hold.
- `FanPoints`: loyalty meter over one ERC20 (`token`, immutable). One point is one whole coin held for one hour: `POINT = 10 ** token.decimals() * 3600` raw token-seconds. Each wallet has a `Checkpoint {uint128 balance, uint64 updatedAt, uint256 accrued}`. `rawOf(user)` returns 0 if `token.balanceOf(user) < cp.balance`, else `cp.accrued + cp.balance * (now - cp.updatedAt)`; `pointsOf(user) = rawOf(user) / POINT`. `sync()` and `sync(address)` (anyone may sync anyone) write a new checkpoint at the live balance and time: if the balance is below the checkpoint the accrual is zeroed and `Reset(user, from, to)` is emitted, otherwise the elapsed accrual is credited; `Synced(user, balance, points)` always follows. Accrual between syncs uses the checkpointed balance, so coins acquired after a sync earn nothing until the next one. Reverts `ZeroAddress()` in the constructor and `BalanceTooLarge()` if a balance exceeds `uint128`. No owner, no funds, no upgrade. Points are not a token. Limits are listed under [What it does not prevent](#what-it-does-not-prevent).
- `TicketRouter`: `IUnlockCallback` swap router with immutable `manager`, no owner, no state, no balances. `swap(key, zeroForOne, amountSpecified, sqrtPriceLimitX96, limit)` reverts `InvalidAmount()` for a zero amount and `NativeNotSupported()` for a pool with native ETH, then swaps with `hookData = abi.encode(msg.sender)`. `amountSpecified < 0` is exact input and `limit` is the minimum output; `amountSpecified > 0` is exact output and `limit` is the maximum input; a breach reverts `SlippageExceeded(actual, limit)`. The input is pulled from the caller (who must `approve` the router) and the output paid to the caller inside `unlockCallback`, which reverts `NotPoolManager()` for any other caller. A `sqrtPriceLimitX96` reached early ends the swap with a partial fill; `limit` is still enforced on the other side. Anyone may use it on any ERC20 pool; it is "official" only in that the hook trusts it.

## Architecture

```
   any router: initialize / swap / modifyLiquidity          TicketRouter: swap(key, dir, amount, priceLimit, limit)
                      |                                      hookData = abi.encode(msg.sender); no owner, no state
                      |                                                        |
                      v                                                        v
+-------------------------------------------------------------------------------------------+
|                                   Uniswap v4 PoolManager                                  |
|                                                                                           |
|  +----------------------------------+                                                     |
|  | TicketTier / USDG        (event) |   one pool per tier, any number of tiers           |
|  | fee   = DYNAMIC_FEE_FLAG         |                                                     |
|  | hooks = TicketHook               |                                                     |
|  +----------------------------------+                                                     |
|                    |                                                                      |
+--------------------|----------------------------------------------------------------------+
                     |  beforeInitialize / beforeSwap / afterSwap
                     v
    +-----------------------------------------------------------------------------------+
    |                                    TicketHook                                     |
    |  swaps only in [saleOpen, eventStart); post-swap price never above                |
    |  capSqrtPriceX96; fee = baseFee or scalpFee                                       |
    |  in [saleOpen, presaleUntil): ticket buys only via trustedRouter, buyer needs     |
    |  fanPoints.pointsOf(buyer) >= presaleMinPoints; sells never gated                 |
    |  owner: registerEvent (one-shot), setFanPoints, setTrustedRouter; holds no funds  |
    +-----------------------------------------------------------------------------------+
                     |  pointsOf(buyer)  (view)
                     v
    +--------------------------------+   balanceOf   +--------------------------------+
    |           FanPoints            | ------------> |  $TIX   (plain ERC20, Pons)    |
    |  points = whole coins x hours  |               |  not behind the hook           |
    |  per-wallet checkpoint; sync() |               +--------------------------------+
    |  no owner, no funds            |
    +--------------------------------+

    organizer wallet: holds the TicketTier supply, approves OrganizerLP
           |
           |  modifyLiquidity (owner only)
           v
    +---------------+
    |  OrganizerLP  |   unlock -> manager.modifyLiquidity -> settle / take  ---> PoolManager
    |  owner-only   |   position keyed to OrganizerLP; tokens to/from owner      (event pool)
    +---------------+

    ticket holder
           |
           |  redeem(): _burn(msg.sender, 1e18)
           v
    +---------------+                              +---------------+
    |  TicketTier   |   seat.mint(msg.sender) ---> |    SeatNFT    |
    |  ERC20, 18 dec|   minter == TicketTier       |    ERC721     |
    +---------------+                              +---------------+

    Pons v3 hook fee: 1% of every $TIX trade, in USDG. Pons keeps 30%, the creator share is 70%.
           |
           v  swept by Pons's operator into the Pons fee escrow, credited to the creator fee recipient
    +------------------+  0.5% to caller    +--------------------------+                 +-------------+
    |    PonsBurner    | -----------------> |  $TIX / USDG Pons pool   | --------------> |  0x...dEaD  |
    |  fee recipient;  |  claim USDG, buy   |  Uniswap v4, Pons hook,  |  bought $TIX    |   burned    |
    |  no owner        |  at most ~1% price |  locked liquidity        |  never touches  |             |
    |                  |  move per 30 min   |                          |  the burner     |             |
    +------------------+                    +--------------------------+                 +-------------+

    +----------------------------------+
    | Pons launchpad $TIX / USDG pool  |   NOT connected: no TicketHook, no window, no cap, no fee override.
    | hooks != TicketHook              |
    +----------------------------------+
```

```
src/
  TicketHook.sol               Hook: _beforeInitialize, _beforeSwap (window, presale gate, fee), _afterSwap (cap);
                               registerEvent, setFanPoints, setTrustedRouter
  TicketTier.sol               Fixed-supply 18-decimal ERC20 ticket tier; deploys its SeatNFT; redeem()
  SeatNFT.sol                  ERC721 seat receipt; single immutable minter; ids from 1; fixed base URI
  OrganizerLP.sol              Owner-only liquidity router (IUnlockCallback); ERC20 pools only
  FanPoints.sol                Coin-hours meter over one ERC20; per-wallet checkpoint; sync(); no owner, no funds
  TicketRouter.sol             Swap router that names its real caller in hookData; min-out / max-in limit; stateless
  tokenomics/
    V4Swapper.sol              Abstract: exact-input swaps through the PoolManager over timelocked hookless routes
    Splitter.sol               Receives creator fees, converts to USDG, forwards to three immutable outputs; 0.5% bounty
    BuybackBurner.sol          Spends 20% of its USDG every 6 hours buying $TIX sent to 0x...dEaD; milestone table
                               (V4Swapper, Splitter and BuybackBurner are the earlier design for hookless pools: tested,
                               not deployed, not used by $TIX)
    PonsBurner.sol             LIVE PATH. Ownerless creator-fee sink for a Pons v3 launch: claims USDG from the Pons
                               escrow, buys $TIX in its Pons pool capped at ~1% price impact per call, 30 min cadence,
                               0.5% caller bounty, output straight to 0x...dEaD
    IPonsLaunch.sol            Pons v3 factory and hook interfaces used by the launch script and the fork test
script/
  Deploy.s.sol                 Env-driven deploy: mines the hook salt, deploys tier + hook + OrganizerLP, initializes and
                               registers the event pool (with presale terms), seeds single-sided liquidity, deploys the
                               TicketRouter and trusts it, deploys FanPoints(TIX) when TIX is set
  DeployTokenomics.s.sol       Earlier design only: BuybackBurner + Splitter with timelocked routes. Not used by $TIX
  Launch.s.sol                 Launches on Pons v3 against USDG (no dev buy, 0% creator tax, Pons buyback off), deploys
                               PonsBurner and transfers the launch's creator fee recipient to it
  go-live.sh                   One resumable command: Launch.s.sol, then Deploy.s.sol with the new token, then fills the
                               site and docs with the deployed addresses. Refuses to launch twice
  export-public.sh             Builds a one-commit public copy of the repo plus a gh-pages branch holding site/
test/
  TicketHook.t.sol             73 tests (1 fuzz) in 11 sections: deployment state, dynamic-fee init, window, unregistered
                               pools, cap, scalp fee, mirrored ordering, presale gate, admin, redemption, hook address flags
  FanPoints.t.sol              12 tests: checkpoint math, floor, new coins after sync, resets, invisible round trip,
                               third-party sync, events, constructor and uint128 bounds
  TicketRouter.t.sol           12 tests: exact-in / exact-out both directions, slippage, partial fill at price limit,
                               holds nothing, approval, native, callback auth, hook sees the real caller
  OrganizerLP.t.sol            5 tests: owner add/remove, single-sided add, NotOwner, NotManager, ZeroOwner
  tokenomics/
    Splitter.t.sol             27 tests: split math, every input path, maxIn cap and cadence, reverts, timelock,
                               reentrancy, forbidden surface, slot constants
    BuybackBurner.t.sol        23 tests: execute and cadence, minChunk floor, maxIn, reverts, milestones, timelock,
                               forbidden surface, slot constants
    PonsBurner.fork.t.sol      8 tests against live Pons v3 on a Robinhood Chain fork (launch, fee sweep, claim, capped
                               buy, burn, cadence, drain, constructor checks). Skipped unless FORK_RPC is set
stats/
  update.mjs                   Node (ethers v6) feed writer: burned, burn count, last burn, next buyback, pending USDG,
                               holders (optional log scan) -> site/tokenomics.json; incremental cache; cron every 5 min
```

## Quickstart

Toolchain: Foundry, solc `0.8.26`, `evm_version = "cancun"`, `via_ir = false`, optimizer at 200 runs (`foundry.toml`). Dependencies are git submodules pinned in `foundry.lock`: `uniswap/v4-periphery` at `9969eec` (main branch; v4-core is nested at `lib/v4-periphery/lib/v4-core`), `OpenZeppelin/openzeppelin-contracts` `v5.7.0`, and `OpenZeppelin/uniswap-hooks` `v1.2.1`, which provides `BaseHook` since v4-periphery removed its copy in commit `5da22e60`. Import paths come from `remappings.txt` (`auto_detect_remappings = false`).

```sh
git clone --recurse-submodules <repo-url>
cd cryptomemes
foundryup
forge build
forge test
```

### Deploy

`script/Deploy.s.sol:Deploy` runs one broadcast that:

1. Mines a CREATE2 salt with `HookMiner` so the hook address carries exactly `BEFORE_INITIALIZE_FLAG | BEFORE_SWAP_FLAG | AFTER_SWAP_FLAG`. `BaseHook`'s constructor reverts `Hooks.HookAddressNotValid` for any other bit pattern. Deployment goes through the deterministic CREATE2 deployer `0x4e59b44847b379578588920cA78FbF26c0B4956C`; the script aborts if that address has no code on the target chain.
2. Deploys `TicketHook(POOL_MANAGER, USDG, deployer)`.
3. Deploys the demo tier `TIX Cup GA` / `TIXGA` (seat collection `TIX Cup Seat` / `TIXSEAT`) with `TICKET_SUPPLY` tickets minted to the deployer.
4. Builds the `PoolKey` with sorted currencies, `fee = DYNAMIC_FEE_FLAG`, `tickSpacing = 60`, `hooks = TicketHook`.
5. Computes `capSqrtPriceX96 = faceValueToSqrtPriceX96(faceRaw, ticketIs0)` where `faceRaw = FACE_VALUE_USDG * 10 ** USDG.decimals()` (decimals read on-chain) or `FACE_VALUE_USDG_RAW`.
6. Initializes the pool at the far edge of the sale range and calls `registerEvent` with `DEFAULT_BASE_FEE` / `DEFAULT_SCALP_FEE`, `presaleUntil = PRESALE_UNTIL` and `presaleMinPoints = PRESALE_MIN_POINTS`.
7. Deploys `OrganizerLP(POOL_MANAGER, deployer)`, approves it, and adds the whole tier supply as a single-sided position spanning `LP_RANGE_TICKS`. The buy-side edge is the last 60-tick boundary on the cheap side of `LP_UPPER_BPS` of the sqrt cap (`sqrtP <= cap * LP_UPPER_BPS / 10000` when the ticket is `currency0`, `sqrtP >= cap * 10000 / LP_UPPER_BPS` when it is `currency1`; both are `(LP_UPPER_BPS / 10000)^2` of face in price): `9500` stops at or before the scalp zone so primary buyers pay `baseFee`; `10000` stops at or just below face, inside the 10% zone. Tick alignment can leave the edge up to 60 ticks (about 0.6% in price) short of the target.
8. Deploys `TicketRouter(POOL_MANAGER)` and calls `setTrustedRouter` on the hook. If `TIX` is set, deploys `FanPoints(TIX)` and calls `setFanPoints`; otherwise the meter is unset and every presale buy reverts.
9. Prints every address, the `PoolKey`, `PoolId`, salt, cap, init price, ticks, liquidity, presale terms, and the decoded sale-open, range-edge and cap prices in raw quote units.

Target chain: Robinhood Chain if a v4 `PoolManager` exists there, otherwise Base. The tokenomics contracts have no deploy script yet.

```sh
cp .env.example .env
# fill RPC_URL, PRIVATE_KEY, POOL_MANAGER, USDG, SALE_OPEN, EVENT_START; adjust the optional vars
source .env

# dry run: simulates against the RPC, sends nothing
forge script script/Deploy.s.sol:Deploy --rpc-url $RPC_URL

# broadcast
forge script script/Deploy.s.sol:Deploy --rpc-url $RPC_URL --broadcast

# partial failure: resume the same run. Never restart from scratch; a fresh run mines a new salt
# and orphans the first deployment.
forge script script/Deploy.s.sol:Deploy --rpc-url $RPC_URL --broadcast --resume
```

Optional variables take their default when absent or blank; a malformed value reverts. `SALE_OPEN`, `EVENT_START` and `PRESALE_UNTIL` are unix seconds (`date -v+1d +%s` on macOS, `date -d '+1 day' +%s` on Linux).

| Variable | Required | Default | Meaning |
|---|---|---|---|
| `RPC_URL` | yes | none | RPC endpoint. Consumed by the `forge script` command line, not by the script. |
| `PRIVATE_KEY` | yes | none | Deployer key. Becomes hook owner, `OrganizerLP` owner and holder of the tier supply. |
| `POOL_MANAGER` | yes | none | Uniswap v4 `PoolManager` address. Must have code. |
| `USDG` | yes | none | Quote token address. Must have code; `decimals()` is read on-chain. |
| `FACE_VALUE_USDG` | unless `FACE_VALUE_USDG_RAW` is set | none | Face value in whole quote units per ticket; scaled by `10 ** decimals()`. |
| `SALE_OPEN` | yes | none | First swap-allowed timestamp, inclusive. Must be `< EVENT_START` and `< 2^40`. |
| `EVENT_START` | yes | none | Timestamp at which swaps stop, exclusive. Must be in the future and `< 2^40`. |
| `TIX` | no | unset | $TIX token address. When set, deploys `FanPoints(TIX)` and wires it into the hook with `setFanPoints`. Required when `PRESALE_UNTIL` is set. |
| `PRESALE_UNTIL` | no | 0 | End of the presale window, exclusive. 0 = no presale; otherwise `SALE_OPEN < PRESALE_UNTIL <= EVENT_START`, and `TIX` must be set. |
| `PRESALE_MIN_POINTS` | no | 0 | Fan points (coin-hours) a wallet needs to buy during the presale. 0 lets every wallet through, but buys must still come through the `TicketRouter`. |
| `ORGANIZER` | no | deployer | Stored as `EventConfig.organizer`. Must be nonzero (`registerEvent` reverts `InvalidConfig` otherwise); the hook never uses it for authorization. |
| `FACE_VALUE_USDG_RAW` | no | 0 | Face value in raw quote units. Overrides `FACE_VALUE_USDG` when nonzero. |
| `TICKET_SUPPLY` | no | 1000 | Whole tickets minted to the deployer. Must be nonzero. |
| `LP_RANGE_TICKS` | no | 120 | Width of the sale range in ticks. Positive multiple of 60, at most `TickMath.MAX_TICK`. |
| `LP_UPPER_BPS` | no | 9500 | Buy-side edge of the sale range as basis points of the sqrt cap. Range `[5000, 10000]`. |
| `SEAT_BASE_URI` | no | `https://tix.example/seat/` | `SeatNFT` base URI. Blank falls back to the default. |

## Registering a pool and an event

```solidity
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {TicketHook} from "../src/TicketHook.sol";
import {Deploy} from "./Deploy.s.sol";

contract RegisterExample is Script {
    function run(IPoolManager manager, TicketHook hook, address tier, address organizer, uint160 initSqrtPriceX96)
        external
    {
        address usdg = Currency.unwrap(hook.quote());

        // 1. PoolKey: sorted currencies, dynamic-fee flag, this hook. Any static fee reverts NotDynamicFee.
        (Currency c0, Currency c1) =
            tier < usdg ? (Currency.wrap(tier), Currency.wrap(usdg)) : (Currency.wrap(usdg), Currency.wrap(tier));
        PoolKey memory key = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG, // 0x800000
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        bool ticketIs0 = hook.ticketIsCurrency0(key); // key.currency1 == quote

        // 2. Cap: the raw pool sqrtPriceX96 at face value, using the pool's actual currency ordering.
        //    faceRaw is in the quote token's raw units.
        uint256 faceRaw = 50 * 10 ** IERC20Metadata(usdg).decimals();
        uint160 cap = new Deploy().faceValueToSqrtPriceX96(faceRaw, ticketIs0);
        //    Same value by hand (TICKET_UNIT = 1e18, result rounded down, must lie strictly inside
        //    (TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE)):
        //      ticketIs0 : cap = sqrt(faceRaw * 2^192 / 1e18)
        //      otherwise : cap = sqrt(1e18 * 2^192 / faceRaw)

        // 3. Initialize (anyone may) and register (owner only).
        uint64 saleOpen = uint64(block.timestamp + 1 days);
        vm.startBroadcast();
        manager.initialize(key, initSqrtPriceX96); // at or on the cheap side of cap
        hook.registerEvent(
            key,
            TicketHook.EventConfig({
                saleOpen: saleOpen,
                eventStart: uint64(block.timestamp + 8 days),
                capSqrtPriceX96: cap,
                baseFee: hook.DEFAULT_BASE_FEE(), // 3000    = 0.30%
                scalpFee: hook.DEFAULT_SCALP_FEE(), // 100_000 = 10%
                organizer: organizer,
                active: true,
                presaleUntil: saleOpen + 2 hours, // first two hours are a presale; 0 = no presale
                presaleMinPoints: 100 // coin-hours, e.g. 10 whole $TIX held for 10 hours
            })
        );
        vm.stopBroadcast();
    }
}
```

Invoke it with the arguments in signature order (the example needs the pool's intended initial price; use the far
edge of your sale range, never a value on the expensive side of the cap):

```sh
forge script script/RegisterExample.s.sol:RegisterExample \
  --sig "run(address,address,address,address,uint160)" \
  $POOL_MANAGER $HOOK $TIER $ORGANIZER $INIT_SQRT_PRICE_X96 \
  --rpc-url $RPC_URL --broadcast
```

Ordering rules the hook enforces:

- `registerEvent` accepts an uninitialized key or an initialized pool. For an initialized pool the current price must be at or on the cheap side of `capSqrtPriceX96` (`sqrtP <= cap` when the ticket is `currency0`, `sqrtP >= cap` when it is `currency1`); otherwise it reverts `AboveFaceValue(current, cap)`.
- Validation order: `WrongHook` -> `NotDynamicFee` -> `QuoteMismatch` -> `AlreadyRegistered` -> `InvalidConfig` -> `AboveFaceValue`. `InvalidConfig` requires `active == true`, `organizer != address(0)`, `saleOpen < eventStart`, `eventStart > block.timestamp`, `TickMath.MIN_SQRT_PRICE < capSqrtPriceX96 < TickMath.MAX_SQRT_PRICE`, both fees `< LPFeeLibrary.MAX_LP_FEE` (`1_000_000`), and `presaleUntil` either 0 or in `(saleOpen, eventStart]`.
- Currency order is decided by address sort, so `capSqrtPriceX96` must be computed for the ordering the key actually has. Getting it backwards makes every buy revert `AboveFaceValue` or removes the cap entirely.
- Between `initialize` and `registerEvent` the pool accepts liquidity and rejects swaps with `PoolNotRegistered`.
- Registration is permanent. A second `registerEvent` reverts `AlreadyRegistered`.
- A presale needs `setFanPoints` and `setTrustedRouter` to have been called with nonzero addresses before `saleOpen`; `Deploy.s.sol` does both when `TIX` is set. Until then presale buys revert and sells go through.

Buying during a presale:

```solidity
// Points: hold $TIX and check in. Points accrue on the checkpointed balance, so sync after acquiring coins.
fanPoints.sync();                       // or fanPoints.sync(wallet): anyone may sync anyone
uint256 pts = fanPoints.pointsOf(wallet); // whole coins x hours since the checkpoint, floored

// Buys inside [saleOpen, presaleUntil) must come through hook.trustedRouter(), which pulls the input
// from the caller: approve it first. Exact-output buy of one ticket (1e18) for at most maxIn USDG.
IERC20(usdg).approve(address(router), maxIn);
bool zeroForOne = !hook.ticketIsCurrency0(key); // receive the ticket token
uint160 priceLimit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
router.swap(key, zeroForOne, int256(1e18), priceLimit, maxIn);
// Reverts (wrapped by the PoolManager): PresaleRouterOnly through any other router, PresaleNotConfigured
// with no meter set, PresaleNotEligible(wallet, pts, presaleMinPoints) with too few points,
// SlippageExceeded(actual, maxIn) from the router. Sells are never gated.
```

## Threat model

### What the hook enforces

- Dynamic-fee pools only. `_beforeInitialize` and `registerEvent` both revert `NotDynamicFee()`, and every swap's LP fee is set by the hook through `OVERRIDE_FEE_FLAG`.
- Event pools swap only inside `[saleOpen, eventStart)`. Anything else reverts `TradingClosed`.
- Inside `[saleOpen, presaleUntil)` a ticket buy must come from `trustedRouter`, a meter must be set, and the buyer named by the router must hold at least `presaleMinPoints`. Any other buy reverts `PresaleRouterOnly`, `PresaleNotConfigured` or `PresaleNotEligible`. Sells are never gated.
- No swap on an event pool leaves the pool price above face value. `_afterSwap` reverts `AboveFaceValue` and the swap is rolled back; the direction follows the pool's currency ordering via `ticketIsCurrency0`.
- Inside the scalp zone every swap, buy or sell, pays `scalpFee`; outside it pays `baseFee`.
- A pool that points at the hook but is not registered cannot swap (`PoolNotRegistered`).
- `registerEvent` is one-shot. There is no setter, no deactivation and no re-registration (`AlreadyRegistered`); the owner cannot move the cap, the window or the presale terms after the fact.
- `registerEvent` refuses a pool already initialized on the expensive side of the cap (`AboveFaceValue`), so a permissionless `PoolManager.initialize` above face value before registration cannot produce a live event pool. A pool initialized inside the scalp zone but at or below the cap is accepted and simply starts out charging `scalpFee`.
- The hook has no liquidity or donate permissions. LPs can add or remove liquidity at any time regardless of window or cap.
- The owner surface is `registerEvent`, `setFanPoints`, `setTrustedRouter` and `Ownable2Step`. There is no withdraw, rescue, sweep, mint, tax, blacklist, pause or upgrade path, and the hook holds no funds.
- The hook address must carry exactly the three permission bits; `BaseHook`'s constructor reverts `Hooks.HookAddressNotValid` otherwise.
- `TicketTier` supply is fixed at construction, `SeatNFT.mint` accepts only the `TicketTier` that deployed it, and `OrganizerLP.modifyLiquidity` accepts only its `owner`.
- `TicketRouter` always passes `abi.encode(msg.sender)` as `hookData`, holds no balances between calls, and enforces the caller's `limit`. `FanPoints` has no owner, holds nothing, and only reads `balanceOf`.

### What it does not prevent

- What the cap does and does not do. It bounds the pool's post-swap price, inside pools behind this hook, during the sale window. It does not follow the ticket: `TicketTier` is a plain ERC20, so anyone can sell a ticket OTC, on a pool without the hook, or on any other venue at any price. It does not stop a fast buyer from clearing the primary sale first; it only guarantees that whoever buys from the pool pays at most face. It does not bound all-in cost: `DEFAULT_SCALP_FEE = 100_000` is a 10% LP fee taken from the swap input, so inside the zone a buyer's cost per ticket reaches up to `face / 0.9`, about 11% over face.
- Presale gate limits. The gate is an eligibility check, not an allowance: one eligible wallet can buy every ticket the liquidity offers. Points come from holding $TIX for long enough, which a bot can do as well as a fan. Many wallets can each be made eligible, at the cost of holding `presaleMinPoints` worth of coin-hours in each. An eligible buyer can transfer tickets to anyone immediately, and sells are never gated. While the window is open no other router can buy at all, so a wallet that does not use `TicketRouter` is locked out of the presale even with enough points. `presaleMinPoints == 0` turns the gate into a router-only rule.
- FanPoints limits. The meter cannot see transfers; it compares the live balance with the last checkpoint. A dip that is fully restored before any read or sync is invisible. The same coins moved between wallets that each checked in while holding them can accrue in each of them. Anyone can `sync` anyone, which turns a dip the holder meant to restore quietly into a permanent reset. Treat points as a loyalty signal, not as proof of continuous holding. The gate being eligibility-only means none of this lets a wallet buy more than any single eligible wallet could.
- Trusted router and meter as owner powers. `setTrustedRouter` and `setFanPoints` are reversible. The owner can point the router at a contract that names any buyer it likes, point the meter at a contract that returns any number, or set either to zero and halt presale buys on every pool. Each of these decides only who may buy during a presale window; none moves funds, touches a registered event, or affects trading after `presaleUntil`.
- Initialize front-running. Anyone can `PoolManager.initialize` a key that points at the hook. If the owner registers first, `registerEvent` skips the price guard for the uninitialized pool (`cur == 0`) and the pool can then be initialized on the expensive side of the cap: it stays registered, and every swap that leaves the price there reverts `AboveFaceValue`; only a sell inside the window that brings the price to or past the cap goes through. If the key was already initialized at any price, `Deploy.s.sol`'s own `initialize` reverts `PoolAlreadyInitialized` and the run stops before `registerEvent`. When registering an existing pool by hand, `registerEvent` reverts `AboveFaceValue` if the price is on the expensive side of the cap, and that key is dead as an event pool; at or on the cheap side it registers normally. Initialize first, then register in the same run, as `Deploy.s.sol` and the example above do.
- The scalp threshold is in sqrt space. `SCALP_ZONE_BPS = 9500` applied to `capSqrtPriceX96` is 90.25% of face in price, not 95%. The fee is chosen from the pre-swap price, so a single swap can run from below the zone all the way to the cap paying `baseFee`.
- The organizer as LP. The organizer's wallet holds the tier supply and owns the `OrganizerLP`; it decides where liquidity sits, can pull it mid-sale, and receives every LP fee, scalp fees included. The hook takes no cut and does not stop the organizer from buying its own tickets.
- Router slippage. `TicketRouter` has no oracle; `limit` is the only protection against a sandwiched or partially filled swap, and a loose `sqrtPriceLimitX96` plus a loose `limit` accepts whatever the pool gives.
- Redemption is irreversible and metadata is fixed. `redeem()` burns the ticket; there is no un-redeem. The `SeatNFT` base URI is set once at construction with no setter, so `tokenURI` keeps pointing at that host whether or not it still serves anything.
- No pause, no upgrade. Nothing stops a registered event pool except `eventStart` passing or LPs removing liquidity. The contracts are not proxies; a bug ships forever.
- Dependency pins. `foundry.lock` pins `openzeppelin-contracts` `v5.7.0`, `uniswap-hooks` `v1.2.1` and `v4-periphery` at commit `9969eec`, a main-branch commit rather than a release. The hook inherits whatever those libraries do, and nothing in this repo verifies the audit status of those pins.
- Demo custody. `Deploy.s.sol` mints the tier to the deploy key and makes that key the hook owner (so also the party that picks the meter and the trusted router) and the `OrganizerLP` owner. `ORGANIZER` only fills `EventConfig.organizer`, which the hook stores and emits but never reads for authorization. Hand over ownership and tokens manually after deployment.

## Tokenomics

Three sentences. No team tokens and no presale. Creator fees buy back and burn $TIX. Holding $TIX earns fan points that unlock early access to ticket presales.

The contract behind the second sentence is `src/tokenomics/PonsBurner.sol`. $TIX is a Pons v3 launch, so it trades in a Uniswap v4 pool behind the Pons hook from the first block. That hook charges 1% on the USDG side of every trade, Pons keeps 30% of it, and the remaining 70% is credited to the launch's creator fee recipient in the Pons fee escrow. `script/Launch.s.sol` makes the PonsBurner that recipient. Anyone can call `execute()` once per 30 minutes: it claims the credited USDG, pays the caller 0.5%, swaps at most the amount that moves the pool price by about 1% (or 1 USDG if that is larger) for $TIX in the Pons pool, and has the PoolManager deliver the $TIX straight to `0x...dEaD`. The burner has no owner and no function that moves funds anywhere else, so nobody, the deployer included, can redirect the fees or patch the contract. Pons decides when fees are swept into the escrow, and the Pons protocol owner (a 2-of-3 multisig) can reassign any launch's fee recipient; `TOKENOMICS.md` states both.

An earlier design for plain Uniswap v4 pools is still in the repo and is not deployed: `src/tokenomics/Splitter.sol` and `src/tokenomics/BuybackBurner.sol`, both on the `V4Swapper` base (owner-proposed routes behind a 24-hour timelock with a 7-day execution grace, hookless pools only, static fee at most 3%, per-swap `maxIn`, no withdraw, rescue, sweep, pause, upgrade or delegatecall). The Splitter receives creator fees in any routed asset, pays the caller 0.5%, converts to USDG and forwards to three immutable addresses; its constants still read 50/40/10 and the immutables are named `buybackBurner`, `dividendVault` and `jackpot`, and at deployment all three are set to the BuybackBurner with the dividend asset set to USDG itself, so 100% of converted fees arrive at the burner as USDG. The BuybackBurner lets anyone call `execute()` every 6 hours to spend 20% of its USDG balance (floored at `minChunk`, capped by the route's `maxIn`) buying $TIX delivered straight to `0x...dEaD`, pays the caller 0.5%, emits `Burn` and `Buyback`, and tracks `totalBurned`; its owner may `triggerMilestone` from a table fixed at deployment, which spends only funds already held. The third sentence is `FanPoints` plus the hook's presale gate, described above. Plain-language version, trust assumptions and addresses: [TOKENOMICS.md](TOKENOMICS.md).

## Status

Unaudited. Demo only.

- `FORK_RPC=https://rpc.mainnet.chain.robinhood.com forge test --match-contract PonsBurnerFork`: 8 tests pass against the live Pons v3 contracts (a real launch through the factory, trading, an operator sweep, the burner's claim, capped buy and burn).
- `forge test`: 152 tests pass across 6 suites (the 8 fork tests are skipped without `FORK_RPC`). `test/TicketHook.t.sol` 73 (including `testFuzz_Window_Boundary` at 256 runs): deployment state, dynamic-fee init, the sale window, unregistered pools, the cap, the scalp fee, the mirrored currency ordering, the presale gate (untrusted routers, mirrored buy direction, point thresholds, resets, hookData spoofing, the `presaleUntil` boundary, setters), admin and `Ownable2Step`, redemption, hook-address flag validation. `test/FanPoints.t.sol` 12. `test/TicketRouter.t.sol` 12. `test/OrganizerLP.t.sol` 5. `test/tokenomics/Splitter.t.sol` 27. `test/tokenomics/BuybackBurner.t.sol` 23.
- `script/DeployTokenomics.s.sol` deploys BuybackBurner and Splitter (every leg aimed at the burner unless `DEV_WALLET` is set) and proposes routes behind the 24h timelock; proven end to end on a local Anvil chain (distribute, executeRoute, execute, burn). `stats/update.mjs` reads chain state and writes `site/tokenomics.json` on a cron; see `stats/README.md`.

## License

MIT. See `LICENSE`. Copyright 2026 TIX contributors.
