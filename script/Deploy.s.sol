// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {TicketHook} from "../src/TicketHook.sol";
import {TicketTier} from "../src/TicketTier.sol";
import {OrganizerLP} from "../src/OrganizerLP.sol";
import {TicketRouter} from "../src/TicketRouter.sol";
import {FanPoints} from "../src/FanPoints.sol";

/// @title Deploy
/// @notice Deploys TicketHook at a CREATE2-mined address, a demo "TIX Cup GA" tier, initializes its USDG pool
///         with the dynamic-fee flag, registers the event with a cap at face value, seeds single-sided ticket
///         liquidity just below face through an organizer-owned router, deploys the TicketRouter the hook trusts
///         for presale buys and, when TIX is given, the FanPoints meter that gates them.
/// @dev Env: PRIVATE_KEY, POOL_MANAGER, USDG, SALE_OPEN, EVENT_START (unix seconds), FACE_VALUE_USDG (whole USDG per
///      ticket; the quote's decimals() are read on-chain) or FACE_VALUE_USDG_RAW (raw quote units, overrides).
///      Optional: TIX (deploys FanPoints(TIX) and wires it into the hook), PRESALE_UNTIL (unix seconds, default
///      0 = no presale; otherwise SALE_OPEN < PRESALE_UNTIL <= EVENT_START and TIX must be set), PRESALE_MIN_POINTS
///      (coin-hours required during the presale, default 0), ORGANIZER (EventConfig.organizer; default
///      deployer), TICKET_SUPPLY (default 1000), LP_RANGE_TICKS (default 120, multiple of 60), LP_UPPER_BPS
///      (default 9500: sale range ends at the last 60-tick boundary at or below the point where the hook's scalp
///      zone begins, so primary buyers pay baseFee; 10000 ends it at the last boundary at or below face, inside
///      the 10% scalp-fee zone), SEAT_BASE_URI. Optional variables must be absent or blank.
///      The demo tier is minted to the deployer and the OrganizerLP is owned by the deployer, because only the
///      deploy key can approve and seed liquidity in one run; hand both over afterwards if ORGANIZER differs.
///      Requires the deterministic CREATE2 deployer 0x4e59b44847b379578588920cA78FbF26c0B4956C on the target
///      chain (the script aborts otherwise).
///      Run:    source .env && forge script script/Deploy.s.sol:Deploy --rpc-url $RPC_URL --broadcast
///      Resume: add --resume to the same command if a broadcast fails part-way (never re-run from scratch,
///      that would mine a new salt and orphan the first deployment).
contract Deploy is Script {
    using PoolIdLibrary for PoolKey;

    /// @notice Deterministic CREATE2 deployer that forge routes salted `new` through.
    address public constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    uint160 public constant HOOK_FLAGS =
        uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
    int24 public constant TICK_SPACING = 60;

    /// @notice One ticket in TicketTier raw units (18 decimals).
    uint256 public constant TICKET_UNIT = 1e18;
    uint24 public constant DYNAMIC_FEE = LPFeeLibrary.DYNAMIC_FEE_FLAG;

    struct Config {
        uint256 pk;
        address deployer;
        address organizer;
        IPoolManager manager;
        address usdg;
        uint8 quoteDecimals;
        address tix;
        uint256 faceRaw;
        uint64 saleOpen;
        uint64 eventStart;
        uint64 presaleUntil;
        uint256 presaleMinPoints;
        uint256 supplyTickets;
        int24 rangeTicks;
        uint256 upperBps;
        string seatBaseURI;
    }

    struct Result {
        TicketHook hook;
        bytes32 salt;
        TicketTier tier;
        OrganizerLP lp;
        TicketRouter router;
        FanPoints points;
        PoolKey key;
        uint160 capSqrtPriceX96;
        uint160 initSqrtPriceX96;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    function run() external {
        Config memory c = _loadConfig();
        _requireCreate2Deployer();
        Result memory r;

        // 1. Mine a salt so the hook address carries exactly the three permission bits.
        (address expectedHook, bytes32 salt) = HookMiner.find(
            CREATE2_DEPLOYER,
            HOOK_FLAGS,
            type(TicketHook).creationCode,
            abi.encode(c.manager, Currency.wrap(c.usdg), c.deployer)
        );
        r.salt = salt;

        vm.startBroadcast(c.pk);

        r.hook = new TicketHook{salt: salt}(c.manager, Currency.wrap(c.usdg), c.deployer);
        require(address(r.hook) == expectedHook, "hook address mismatch");

        // 2. Demo tier, whole supply minted to the deployer (the organizer for this demo).
        r.tier = new TicketTier(
            "TIX Cup GA", "TIXGA", c.deployer, c.supplyTickets, "TIX Cup Seat", "TIXSEAT", c.seatBaseURI
        );

        // 3. Pool key with sorted currencies.
        (Currency c0, Currency c1) = _sort(address(r.tier), c.usdg);
        r.key = PoolKey(c0, c1, DYNAMIC_FEE, TICK_SPACING, IHooks(address(r.hook)));
        bool ticketIs0 = Currency.unwrap(c1) == c.usdg;

        // 4. Cap at face value; liquidity range ends at the cap on the buy side and starts LP_RANGE_TICKS away.
        r.capSqrtPriceX96 = faceValueToSqrtPriceX96(c.faceRaw, ticketIs0);
        (r.tickLower, r.tickUpper, r.initSqrtPriceX96) = _range(r.capSqrtPriceX96, ticketIs0, c.rangeTicks, c.upperBps);

        // 5. Initialize and register.
        c.manager.initialize(r.key, r.initSqrtPriceX96);
        r.hook
            .registerEvent(
                r.key,
                TicketHook.EventConfig({
                    saleOpen: c.saleOpen,
                    eventStart: c.eventStart,
                    capSqrtPriceX96: r.capSqrtPriceX96,
                    baseFee: r.hook.DEFAULT_BASE_FEE(),
                    scalpFee: r.hook.DEFAULT_SCALP_FEE(),
                    organizer: c.organizer,
                    active: true,
                    presaleUntil: c.presaleUntil,
                    presaleMinPoints: c.presaleMinPoints
                })
            );

        // 6. Single-sided ticket liquidity through an organizer-owned router.
        r.lp = new OrganizerLP(c.manager, c.deployer);
        _seedLiquidity(r, c.supplyTickets * r.tier.TICKET(), ticketIs0);

        // 7. Presale plumbing: the router the hook trusts to name real buyers, and (with TIX) the points meter.
        r.router = new TicketRouter(c.manager);
        r.hook.setTrustedRouter(address(r.router));
        if (c.tix != address(0)) {
            r.points = new FanPoints(IERC20(c.tix));
            r.hook.setFanPoints(address(r.points));
        }

        vm.stopBroadcast();

        _print(c, r);
    }

    /// @dev Approve the router and add all `tickets` as a single-sided position in [tickLower, tickUpper].
    function _seedLiquidity(Result memory r, uint256 tickets, bool ticketIs0) internal {
        r.tier.approve(address(r.lp), tickets);
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(r.tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(r.tickUpper);
        r.liquidity = ticketIs0
            ? LiquidityAmounts.getLiquidityForAmount0(sqrtLower, sqrtUpper, tickets)
            : LiquidityAmounts.getLiquidityForAmount1(sqrtLower, sqrtUpper, tickets);
        r.lp
            .modifyLiquidity(
                r.key,
                ModifyLiquidityParams({
                    tickLower: r.tickLower,
                    tickUpper: r.tickUpper,
                    liquidityDelta: int256(uint256(r.liquidity)),
                    salt: 0
                })
            );
    }

    /// @notice Convert a face value in raw quote units to the pool's sqrtPriceX96 for a 1e18-unit ticket.
    /// @dev sqrtPriceX96 = sqrt(currency1_raw / currency0_raw) * 2^96. Ticket as currency0: price = faceRaw / 1e18.
    ///      Ticket as currency1: price = 1e18 / faceRaw. The 512-bit mulDiv keeps the intermediate exact; the
    ///      256-bit result still needs faceRaw < 2^64 * 1e18 in the first orientation, which is checked.
    /// @param faceRaw Face value in the quote token's raw units (FACE_VALUE_USDG * 10 ** decimals()).
    /// @param ticketIs0 True when the ticket token sorts as currency0 (quote is currency1).
    /// @return sqrtPriceX96 Pool sqrtPrice at exactly face value, rounded down.
    function faceValueToSqrtPriceX96(uint256 faceRaw, bool ticketIs0) public pure returns (uint160 sqrtPriceX96) {
        require(faceRaw != 0, "face value is zero");
        require(faceRaw < (TICKET_UNIT << 64), "face value out of range");
        uint256 ratioX192 = ticketIs0
            ? FullMath.mulDiv(faceRaw, 1 << 192, TICKET_UNIT)
            : FullMath.mulDiv(TICKET_UNIT, 1 << 192, faceRaw);
        uint256 root = Math.sqrt(ratioX192);
        require(root > TickMath.MIN_SQRT_PRICE && root < TickMath.MAX_SQRT_PRICE, "face value out of range");
        // Bounded by MAX_SQRT_PRICE (< 2^160) on the line above, so the cast cannot truncate.
        // forge-lint: disable-next-line(unsafe-typecast)
        sqrtPriceX96 = uint160(root);
    }

    /// @notice Inverse of faceValueToSqrtPriceX96: quote raw units per 1e18-unit ticket at a given sqrtPrice.
    function sqrtPriceX96ToFaceRaw(uint160 sqrtPriceX96, bool ticketIs0) public pure returns (uint256) {
        uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 64);
        return ticketIs0
            ? FullMath.mulDiv(ratioX128, TICKET_UNIT, 1 << 128)
            : FullMath.mulDiv(TICKET_UNIT, 1 << 128, ratioX128);
    }

    /// @dev Tick range for the primary sale. Its buy-side edge is the last spacing-aligned tick at or before
    ///      `upperBps` of the cap (in sqrtPrice space, matching TicketHook.SCALP_ZONE_BPS), and its far edge is
    ///      `rangeTicks` further away. The pool is initialized at the far edge so the whole position is tickets
    ///      only and buyers walk the price toward the buy-side edge. Tick alignment can place that edge up to 60
    ///      ticks (about 0.6% in price) short of the exact target. With upperBps = 9500 the range stops at or
    ///      before the hook's scalp zone; with 10000 it ends at or just below face, inside the scalp-fee zone.
    function _range(uint160 capSqrtPriceX96, bool ticketIs0, int24 rangeTicks, uint256 upperBps)
        internal
        pure
        returns (int24 tickLower, int24 tickUpper, uint160 initSqrtPriceX96)
    {
        if (ticketIs0) {
            // Higher sqrtPrice = pricier ticket. Edge at or below cap * upperBps / 10000.
            uint256 edge = uint256(capSqrtPriceX96) * upperBps / 10_000;
            // Below capSqrtPriceX96 (< 2^160), so the cast cannot truncate.
            // forge-lint: disable-next-line(unsafe-typecast)
            tickUpper = _floorTick(TickMath.getTickAtSqrtPrice(uint160(edge)));
            tickLower = tickUpper - rangeTicks;
            initSqrtPriceX96 = TickMath.getSqrtPriceAtTick(tickLower);
        } else {
            // Lower sqrtPrice = pricier ticket. Edge at or above cap * 10000 / upperBps.
            uint256 edge = uint256(capSqrtPriceX96) * 10_000 / upperBps;
            require(edge < TickMath.MAX_SQRT_PRICE, "range edge out of bounds");
            // Bounded by MAX_SQRT_PRICE (< 2^160) on the line above, so the cast cannot truncate.
            // forge-lint: disable-next-line(unsafe-typecast)
            tickLower = _ceilTick(TickMath.getTickAtSqrtPrice(uint160(edge)));
            if (TickMath.getSqrtPriceAtTick(tickLower) < edge) tickLower += TICK_SPACING;
            tickUpper = tickLower + rangeTicks;
            initSqrtPriceX96 = TickMath.getSqrtPriceAtTick(tickUpper);
        }
        require(tickLower >= TickMath.MIN_TICK && tickUpper <= TickMath.MAX_TICK, "range out of bounds");
    }

    function _floorTick(int24 t) internal pure returns (int24) {
        int24 r = t % TICK_SPACING;
        if (r < 0) r += TICK_SPACING;
        return t - r;
    }

    function _ceilTick(int24 t) internal pure returns (int24) {
        int24 f = _floorTick(t);
        return f == t ? t : f + TICK_SPACING;
    }

    function _sort(address a, address b) internal pure returns (Currency, Currency) {
        return a < b ? (Currency.wrap(a), Currency.wrap(b)) : (Currency.wrap(b), Currency.wrap(a));
    }

    function _loadConfig() internal view returns (Config memory c) {
        c.pk = vm.envUint("PRIVATE_KEY");
        c.deployer = vm.addr(c.pk);
        c.organizer = _optionalAddress("ORGANIZER", c.deployer);
        c.manager = IPoolManager(vm.envAddress("POOL_MANAGER"));
        c.usdg = vm.envAddress("USDG");
        c.tix = _optionalAddress("TIX", address(0));
        require(address(c.manager).code.length > 0, "POOL_MANAGER has no code");
        require(c.usdg.code.length > 0, "USDG has no code");

        c.quoteDecimals = IERC20Metadata(c.usdg).decimals();
        c.faceRaw = _optionalUint("FACE_VALUE_USDG_RAW", 0);
        if (c.faceRaw == 0) c.faceRaw = vm.envUint("FACE_VALUE_USDG") * 10 ** c.quoteDecimals;

        uint256 saleOpen = vm.envUint("SALE_OPEN");
        uint256 eventStart = vm.envUint("EVENT_START");
        require(saleOpen < 2 ** 40 && eventStart < 2 ** 40, "timestamps must be unix seconds");
        require(saleOpen < eventStart, "SALE_OPEN must be before EVENT_START");
        // Off-chain sanity check on operator input; the hook re-validates on registerEvent.
        // forge-lint: disable-next-line(block-timestamp)
        require(eventStart > block.timestamp, "EVENT_START must be in the future");
        // Both bounded below 2^40 above, so the uint64 casts cannot truncate.
        // forge-lint: disable-start(unsafe-typecast)
        c.saleOpen = uint64(saleOpen);
        c.eventStart = uint64(eventStart);
        // forge-lint: disable-end(unsafe-typecast)

        uint256 presaleUntil = _optionalUint("PRESALE_UNTIL", 0);
        require(
            presaleUntil == 0 || (presaleUntil > saleOpen && presaleUntil <= eventStart),
            "PRESALE_UNTIL must be 0 or in (SALE_OPEN, EVENT_START]"
        );
        require(presaleUntil == 0 || c.tix != address(0), "PRESALE_UNTIL requires TIX (FanPoints meter)");
        // Bounded by eventStart (< 2^40) above, so the uint64 cast cannot truncate.
        // forge-lint: disable-next-line(unsafe-typecast)
        c.presaleUntil = uint64(presaleUntil);
        c.presaleMinPoints = _optionalUint("PRESALE_MIN_POINTS", 0);

        c.supplyTickets = _optionalUint("TICKET_SUPPLY", 1000);
        require(c.supplyTickets != 0, "TICKET_SUPPLY is zero");

        uint256 rangeTicks = _optionalUint("LP_RANGE_TICKS", 120);
        // TICK_SPACING and MAX_TICK are positive constants; rangeTicks is bounded by MAX_TICK before the int24 cast.
        // forge-lint: disable-start(unsafe-typecast)
        require(
            rangeTicks != 0 && rangeTicks % uint256(int256(TICK_SPACING)) == 0
                && rangeTicks <= uint256(int256(TickMath.MAX_TICK)),
            "LP_RANGE_TICKS must be a positive multiple of 60 up to MAX_TICK"
        );
        c.rangeTicks = int24(int256(rangeTicks));
        // forge-lint: disable-end(unsafe-typecast)

        c.upperBps = _optionalUint("LP_UPPER_BPS", 9500);
        require(c.upperBps >= 5000 && c.upperBps <= 10_000, "LP_UPPER_BPS must be in [5000, 10000]");
        c.seatBaseURI = vm.envOr("SEAT_BASE_URI", string("https://tix.example/seat/"));
        if (bytes(c.seatBaseURI).length == 0) c.seatBaseURI = "https://tix.example/seat/";
    }

    /// @dev Optional env var read as a string so a blank assignment counts as unset; malformed values still revert.
    function _optionalAddress(string memory name, address dflt) internal view returns (address) {
        string memory raw = vm.envOr(name, string(""));
        return bytes(raw).length == 0 ? dflt : vm.parseAddress(raw);
    }

    function _optionalUint(string memory name, uint256 dflt) internal view returns (uint256) {
        string memory raw = vm.envOr(name, string(""));
        return bytes(raw).length == 0 ? dflt : vm.parseUint(raw);
    }

    function _requireCreate2Deployer() internal view {
        require(CREATE2_DEPLOYER.code.length > 0, "CREATE2 deployer 0x4e59b4... not present on this chain");
    }

    function _print(Config memory c, Result memory r) internal view {
        console2.log("== TicketHook deployment ==");
        console2.log("deployer / hook owner / LP   :", c.deployer);
        console2.log("EventConfig.organizer        :", c.organizer);
        console2.log("PoolManager                  :", address(c.manager));
        console2.log("USDG (quote)                 :", c.usdg);
        console2.log("TicketHook                   :", address(r.hook));
        console2.log("  salt                       :", vm.toString(r.salt));
        console2.log("TicketTier (TIX Cup GA)      :", address(r.tier));
        console2.log("SeatNFT                      :", address(r.tier.seat()));
        console2.log("OrganizerLP                  :", address(r.lp));
        console2.log("TicketRouter (trusted)       :", address(r.router));
        if (c.tix != address(0)) {
            console2.log("TIX                          :", c.tix);
            console2.log("FanPoints                    :", address(r.points));
        } else {
            console2.log("FanPoints                    : not deployed (TIX unset); presale buys revert");
        }
        console2.log("== Event pool ==");
        console2.log("PoolId                       :", vm.toString(PoolId.unwrap(r.key.toId())));
        console2.log("currency0                    :", Currency.unwrap(r.key.currency0));
        console2.log("currency1                    :", Currency.unwrap(r.key.currency1));
        console2.log("fee (dynamic flag)           :", r.key.fee);
        console2.log("tickSpacing                  :", uint256(int256(r.key.tickSpacing)));
        console2.log("hooks                        :", address(r.key.hooks));
        console2.log("quote decimals               :", c.quoteDecimals);
        console2.log("face value (quote raw units) :", c.faceRaw);
        bool ticketIs0 = Currency.unwrap(r.key.currency1) == c.usdg;
        console2.log("ticket is currency0          :", ticketIs0);
        console2.log("sale opens at (quote raw)    :", sqrtPriceX96ToFaceRaw(r.initSqrtPriceX96, ticketIs0));
        console2.log(
            "sale range edge (quote raw)  :",
            sqrtPriceX96ToFaceRaw(TickMath.getSqrtPriceAtTick(ticketIs0 ? r.tickUpper : r.tickLower), ticketIs0)
        );
        console2.log("cap decoded (quote raw)      :", sqrtPriceX96ToFaceRaw(r.capSqrtPriceX96, ticketIs0));
        console2.log("capSqrtPriceX96              :", r.capSqrtPriceX96);
        console2.log("initSqrtPriceX96             :", r.initSqrtPriceX96);
        console2.log("tickLower                    :", r.tickLower);
        console2.log("tickUpper                    :", r.tickUpper);
        console2.log("LP_UPPER_BPS                 :", c.upperBps);
        console2.log("liquidity                    :", r.liquidity);
        console2.log("saleOpen                     :", c.saleOpen);
        console2.log("eventStart                   :", c.eventStart);
        console2.log("presaleUntil (0 = none)      :", c.presaleUntil);
        console2.log("presaleMinPoints             :", c.presaleMinPoints);
    }
}
