// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

/// @title IFanPoints
/// @notice Minimal view the hook needs from the fan-points meter.
interface IFanPoints {
    /// @notice Whole points the wallet holds right now (coin-hours, floored).
    /// @param user Wallet to inspect.
    /// @return Points.
    function pointsOf(address user) external view returns (uint256);
}

/// @title TicketHook
/// @notice Uniswap v4 hook for event-ticket pools: enforces a sale window, a face-value price cap, a scalp-zone
///         fee, and an optional presale window during which only wallets with enough fan points may buy.
/// @dev Every pool behind this hook pairs `quote` with exactly one ticket token. Pools must be initialized with
///      the dynamic-fee flag; the hook overrides the LP fee on every swap. Owner powers are limited to
///      `registerEvent`, `setFanPoints`, `setTrustedRouter`, and the inherited two-step ownership transfer. The
///      hook holds no funds and has no liquidity permissions.
contract TicketHook is BaseHook, Ownable2Step {
    using LPFeeLibrary for uint24;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using BalanceDeltaLibrary for BalanceDelta;

    /// @notice Per-event configuration keyed by PoolId.
    /// @dev Direction model: sqrtPriceX96 is sqrt(currency1 / currency0). When the ticket token is currency0
    ///      (quote is currency1) a HIGHER sqrtPrice means a pricier ticket; when the ticket token is currency1
    ///      (quote is currency0) a LOWER sqrtPrice means a pricier ticket. `capSqrtPriceX96` is always stored
    ///      as the raw pool sqrtPrice at face value, computed by the deployer with the pool's actual currency
    ///      ordering; the hook mirrors the comparison direction via `ticketIsCurrency0`.
    struct EventConfig {
        /// @notice First timestamp at which swaps are allowed (inclusive).
        uint64 saleOpen;
        /// @notice Timestamp at which swaps stop being allowed (exclusive).
        uint64 eventStart;
        /// @notice Raw pool sqrtPriceX96 at face value; the hard cap enforced in afterSwap.
        uint160 capSqrtPriceX96;
        /// @notice LP fee (hundredths of a bip) charged outside the scalp zone.
        uint24 baseFee;
        /// @notice LP fee (hundredths of a bip) charged inside the scalp zone.
        uint24 scalpFee;
        /// @notice Event organizer.
        address organizer;
        /// @notice True once registered; doubles as the existence flag.
        bool active;
        /// @notice End of the presale window (exclusive); 0 = no presale. Otherwise saleOpen < presaleUntil
        ///         <= eventStart. Buys in [saleOpen, presaleUntil) must come through `trustedRouter` from a wallet
        ///         holding at least `presaleMinPoints`.
        uint64 presaleUntil;
        /// @notice Fan points (coin-hours) a wallet needs to buy during the presale window.
        uint256 presaleMinPoints;
    }

    /// @notice Suggested base LP fee for event pools (0.30%).
    uint24 public constant DEFAULT_BASE_FEE = 3000;

    /// @notice Suggested scalp-zone LP fee for event pools (10%).
    uint24 public constant DEFAULT_SCALP_FEE = 100_000;

    /// @notice Scalp zone begins once sqrtPriceX96 is within this fraction of capSqrtPriceX96 (95% in sqrt
    ///         space, about 90.25% of face value in price terms).
    uint256 public constant SCALP_ZONE_BPS = 9500;

    /// @dev Basis-point denominator for SCALP_ZONE_BPS.
    uint256 private constant BPS_DENOMINATOR = 10_000;

    /// @notice Quote currency (USDG) that every pool behind this hook is paired against.
    Currency public immutable quote;

    /// @notice Fan-points meter consulted during presale windows; zero = not configured (presale buys revert).
    IFanPoints public fanPoints;

    /// @notice The only router whose swaps may buy during a presale window; zero = disabled (presale buys revert).
    /// @dev The hook learns the buyer from hookData, which any router can forge. Only this router is trusted to
    ///      encode its real caller, so presale buys are restricted to it.
    address public trustedRouter;

    /// @dev Event configuration per pool; `active` is the existence flag.
    mapping(PoolId => EventConfig) internal _events;

    /// @notice Emitted after every swap on a pool behind this hook.
    /// @dev `user` is decoded from caller-supplied hookData and is only trustworthy when the swap came through
    ///      `trustedRouter`; any other router can name any address.
    /// @param poolId Pool swapped.
    /// @param user Address decoded from hookData, or zero when absent.
    /// @param delta0 Swapper's currency0 delta (positive = received).
    /// @param delta1 Swapper's currency1 delta (positive = received).
    event TicketSwap(PoolId indexed poolId, address indexed user, int128 delta0, int128 delta1);

    /// @notice Emitted when an event pool is registered.
    /// @param poolId Pool registered.
    /// @param config Configuration stored.
    event EventRegistered(PoolId indexed poolId, EventConfig config);

    /// @notice Emitted when the fan-points meter is set.
    /// @param fanPoints New meter, or zero.
    event FanPointsSet(address fanPoints);

    /// @notice Emitted when the trusted router is set.
    /// @param router New trusted router, or zero.
    event TrustedRouterSet(address router);

    /// @notice Pool fee is not the dynamic-fee flag.
    error NotDynamicFee();

    /// @notice Pool has no registered event.
    error PoolNotRegistered();

    /// @notice Swap attempted outside [saleOpen, eventStart).
    /// @param saleOpen Window start (inclusive).
    /// @param eventStart Window end (exclusive).
    error TradingClosed(uint64 saleOpen, uint64 eventStart);

    /// @notice Swap would leave the pool priced above face value.
    /// @param sqrtPriceX96 Post-swap pool sqrtPrice.
    /// @param capSqrtPriceX96 Face-value cap.
    error AboveFaceValue(uint160 sqrtPriceX96, uint160 capSqrtPriceX96);

    /// @notice PoolKey.hooks is not this contract.
    error WrongHook();

    /// @notice Pool does not pair `quote` with exactly one other currency.
    error QuoteMismatch();

    /// @notice Pool already has an active event registration.
    error AlreadyRegistered();

    /// @notice EventConfig failed validation.
    error InvalidConfig();

    /// @notice Presale buy did not come through `trustedRouter` (or no router is trusted).
    error PresaleRouterOnly();

    /// @notice Presale buy attempted while no fan-points meter is set.
    error PresaleNotConfigured();

    /// @notice Buyer holds fewer fan points than the presale requires.
    /// @param user Buyer named by the trusted router.
    /// @param points Points the buyer holds.
    /// @param required Points the presale requires.
    error PresaleNotEligible(address user, uint256 points, uint256 required);

    /// @param _poolManager Uniswap v4 PoolManager.
    /// @param _quote Quote currency every pool is paired against.
    /// @param _owner Initial owner.
    constructor(IPoolManager _poolManager, Currency _quote, address _owner) BaseHook(_poolManager) Ownable(_owner) {
        quote = _quote;
    }

    /// @notice Hook permissions: beforeInitialize, beforeSwap, afterSwap.
    /// @return Permissions struct with exactly those three flags set.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice Rule: a pool may only attach this hook if it uses the dynamic-fee flag.
    function _beforeInitialize(address, PoolKey calldata key, uint160) internal pure override returns (bytes4) {
        if (!key.fee.isDynamicFee()) revert NotDynamicFee();
        return IHooks.beforeInitialize.selector;
    }

    /// @notice Rule: event pools trade only in [saleOpen, eventStart); during [saleOpen, presaleUntil) ticket buys
    ///         must come through `trustedRouter` from a wallet with at least presaleMinPoints fan points; scalpFee
    ///         once sqrtPrice passes 95% of the sqrt cap, else baseFee.
    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        internal
        view
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        EventConfig storage ev = _events[id];
        if (!ev.active) revert PoolNotRegistered();
        // Sale windows span hours to days; second-level timestamp drift cannot move a swap across the boundary.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < ev.saleOpen || block.timestamp >= ev.eventStart) {
            revert TradingClosed(ev.saleOpen, ev.eventStart);
        }

        bool t0 = ticketIsCurrency0(key);
        _checkPresale(ev, sender, t0 ? !params.zeroForOne : params.zeroForOne, hookData);

        (uint160 sqrtP,,,) = poolManager.getSlot0(id);
        // All threshold math in uint256; the mirrored threshold can exceed uint160 only in theory.
        bool scalpZone = t0
            ? (uint256(sqrtP) > uint256(ev.capSqrtPriceX96) * SCALP_ZONE_BPS / BPS_DENOMINATOR)
            : (uint256(sqrtP) < uint256(ev.capSqrtPriceX96) * BPS_DENOMINATOR / SCALP_ZONE_BPS);
        uint24 fee = scalpZone ? ev.scalpFee : ev.baseFee;
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @dev Presale gate. Only ticket BUYS inside [saleOpen, presaleUntil) are gated; sells are never gated.
    ///      The swap must come from `trustedRouter` (the only sender whose hookData names its real caller), a
    ///      fan-points meter must be set, and the named buyer must hold at least `presaleMinPoints`.
    function _checkPresale(EventConfig storage ev, address sender, bool buy, bytes calldata hookData) internal view {
        // Presale windows span hours; second-level timestamp drift is immaterial.
        // forge-lint: disable-next-line(block-timestamp)
        if (ev.presaleUntil == 0 || block.timestamp >= ev.presaleUntil || !buy) return;
        if (sender != trustedRouter || trustedRouter == address(0)) revert PresaleRouterOnly();
        if (address(fanPoints) == address(0)) revert PresaleNotConfigured();
        address user = _userFromHookData(hookData);
        uint256 pts = fanPoints.pointsOf(user);
        if (pts < ev.presaleMinPoints) revert PresaleNotEligible(user, pts, ev.presaleMinPoints);
    }

    /// @notice Rule: an event-pool swap may never leave the price above face value (AboveFaceValue).
    /// @dev Emits `TicketSwap` with the user decoded from hookData, which is only trustworthy when `sender` is
    ///      `trustedRouter`.
    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta delta, bytes calldata hookData)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        emit TicketSwap(id, _userFromHookData(hookData), delta.amount0(), delta.amount1());

        (uint160 sqrtP,,,) = poolManager.getSlot0(id);
        uint160 cap = _events[id].capSqrtPriceX96;
        if (ticketIsCurrency0(key) ? sqrtP > cap : sqrtP < cap) revert AboveFaceValue(sqrtP, cap);
        return (IHooks.afterSwap.selector, 0);
    }

    /// @notice Register an event pool. One-shot and immutable: once stored, neither the cap, the sale window nor
    ///         the presale terms can be changed by anyone, including the owner. This is a deliberate trust property.
    /// @dev May be called before or after the pool is initialized. If the pool already exists its current price
    ///      must not sit above the cap, otherwise every swap would revert AboveFaceValue from the first trade.
    ///      Fees must be strictly below MAX_LP_FEE: at exactly 100% Pool.swap rejects every exact-output swap.
    ///      `presaleUntil` is either 0 (no presale) or strictly after saleOpen and at most eventStart.
    /// @param key Pool key; must point at this hook, use the dynamic-fee flag, and pair `quote` with one token.
    /// @param cfg Event configuration; must be active with a valid window, cap, fees and presale.
    function registerEvent(PoolKey calldata key, EventConfig calldata cfg) external onlyOwner {
        if (address(key.hooks) != address(this)) revert WrongHook();
        if (!key.fee.isDynamicFee()) revert NotDynamicFee();
        if (!_pairsQuote(key)) revert QuoteMismatch();
        PoolId id = key.toId();
        if (_events[id].active) revert AlreadyRegistered();
        // The event must start in the future; second-level timestamp drift is immaterial at this granularity.
        // forge-lint: disable-next-line(block-timestamp)
        if (cfg.eventStart <= block.timestamp) revert InvalidConfig();
        if (
            !cfg.active || cfg.organizer == address(0) || cfg.saleOpen >= cfg.eventStart
                || cfg.capSqrtPriceX96 <= TickMath.MIN_SQRT_PRICE || cfg.capSqrtPriceX96 >= TickMath.MAX_SQRT_PRICE
                || cfg.baseFee >= LPFeeLibrary.MAX_LP_FEE || cfg.scalpFee >= LPFeeLibrary.MAX_LP_FEE
        ) revert InvalidConfig();
        if (cfg.presaleUntil != 0 && (cfg.presaleUntil <= cfg.saleOpen || cfg.presaleUntil > cfg.eventStart)) {
            revert InvalidConfig();
        }
        // Guard against a pool that was initialized (permissionlessly) on the wrong side of the cap.
        (uint160 cur,,,) = poolManager.getSlot0(id);
        if (cur != 0 && (ticketIsCurrency0(key) ? cur > cfg.capSqrtPriceX96 : cur < cfg.capSqrtPriceX96)) {
            revert AboveFaceValue(cur, cfg.capSqrtPriceX96);
        }
        _events[id] = cfg;
        emit EventRegistered(id, cfg);
    }

    /// @notice Set the fan-points meter consulted during presale windows. Zero disables presale buys entirely.
    /// @dev Together with `setTrustedRouter`, `registerEvent` and the two-step ownership transfer this is the whole
    ///      owner surface. It moves no funds and touches no registered event; it can only tighten or loosen who
    ///      may buy during a presale window.
    /// @param fanPoints_ Meter address, or zero.
    function setFanPoints(address fanPoints_) external onlyOwner {
        fanPoints = IFanPoints(fanPoints_);
        emit FanPointsSet(fanPoints_);
    }

    /// @notice Set the router whose swaps may buy during presale windows. Zero disables presale buys entirely.
    /// @dev Together with `setFanPoints`, `registerEvent` and the two-step ownership transfer this is the whole
    ///      owner surface. It moves no funds and touches no registered event; it can only tighten or loosen who
    ///      may buy during a presale window.
    /// @param router Router address, or zero.
    function setTrustedRouter(address router) external onlyOwner {
        trustedRouter = router;
        emit TrustedRouterSet(router);
    }

    /// @notice True when the non-quote token is currency0 (quote is currency1).
    /// @param key Pool key to inspect.
    /// @return True if `key.currency1 == quote`.
    function ticketIsCurrency0(PoolKey calldata key) public view returns (bool) {
        return Currency.unwrap(key.currency1) == Currency.unwrap(quote);
    }

    /// @notice Event configuration for a pool; `active == false` means unregistered.
    /// @param id Pool id.
    /// @return Stored EventConfig.
    function getEvent(PoolId id) external view returns (EventConfig memory) {
        return _events[id];
    }

    /// @dev True when exactly one of the pool's currencies is `quote`.
    function _pairsQuote(PoolKey calldata key) internal view returns (bool) {
        bool q0 = Currency.unwrap(key.currency0) == Currency.unwrap(quote);
        bool q1 = Currency.unwrap(key.currency1) == Currency.unwrap(quote);
        return q0 != q1;
    }

    /// @notice Decode the end-user address from the first 32 bytes of hookData.
    /// @dev `sender` in hook callbacks is the router, never the end user, so the user must come from hookData.
    ///      hookData is caller-supplied and unauthenticated: any router can name any address. That is why the
    ///      presale gate only accepts swaps from `trustedRouter`, which always encodes its real caller. Never
    ///      reverts: returns zero for empty or short data, and truncates garbage to an address.
    /// @param d Raw hookData.
    /// @return User address, or zero when `d` is shorter than 32 bytes.
    function _userFromHookData(bytes calldata d) internal pure returns (address) {
        if (d.length < 32) return address(0);
        return address(uint160(uint256(bytes32(d[:32]))));
    }
}
