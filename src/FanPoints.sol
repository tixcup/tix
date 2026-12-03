// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// @title FanPoints
/// @notice Loyalty meter for coin holders: one point per whole coin held for one hour (coin-hours), computed from
///         the wallet's real token balance. Whenever the wallet's balance is found below its last check-in (a sell
///         anywhere, a transfer out), the meter reads zero, and the next `sync` makes that reset permanent. Points
///         are not a token: they cannot be transferred and have no price. They only unlock early access to ticket
///         presales through `TicketHook`.
/// @dev No owner, no funds, no upgrade. The meter is a checkpoint per wallet: the balance the wallet held at the
///      last `sync` and the token-seconds accrued up to then. Accrual between syncs uses the CHECKPOINTED balance,
///      never the live one, so coins acquired after the last sync earn nothing until the next sync. That way the
///      meter never credits coins the wallet did not hold for the whole interval.
///      Limits, stated plainly: the token is a plain ERC20 and this contract cannot see transfers, so a decrease
///      that is fully restored before anyone reads or syncs the wallet goes unnoticed, and the same coins moved
///      between wallets that each checked in while holding them accrue in every one of them. The hook's presale
///      gate is an eligibility check, not a per-wallet allowance, so neither limit lets a wallet buy more than any
///      single eligible wallet could. Treat the meter as a loyalty signal, not as proof of continuous holding.
contract FanPoints {
    /// @notice Per-wallet accrual checkpoint.
    struct Checkpoint {
        /// @notice Token balance recorded at the last sync (raw units).
        uint128 balance;
        /// @notice Timestamp of the last sync.
        uint64 updatedAt;
        /// @notice Raw token-seconds (balance x seconds) accrued up to `updatedAt`.
        uint256 accrued;
    }

    /// @notice One point in raw token-seconds: one whole coin (10 ** decimals) held for one hour.
    uint256 public immutable POINT;

    /// @notice Token whose balances drive the meter.
    IERC20 public immutable token;

    /// @dev Checkpoint per wallet.
    mapping(address => Checkpoint) internal _cp;

    /// @notice Emitted on every sync.
    /// @param user Wallet synced.
    /// @param balance Token balance recorded in the new checkpoint.
    /// @param points Whole points accrued up to this sync.
    event Synced(address indexed user, uint256 balance, uint256 points);

    /// @notice Emitted when a sync finds the balance below its checkpoint and resets the meter.
    /// @param user Wallet reset.
    /// @param fromBalance Balance recorded at the previous checkpoint.
    /// @param toBalance Balance found now.
    event Reset(address indexed user, uint256 fromBalance, uint256 toBalance);

    /// @notice Token address was zero.
    error ZeroAddress();

    /// @notice Wallet balance does not fit the uint128 checkpoint field.
    error BalanceTooLarge();

    /// @param token_ Token whose balances drive the meter.
    constructor(IERC20 token_) {
        if (address(token_) == address(0)) revert ZeroAddress();
        token = token_;
        POINT = 10 ** IERC20Metadata(address(token_)).decimals() * 3600;
    }

    /// @notice Stored checkpoint for a wallet.
    /// @param user Wallet to inspect.
    /// @return Checkpoint as last written by `sync` (all zero before the first sync).
    function checkpointOf(address user) external view returns (Checkpoint memory) {
        return _cp[user];
    }

    /// @notice Raw token-seconds the wallet has accrued, as of now.
    /// @dev Zero whenever the live balance is below the checkpointed one: a decrease resets the meter before any
    ///      sync records it. Otherwise the checkpointed accrual plus the checkpointed balance times the seconds
    ///      elapsed since the checkpoint.
    /// @param user Wallet to inspect.
    /// @return Raw accrual in token-seconds (divide by `POINT` for whole points).
    function rawOf(address user) public view returns (uint256) {
        uint256 bal = token.balanceOf(user);
        Checkpoint storage cp = _cp[user];
        if (bal < cp.balance) return 0;
        return cp.accrued + uint256(cp.balance) * _elapsed(cp.updatedAt);
    }

    /// @notice Whole points the wallet holds right now (coin-hours, floored).
    /// @param user Wallet to inspect.
    /// @return Points.
    function pointsOf(address user) external view returns (uint256) {
        return rawOf(user) / POINT;
    }

    /// @notice Sync the caller's checkpoint to the current balance and time.
    function sync() external {
        sync(msg.sender);
    }

    /// @notice Sync `user`'s checkpoint to the current balance and time. Anyone may sync anyone.
    /// @dev A third-party sync applies the rule as it stands at that moment: if the balance is below the
    ///      checkpoint, the meter already reads zero (see `rawOf`) and the reset becomes permanent, so a holder who
    ///      dipped below their check-in and meant to restore it quietly can be pinned to the reset by anyone; if the
    ///      balance is not below, the elapsed accrual is credited and the checkpointed balance is raised to the
    ///      live one, which can only increase future accrual. Nothing a stranger does can give or take points
    ///      beyond what the holder's own balance history already implies.
    /// @param user Wallet to sync.
    function sync(address user) public {
        uint256 bal = token.balanceOf(user);
        Checkpoint storage cp = _cp[user];
        uint256 accrued;
        if (bal < cp.balance) {
            emit Reset(user, cp.balance, bal);
            accrued = 0;
        } else {
            accrued = cp.accrued + uint256(cp.balance) * _elapsed(cp.updatedAt);
        }
        if (bal > type(uint128).max) revert BalanceTooLarge();
        // `bal` was just bounded by uint128 max; timestamps fit in uint64 for the foreseeable future.
        // forge-lint: disable-start(unsafe-typecast)
        cp.balance = uint128(bal);
        cp.updatedAt = uint64(block.timestamp);
        // forge-lint: disable-end(unsafe-typecast)
        cp.accrued = accrued;
        emit Synced(user, bal, accrued / POINT);
    }

    /// @dev Seconds since `since`. Points are counted in hours, so second-level timestamp drift is immaterial.
    function _elapsed(uint64 since) internal view returns (uint256) {
        // forge-lint: disable-next-line(block-timestamp)
        return block.timestamp - since;
    }
}
