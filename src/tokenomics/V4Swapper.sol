// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title V4Swapper
/// @notice Shared base for the tokenomics contracts: exact-input swaps straight through the Uniswap v4 PoolManager
///         over owner-configured, timelocked pool routes. No external router, no periphery, no oracle.
/// @dev One `Route` per named slot. The owner proposes a route, anyone may execute it once `ROUTE_DELAY` has
///      passed, and the owner may cancel a pending proposal. A matured proposal that nobody executes within
///      `ROUTE_GRACE` (7 days) is dead and must be re-proposed, so no sleeper routes survive a renounce. Concrete
///      contracts define the slot names and the (tokenIn, tokenOut) pair each slot must connect via
///      `_expectedPair`.
///      Routes must be hookless pools with a static LP fee of at most `MAX_ROUTE_FEE`. The owner's timelocked
///      route power can therefore only move a conversion between hookless standard-fee pools connecting the same
///      pair; it cannot change recipients or take a cut beyond the pool's LP fee cap.
///      `maxIn` bounds the input of a single swap. Callers are permissionless and there is no price oracle, so the
///      cap is the only bound on how much value a sandwich attacker can extract from one call.
///      Ownership is `Ownable2Step`; inheriting contracts add nothing to the owner surface beyond what they
///      document. Swaps require the pool to consume the full input (partial fills revert).
abstract contract V4Swapper is IUnlockCallback, Ownable2Step {
    using CurrencySettler for Currency;
    using LPFeeLibrary for uint24;

    /// @notice A swap route: the pool to trade through, whether it is live, and the per-swap input cap.
    /// @param key Uniswap v4 pool key (currencies sorted, no hook, static fee of at most `MAX_ROUTE_FEE`).
    /// @param active False disables the slot.
    /// @param maxIn Maximum input per swap call in raw units of the input token; 0 = unlimited.
    struct Route {
        PoolKey key;
        bool active;
        uint256 maxIn;
    }

    /// @notice A proposed route waiting out the timelock.
    /// @param route Route that will be installed.
    /// @param eta Earliest timestamp at which `executeRoute` succeeds; it stays executable until
    ///        `eta + ROUTE_GRACE`. 0 = no proposal.
    struct PendingRoute {
        Route route;
        uint64 eta;
    }

    /// @dev Data passed through `poolManager.unlock` to `unlockCallback`.
    struct CallbackData {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        address recipient;
    }

    /// @notice Delay between proposing a route and being able to execute it.
    uint256 public constant ROUTE_DELAY = 24 hours;

    /// @notice Window after a proposal's `eta` during which it may still be executed. A matured proposal nobody
    ///         executes within it is dead and must be re-proposed.
    uint256 public constant ROUTE_GRACE = 7 days;

    /// @notice Largest exact-input amount the PoolManager accepts (fits in int128).
    uint256 public constant MAX_SWAP_IN = 2 ** 127 - 1;

    /// @notice Highest static LP fee a route's pool may charge, in hundredths of a bip (3%).
    uint24 public constant MAX_ROUTE_FEE = 30_000;

    /// @notice Uniswap v4 PoolManager.
    IPoolManager public immutable poolManager;

    /// @dev Installed routes by slot.
    mapping(bytes32 slot => Route) internal _routes;

    /// @dev Pending proposals by slot.
    mapping(bytes32 slot => PendingRoute) internal _pending;

    /// @notice A route was proposed for `slot` and becomes executable at `eta`.
    event RouteProposed(bytes32 indexed slot, Route route, uint64 eta);

    /// @notice A pending route was installed for `slot`.
    event RouteSet(bytes32 indexed slot, Route route);

    /// @notice A pending route for `slot` was withdrawn by the owner.
    event RouteCancelled(bytes32 indexed slot);

    /// @notice Callback caller is not the PoolManager.
    error NotPoolManager();

    /// @notice The pool did not consume the full input or returned nothing.
    error SwapFailed();

    /// @notice A required address was zero.
    error ZeroAddress();

    /// @notice The slot has no active route.
    error RouteMissing();

    /// @notice The route's currencies do not match the requested (tokenIn, tokenOut).
    error RouteMismatch();

    /// @notice The proposed route failed validation (unsorted or wrong currencies, a hook, a dynamic or
    ///         above-`MAX_ROUTE_FEE` fee, or bad tick spacing).
    error InvalidRoute();

    /// @notice The slot is not one this contract routes through.
    error UnknownSlot(bytes32 slot);

    /// @notice No proposal is pending for the slot.
    error NoPendingRoute(bytes32 slot);

    /// @notice The proposal's timelock has not elapsed.
    error TimelockNotReady(uint64 eta);

    /// @notice The proposal matured at `eta` but was not executed within `ROUTE_GRACE`; it must be re-proposed.
    error ProposalExpired(uint64 eta);

    /// @notice Swap input was zero or above `MAX_SWAP_IN`.
    error InvalidAmount();

    /// @notice Swap input exceeds the route's `maxIn`.
    error ExceedsMaxIn(uint256 amountIn, uint256 maxIn);

    /// @param pm Uniswap v4 PoolManager.
    /// @param initialOwner Address that may propose and cancel routes.
    constructor(IPoolManager pm, address initialOwner) Ownable(initialOwner) {
        if (address(pm) == address(0)) revert ZeroAddress();
        poolManager = pm;
    }

    // ------------------------------------------------------------------------------------------------------------
    // Route timelock
    // ------------------------------------------------------------------------------------------------------------

    /// @notice Propose a route for `slot`. Replaces any pending proposal and restarts its timelock.
    /// @dev The key is validated even when `route.active` is false, so disabling a slot means re-proposing its
    ///      current key with `active = false`.
    /// @param slot Route slot (a named constant on the concrete contract).
    /// @param route Route to install after `ROUTE_DELAY`.
    function proposeRoute(bytes32 slot, Route calldata route) external onlyOwner {
        _validateRoute(slot, route.key);
        // Timestamps fit in uint64 for the foreseeable future, so the narrowing cast is lossless.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 eta = uint64(block.timestamp + ROUTE_DELAY);
        _pending[slot] = PendingRoute({route: route, eta: eta});
        emit RouteProposed(slot, route, eta);
    }

    /// @notice Install the pending route for `slot`. Anyone may call once the timelock has elapsed and until
    ///         `ROUTE_GRACE` after `eta`; after that the proposal is dead and must be re-proposed.
    /// @param slot Route slot with a pending proposal.
    function executeRoute(bytes32 slot) external {
        PendingRoute memory p = _pending[slot];
        if (p.eta == 0) revert NoPendingRoute(slot);
        // A 24h delay is unaffected by second-level timestamp drift.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < p.eta) revert TimelockNotReady(p.eta);
        // A 7-day grace window is likewise unaffected by second-level timestamp drift.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > p.eta + ROUTE_GRACE) revert ProposalExpired(p.eta);
        delete _pending[slot];
        _routes[slot] = p.route;
        emit RouteSet(slot, p.route);
    }

    /// @notice Withdraw the pending proposal for `slot`. Owner only.
    /// @param slot Route slot with a pending proposal.
    function cancelRoute(bytes32 slot) external onlyOwner {
        if (_pending[slot].eta == 0) revert NoPendingRoute(slot);
        delete _pending[slot];
        emit RouteCancelled(slot);
    }

    /// @notice Installed route for `slot`.
    /// @param slot Route slot.
    /// @return route Route (inactive with an empty key when never set).
    function routes(bytes32 slot) external view returns (Route memory route) {
        return _routes[slot];
    }

    /// @notice Pending proposal for `slot`.
    /// @param slot Route slot.
    /// @return proposal Proposal (eta 0 when none is pending).
    function pending(bytes32 slot) external view returns (PendingRoute memory proposal) {
        return _pending[slot];
    }

    // ------------------------------------------------------------------------------------------------------------
    // Swapping
    // ------------------------------------------------------------------------------------------------------------

    /// @inheritdoc IUnlockCallback
    /// @dev Performs the swap encoded in `rawData`, pays the input from this contract (native via
    ///      `settle{value}`, ERC20 via sync/transfer/settle) and takes the output to the recipient.
    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        CallbackData memory d = abi.decode(rawData, (CallbackData));

        // `_swapExactIn` bounded amountIn by MAX_SWAP_IN, so the cast is lossless and the negation cannot overflow.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 specified = -int256(d.amountIn);
        BalanceDelta delta = poolManager.swap(
            d.key,
            SwapParams({
                zeroForOne: d.zeroForOne,
                amountSpecified: specified,
                sqrtPriceLimitX96: d.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );

        (Currency cIn, Currency cOut, int128 dIn, int128 dOut) = d.zeroForOne
            ? (d.key.currency0, d.key.currency1, delta.amount0(), delta.amount1())
            : (d.key.currency1, d.key.currency0, delta.amount1(), delta.amount0());

        // Exact input: the pool must owe us something and must have consumed exactly what we specified.
        if (dIn != specified || dOut <= 0) revert SwapFailed();
        // dOut > 0 was just checked, so the cast cannot change the value.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 amountOut = uint256(int256(dOut));

        cIn.settle(poolManager, address(this), d.amountIn, false);
        cOut.take(poolManager, d.recipient, amountOut, false);
        return abi.encode(amountOut);
    }

    /// @dev Swap exactly `amountIn` of `tokenIn` for `tokenOut` through `r`, delivering the output to `recipient`.
    ///      The input is paid from this contract's own balance. Reverts if the route is inactive, the pair does
    ///      not match the route, the amount is zero, above `MAX_SWAP_IN`, or above `r.maxIn` (when set).
    /// @return amountOut Output delivered to `recipient`; never zero.
    function _swapExactIn(Route memory r, Currency tokenIn, Currency tokenOut, uint256 amountIn, address recipient)
        internal
        returns (uint256 amountOut)
    {
        if (!r.active) revert RouteMissing();
        if (amountIn == 0 || amountIn > MAX_SWAP_IN) revert InvalidAmount();
        if (r.maxIn != 0 && amountIn > r.maxIn) revert ExceedsMaxIn(amountIn, r.maxIn);

        bool zeroForOne;
        if (tokenIn == r.key.currency0 && tokenOut == r.key.currency1) {
            zeroForOne = true;
        } else if (tokenIn == r.key.currency1 && tokenOut == r.key.currency0) {
            zeroForOne = false;
        } else {
            revert RouteMismatch();
        }

        bytes memory result = poolManager.unlock(
            abi.encode(CallbackData({key: r.key, zeroForOne: zeroForOne, amountIn: amountIn, recipient: recipient}))
        );
        amountOut = abi.decode(result, (uint256));
    }

    /// @dev Reverts `InvalidRoute` unless `key` is a well-formed, hookless pool key with a static fee of at most
    ///      `MAX_ROUTE_FEE` connecting exactly the pair that `slot` is expected to route (in either orientation).
    ///      Dynamic-fee keys are rejected outright: they need a hook anyway.
    function _validateRoute(bytes32 slot, PoolKey calldata key) internal view {
        if (key.currency0 >= key.currency1) revert InvalidRoute();
        if (address(key.hooks) != address(0)) revert InvalidRoute();
        if (key.fee.isDynamicFee() || key.fee > MAX_ROUTE_FEE) revert InvalidRoute();
        if (key.tickSpacing < TickMath.MIN_TICK_SPACING || key.tickSpacing > TickMath.MAX_TICK_SPACING) {
            revert InvalidRoute();
        }
        (Currency tokenIn, Currency tokenOut) = _expectedPair(slot, key);
        bool matches = (key.currency0 == tokenIn && key.currency1 == tokenOut)
            || (key.currency0 == tokenOut && key.currency1 == tokenIn);
        if (!matches) revert InvalidRoute();
    }

    /// @dev The (tokenIn, tokenOut) pair that `slot` must connect. `key` is provided so concrete contracts can
    ///      resolve token-derived slots (a slot hash is not invertible). Must revert `UnknownSlot` for slots the
    ///      contract does not route through.
    function _expectedPair(bytes32 slot, PoolKey calldata key)
        internal
        view
        virtual
        returns (Currency tokenIn, Currency tokenOut);
}
