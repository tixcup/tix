// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";

/// @title OrganizerLP
/// @notice Minimal liquidity router owned by one organizer. Positions are keyed to this contract inside the
///         PoolManager, and only `owner` can add or remove them, so nobody else can pull the organizer's
///         ticket liquidity (the v4-core test routers let anyone withdraw any position they hold).
/// @dev ERC20 pools only (no native ETH). Tokens are pulled from `owner` on add (owner must approve this
///      contract) and paid straight to `owner` on remove, including accrued fees. No admin, no upgrade.
contract OrganizerLP is IUnlockCallback {
    using CurrencySettler for Currency;

    /// @notice Uniswap v4 PoolManager.
    IPoolManager public immutable manager;

    /// @notice The only address allowed to modify liquidity through this router.
    address public immutable owner;

    /// @notice Caller is not `owner`.
    error NotOwner();

    /// @notice Callback caller is not the PoolManager.
    error NotManager();

    /// @notice Owner address was zero.
    error ZeroOwner();

    struct CallbackData {
        PoolKey key;
        ModifyLiquidityParams params;
    }

    /// @param _manager Uniswap v4 PoolManager.
    /// @param _owner Organizer that owns every position opened through this router.
    constructor(IPoolManager _manager, address _owner) {
        if (_owner == address(0)) revert ZeroOwner();
        manager = _manager;
        owner = _owner;
    }

    /// @notice Add (positive liquidityDelta) or remove (negative) liquidity. Owner only.
    /// @param key Pool to modify.
    /// @param params Tick range, liquidity delta and salt.
    /// @return delta Net token movement from the owner's point of view (negative = paid, positive = received).
    function modifyLiquidity(PoolKey calldata key, ModifyLiquidityParams calldata params)
        external
        returns (BalanceDelta delta)
    {
        if (msg.sender != owner) revert NotOwner();
        delta = abi.decode(manager.unlock(abi.encode(CallbackData(key, params))), (BalanceDelta));
    }

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        if (msg.sender != address(manager)) revert NotManager();
        CallbackData memory data = abi.decode(rawData, (CallbackData));

        (BalanceDelta delta,) = manager.modifyLiquidity(data.key, data.params, "");

        int128 d0 = delta.amount0();
        int128 d1 = delta.amount1();
        if (d0 < 0) data.key.currency0.settle(manager, owner, _mag(d0), false);
        if (d1 < 0) data.key.currency1.settle(manager, owner, _mag(d1), false);
        if (d0 > 0) data.key.currency0.take(manager, owner, _mag(d0), false);
        if (d1 > 0) data.key.currency1.take(manager, owner, _mag(d1), false);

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
