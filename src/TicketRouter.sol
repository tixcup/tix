// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";

/// @title TicketRouter
/// @notice Official swap router for ticket pools. It reports the real caller to the hook: the hookData it passes
///         is always `abi.encode(msg.sender)`, so `TicketHook` can trust the buyer's identity during a presale.
///         Anyone may use it for any ERC20 pool; it is only "official" in the sense that the hook trusts it.
/// @dev No owner, no state, no balances: input is pulled straight from the caller into the PoolManager (the
///      caller must approve this contract) and output is paid straight to the caller. ERC20 pools only.
contract TicketRouter is IUnlockCallback {
    using CurrencySettler for Currency;
    using BalanceDeltaLibrary for BalanceDelta;

    /// @dev Data passed through `manager.unlock` to `unlockCallback`.
    struct CallbackData {
        /// @notice Real caller: pays the input, receives the output, and is named in hookData.
        address sender;
        /// @notice Pool to swap through.
        PoolKey key;
        /// @notice Swap parameters as given by the caller.
        SwapParams params;
        /// @notice Minimum output (exact input) or maximum input (exact output).
        uint256 limit;
    }

    /// @notice Uniswap v4 PoolManager.
    IPoolManager public immutable manager;

    /// @notice Callback caller is not the PoolManager.
    error NotPoolManager();

    /// @notice `amountSpecified` was zero.
    error InvalidAmount();

    /// @notice One of the pool's currencies is native ETH.
    error NativeNotSupported();

    /// @notice The swap crossed the caller's limit.
    /// @param actual Output delivered (exact input) or input required (exact output).
    /// @param limit Caller's minimum output (exact input) or maximum input (exact output).
    error SlippageExceeded(uint256 actual, uint256 limit);

    /// @param manager_ Uniswap v4 PoolManager.
    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    /// @notice Swap through `key` on behalf of the caller.
    /// @dev `amountSpecified < 0` is exact input and `limit` is the minimum output; `amountSpecified > 0` is exact
    ///      output and `limit` is the maximum input. The hook receives `abi.encode(msg.sender)` as hookData. As in
    ///      any Uniswap swap, a `sqrtPriceLimitX96` that is reached before the specified amount is filled ends the
    ///      swap early: the caller receives (or pays) less than specified, and `limit` is still enforced on the
    ///      other side. Pass the extreme price limit to require a full fill.
    /// @param key Pool to swap through (ERC20 currencies only).
    /// @param zeroForOne Swap direction.
    /// @param amountSpecified Negative for exact input, positive for exact output; never zero.
    /// @param sqrtPriceLimitX96 Price at which the swap stops.
    /// @param limit Minimum output (exact input) or maximum input (exact output), in raw token units.
    /// @return delta Net token movement from the caller's point of view (negative = paid, positive = received).
    function swap(
        PoolKey calldata key,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        uint256 limit
    ) external returns (BalanceDelta delta) {
        if (amountSpecified == 0) revert InvalidAmount();
        if (key.currency0.isAddressZero() || key.currency1.isAddressZero()) revert NativeNotSupported();
        delta = abi.decode(
            manager.unlock(
                abi.encode(
                    CallbackData({
                        sender: msg.sender,
                        key: key,
                        params: SwapParams({
                            zeroForOne: zeroForOne,
                            amountSpecified: amountSpecified,
                            sqrtPriceLimitX96: sqrtPriceLimitX96
                        }),
                        limit: limit
                    })
                )
            ),
            (BalanceDelta)
        );
    }

    /// @inheritdoc IUnlockCallback
    /// @dev Swaps with hookData set to the real caller, checks the limit, pulls the negative side from the caller
    ///      and pays the positive side to the caller.
    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(manager)) revert NotPoolManager();
        CallbackData memory data = abi.decode(rawData, (CallbackData));

        BalanceDelta delta = manager.swap(data.key, data.params, abi.encode(data.sender));
        int128 d0 = delta.amount0();
        int128 d1 = delta.amount1();

        // The unspecified side carries the slippage: output on exact input, input on exact output.
        (int128 dIn, int128 dOut) = data.params.zeroForOne ? (d0, d1) : (d1, d0);
        if (data.params.amountSpecified < 0) {
            uint256 amountOut = dOut > 0 ? _mag(dOut) : 0;
            if (amountOut < data.limit) revert SlippageExceeded(amountOut, data.limit);
        } else {
            uint256 amountIn = dIn < 0 ? _mag(dIn) : 0;
            if (amountIn > data.limit) revert SlippageExceeded(amountIn, data.limit);
        }

        if (d0 < 0) data.key.currency0.settle(manager, data.sender, _mag(d0), false);
        if (d1 < 0) data.key.currency1.settle(manager, data.sender, _mag(d1), false);
        if (d0 > 0) data.key.currency0.take(manager, data.sender, _mag(d0), false);
        if (d1 > 0) data.key.currency1.take(manager, data.sender, _mag(d1), false);

        return abi.encode(delta);
    }

    /// @dev Magnitude of a signed delta as uint256. Widening to int256 first makes the negation and the final
    ///      cast lossless for every int128 value, including type(int128).min.
    function _mag(int128 x) internal pure returns (uint256) {
        int256 w = int256(x);
        // Non-negative by construction on both branches, so the cast cannot change the value.
        // forge-lint: disable-next-line(unsafe-typecast)
        return w < 0 ? uint256(-w) : uint256(w);
    }
}
