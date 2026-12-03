// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice The slice of the Pons launch factory this contract reads.
interface IPonsFactory {
    function hookOf(address token) external view returns (address);
    function feeEscrow() external view returns (address);
}

/// @notice The slice of the Pons meme hook this contract reads. `launches` returns a longer tuple; only its
///         leading four words are decoded here, so later fields can change without breaking this contract.
interface IPonsHook {
    function launches(bytes32 poolId)
        external
        view
        returns (bool registered, bool memecoinIsCurrency0, address memecoin, address quoteToken);
}

/// @notice The slice of the Pons fee escrow this contract uses. A claim pays out the caller's own balance.
interface IPonsEscrow {
    function balanceOfToken(address recipient, address token) external view returns (uint256);
    function claimToken(address token) external;
}

/// @title PonsBurner
/// @notice Creator-fee sink for a Pons launch. Set as the launch's creator fee recipient, it claims the fees
///         Pons credits to it, buys the launched token in the token's own Pons pool and sends what it buys to
///         the dead address. Anyone can call `execute`; the caller earns a small bounty.
/// @dev No owner and no admin function. The contract can only do three things with what it holds: pay the
///      caller bounty, swap the quote asset for the token in one fixed pool, and send the token to `DEAD`.
///      Each `execute` spends at most the amount that moves the pool price by `MAX_IMPACT_BPS`, or `minChunk`
///      if that is larger, and calls are `MIN_INTERVAL` apart. A buy that moves the price less than the
///      round-trip trading fee is not worth sandwiching.
///      Trust assumptions: Pons decides when fees are swept into the escrow, and the Pons protocol owner can
///      reassign any launch's fee recipient. Neither is controlled from here.
contract PonsBurner is IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using CurrencySettler for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @notice Burn destination. Tokens sent here cannot be moved again.
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// @notice Minimum time between two `execute` calls.
    uint256 public constant MIN_INTERVAL = 30 minutes;
    /// @notice Largest pool price move one `execute` aims for, in basis points.
    uint256 public constant MAX_IMPACT_BPS = 100;
    /// @notice Share of each spend paid to the caller of `execute`, in basis points.
    uint256 public constant BOUNTY_BPS = 50;
    uint256 internal constant BPS = 10_000;

    IPoolManager public immutable poolManager;
    IPonsFactory public immutable factory;
    /// @notice Fee escrow recorded at deployment. The factory's current escrow is also claimed from.
    address public immutable escrow;
    /// @notice Quote asset the fees arrive in and the buys are paid with.
    IERC20 public immutable quote;
    /// @notice The launched token that is bought and burned.
    IERC20 public immutable tix;
    /// @notice Spend floor per `execute` in raw quote units, used when the impact-based cap is smaller.
    uint256 public immutable minChunk;
    /// @notice True when the quote asset is the pool's currency0, so a buy is a zeroForOne swap.
    bool public immutable quoteIsCurrency0;

    Currency internal immutable CURRENCY0;
    Currency internal immutable CURRENCY1;
    uint24 internal immutable POOL_FEE;
    int24 internal immutable TICK_SPACING;
    IHooks internal immutable HOOKS;

    /// @notice Timestamp of the last successful `execute`.
    uint256 public lastExecution;
    /// @notice Total tokens sent to `DEAD` by this contract, in raw token units.
    uint256 public totalBurned;
    /// @notice Number of successful `execute` calls.
    uint256 public burnCount;

    /// @notice Tokens sent to the dead address by one `execute`.
    event Burn(uint256 amount);
    /// @notice One buyback. `quoteIn` excludes the bounty.
    event Buyback(address indexed caller, uint256 quoteIn, uint256 tixOut, uint256 bounty);
    /// @notice Quote asset pulled from a Pons fee escrow.
    event Claimed(address indexed fromEscrow, uint256 amount);

    error ZeroAddress();
    error InvalidPool();
    error NotPoolManager();
    error TooSoon(uint256 nextAllowed);
    error NothingToBuy();
    error SwapFailed();

    /// @param poolManager_ Uniswap v4 PoolManager.
    /// @param factory_ Pons launch factory the token was launched from.
    /// @param tix_ The launched token.
    /// @param quote_ The launch's quote asset.
    /// @param key The token's Pons pool key. It must be the pool the token's Pons hook has registered for this
    ///        token and quote asset, and it must be initialized.
    /// @param minChunk_ Spend floor per `execute` in raw quote units.
    constructor(
        IPoolManager poolManager_,
        IPonsFactory factory_,
        address tix_,
        address quote_,
        PoolKey memory key,
        uint256 minChunk_
    ) {
        if (address(poolManager_) == address(0) || address(factory_) == address(0)) {
            revert ZeroAddress();
        }
        if (tix_ == address(0) || quote_ == address(0)) revert ZeroAddress();

        bool quoteIs0 = _checkPool(poolManager_, factory_, tix_, quote_, key);
        address escrow_ = factory_.feeEscrow();
        if (escrow_ == address(0)) revert ZeroAddress();

        poolManager = poolManager_;
        factory = factory_;
        escrow = escrow_;
        quote = IERC20(quote_);
        tix = IERC20(tix_);
        minChunk = minChunk_;
        quoteIsCurrency0 = quoteIs0;
        CURRENCY0 = key.currency0;
        CURRENCY1 = key.currency1;
        POOL_FEE = key.fee;
        TICK_SPACING = key.tickSpacing;
        HOOKS = key.hooks;
    }

    /// @notice The fixed pool every buy goes through.
    function poolKey() public view returns (PoolKey memory) {
        return
            PoolKey({
                currency0: CURRENCY0, currency1: CURRENCY1, fee: POOL_FEE, tickSpacing: TICK_SPACING, hooks: HOOKS
            });
    }

    /// @notice Earliest timestamp at which `execute` can succeed again.
    function nextExecutionAt() external view returns (uint256) {
        return lastExecution + MIN_INTERVAL;
    }

    /// @notice Quote asset waiting to be spent: held here plus claimable from the Pons escrows.
    function pendingQuote() external view returns (uint256 total) {
        total = quote.balanceOf(address(this)) + _claimable(escrow, address(quote));
        address current = factory.feeEscrow();
        if (current != escrow && current != address(0)) total += _claimable(current, address(quote));
    }

    /// @notice The most quote asset one `execute` would spend right now, bounty included, given `balance` on hand.
    function spendCap(uint256 balance) public view returns (uint256 spend) {
        uint256 cap = _impactCap();
        if (cap < minChunk) cap = minChunk;
        spend = balance < cap ? balance : cap;
    }

    /// @notice Pull any credited fees from the Pons escrows into this contract. Callable by anyone.
    /// @return claimed Quote asset received.
    function claim() external nonReentrant returns (uint256 claimed) {
        claimed = _claimAll(address(quote));
    }

    /// @notice Claim fees, buy the token with a capped chunk of the quote asset held here, and burn what was
    ///         bought together with any of the token this contract holds. Callable by anyone once per
    ///         `MIN_INTERVAL`; pays the caller `BOUNTY_BPS` of the spend.
    /// @return burned Tokens sent to `DEAD` by this call.
    function execute() external nonReentrant returns (uint256 burned) {
        uint256 nextAllowed = lastExecution + MIN_INTERVAL;
        // A thirty-minute cadence is unaffected by second-level timestamp drift.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < nextAllowed) revert TooSoon(nextAllowed);

        _claimAll(address(quote));
        _claimAll(address(tix));

        uint256 spend = spendCap(quote.balanceOf(address(this)));
        if (spend == 0) revert NothingToBuy();
        uint256 bounty = spend * BOUNTY_BPS / BPS;
        uint256 swapIn = spend - bounty;
        if (swapIn == 0) revert NothingToBuy();

        lastExecution = block.timestamp;
        burnCount += 1;
        if (bounty != 0) quote.safeTransfer(msg.sender, bounty);

        uint256 bought = abi.decode(poolManager.unlock(abi.encode(swapIn)), (uint256));

        // Anything of the token sitting here (vest releases, donations) is burned in the same call.
        uint256 held = tix.balanceOf(address(this));
        if (held != 0) tix.safeTransfer(DEAD, held);

        burned = bought + held;
        totalBurned += burned;
        emit Burn(burned);
        emit Buyback(msg.sender, swapIn, bought, bounty);
    }

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        uint256 amountIn = abi.decode(rawData, (uint256));
        if (amountIn > uint256(type(int256).max)) revert SwapFailed();

        bool zeroForOne = quoteIsCurrency0;
        // Bounded just above, so the cast is lossless and the negation cannot overflow.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 specified = -int256(amountIn);
        BalanceDelta delta = poolManager.swap(
            poolKey(),
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: specified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );

        (Currency cIn, Currency cOut, int128 dIn, int128 dOut) = zeroForOne
            ? (CURRENCY0, CURRENCY1, delta.amount0(), delta.amount1())
            : (CURRENCY1, CURRENCY0, delta.amount1(), delta.amount0());

        // We must owe the quote asset, never more than we offered, and must be owed the token.
        if (dIn >= 0 || dOut <= 0 || int256(dIn) < specified) revert SwapFailed();
        // Signs were just checked, so both casts keep the value.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 owed = uint256(-int256(dIn));
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 amountOut = uint256(int256(dOut));

        cIn.settle(poolManager, address(this), owed, false);
        cOut.take(poolManager, DEAD, amountOut, false);
        return abi.encode(amountOut);
    }

    /// @dev Reverts `InvalidPool` unless `key` pairs the token with the quote asset, uses the token's own Pons
    ///      hook, is the pool that hook registered for this launch, and is initialized.
    /// @return quoteIs0 True when the quote asset is currency0.
    function _checkPool(IPoolManager pm, IPonsFactory factory_, address tix_, address quote_, PoolKey memory key)
        internal
        view
        returns (bool quoteIs0)
    {
        quoteIs0 = Currency.unwrap(key.currency0) == quote_ && Currency.unwrap(key.currency1) == tix_;
        bool quoteIs1 = Currency.unwrap(key.currency1) == quote_ && Currency.unwrap(key.currency0) == tix_;
        if (!quoteIs0 && !quoteIs1) revert InvalidPool();
        if (address(key.hooks) == address(0) || address(key.hooks) != factory_.hookOf(tix_)) revert InvalidPool();

        PoolId id = key.toId();
        (bool registered,, address memecoin, address quoteToken) =
            IPonsHook(address(key.hooks)).launches(PoolId.unwrap(id));
        if (!registered || memecoin != tix_ || quoteToken != quote_) revert InvalidPool();
        (uint160 sqrtPriceX96,,,) = pm.getSlot0(id);
        if (sqrtPriceX96 == 0) revert InvalidPool();
    }

    /// @dev Quote asset that moves the pool price by `MAX_IMPACT_BPS` in the buy direction at the current
    ///      in-range liquidity. Zero when the pool has no liquidity at the current tick.
    function _impactCap() internal view returns (uint256) {
        PoolId id = poolKey().toId();
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(id);
        uint128 liquidity = poolManager.getLiquidity(id);
        if (liquidity == 0 || sqrtPriceX96 == 0) return 0;

        // A price move of MAX_IMPACT_BPS is a sqrt-price move of about half that, hence the 2 * BPS denominator.
        if (quoteIsCurrency0) {
            uint256 target = uint256(sqrtPriceX96) * (2 * BPS - MAX_IMPACT_BPS) / (2 * BPS);
            if (target <= TickMath.MIN_SQRT_PRICE) return 0;
            // target < sqrtPriceX96 <= type(uint160).max, so the cast keeps the value.
            // forge-lint: disable-next-line(unsafe-typecast)
            return SqrtPriceMath.getAmount0Delta(uint160(target), sqrtPriceX96, liquidity, false);
        }
        uint256 up = uint256(sqrtPriceX96) * (2 * BPS + MAX_IMPACT_BPS) / (2 * BPS);
        if (up >= TickMath.MAX_SQRT_PRICE) return 0;
        // up < MAX_SQRT_PRICE < type(uint160).max, so the cast keeps the value.
        // forge-lint: disable-next-line(unsafe-typecast)
        return SqrtPriceMath.getAmount1Delta(sqrtPriceX96, uint160(up), liquidity, false);
    }

    /// @dev Claim `token` from the escrow recorded at deployment and from the factory's current escrow.
    function _claimAll(address token) internal returns (uint256 claimed) {
        claimed = _claimFrom(escrow, token);
        address current = factory.feeEscrow();
        if (current != escrow && current != address(0)) claimed += _claimFrom(current, token);
    }

    /// @dev Claim `token` from one escrow. A failing escrow call is ignored so it can never block a burn.
    function _claimFrom(address escrow_, address token) internal returns (uint256 claimed) {
        if (_claimable(escrow_, token) == 0) return 0;
        uint256 beforeBal = IERC20(token).balanceOf(address(this));
        try IPonsEscrow(escrow_).claimToken(token) {
            claimed = IERC20(token).balanceOf(address(this)) - beforeBal;
            if (claimed != 0 && token == address(quote)) emit Claimed(escrow_, claimed);
        } catch {
            claimed = 0;
        }
    }

    /// @dev Balance credited to this contract in `escrow_`; zero if the escrow call fails.
    function _claimable(address escrow_, address token) internal view returns (uint256) {
        try IPonsEscrow(escrow_).balanceOfToken(address(this), token) returns (uint256 bal) {
            return bal;
        } catch {
            return 0;
        }
    }
}
