// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {V4Swapper} from "./V4Swapper.sol";

/// @title BuybackBurner
/// @notice Holds the 50% quote leg from the Splitter and market-buys $TIX on Uniswap v4, delivering it straight to
///         the dead address. Anyone may call `execute` at most once every six hours for a 0.5% bounty; each call
///         spends 20% of the current balance (floored at `minChunk`) so buys are spread over time.
/// @dev Trust properties: quote, TIX and `minChunk` are immutable; the milestone table is fixed at deployment.
///      There is no withdraw, rescue, sweep, pause, upgrade or delegatecall. The owner surface is
///      `proposeRoute` / `cancelRoute` (24h timelock, `executeRoute` is permissionless), `triggerMilestone` and
///      `Ownable2Step`.
///      Milestone trust assumption: this contract cannot verify holder counts. The owner attests that a milestone
///      was reached; the only thing that power can do is burn funds already held by this contract sooner than the
///      six-hour cadence would. Nothing is pulled from anywhere, there is no bounty, and each milestone fires once.
///      Milestone amounts must fit the route's `maxIn` (when set) or the trigger reverts `ExceedsMaxIn`.
///      $TIX is a plain ERC20 minted by Pons; decimals are never assumed.
contract BuybackBurner is V4Swapper, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice One entry of the published milestone table.
    /// @param holderCount Attested holder count that unlocks the burn.
    /// @param amountQuote Quote to spend when triggered.
    /// @param done True once triggered.
    struct Milestone {
        uint256 holderCount;
        uint256 amountQuote;
        bool done;
    }

    /// @notice Where bought TIX is delivered.
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @notice Minimum time between `execute` calls.
    uint256 public constant MIN_INTERVAL = 6 hours;

    /// @notice Basis-point denominator.
    uint256 public constant BPS = 10_000;

    /// @notice Caller bounty on the amount spent, paid in quote.
    uint256 public constant BOUNTY_BPS = 50;

    /// @notice Share of the current quote balance spent per `execute`.
    uint256 public constant CHUNK_BPS = 2000;

    /// @notice Route slot for quote -> TIX.
    bytes32 public constant ROUTE_QUOTE_TO_TIX = keccak256("quote->tix");

    /// @notice Quote stablecoin spent on buybacks.
    Currency public immutable quote;

    /// @notice Token bought and burned.
    Currency public immutable tix;

    /// @notice Floor on the per-`execute` spend (raw quote units), capped at the balance.
    uint256 public immutable minChunk;

    /// @notice Timestamp of the last `execute`.
    uint256 public lastExecution;

    /// @notice Total TIX delivered to `DEAD` by this contract.
    uint256 public totalBurned;

    /// @dev Milestone table, fixed in the constructor.
    Milestone[] private _milestones;

    /// @notice TIX burned (delivered to `DEAD`).
    /// @param amount TIX delivered to DEAD.
    event Burn(uint256 amount);

    /// @notice A permissionless buyback.
    /// @param caller Bounty recipient.
    /// @param quoteIn Quote swapped.
    /// @param tixOut TIX burned.
    /// @param bounty Quote paid to `caller`.
    event Buyback(address indexed caller, uint256 quoteIn, uint256 tixOut, uint256 bounty);

    /// @notice An owner-attested milestone burn.
    /// @param index Milestone index.
    /// @param holderCount Attested holder count.
    /// @param amountQuote Quote swapped.
    /// @param tixOut TIX burned.
    event MilestoneBurn(uint256 indexed index, uint256 holderCount, uint256 amountQuote, uint256 tixOut);

    /// @notice `execute` was called before `nextAllowed`.
    error TooSoon(uint256 nextAllowed);

    /// @notice Nothing to spend: the balance is zero or both the 20% chunk and the minChunk floor round to zero.
    error NothingToBuy();

    /// @notice Milestone already triggered.
    error MilestoneDone();

    /// @notice Quote balance is below the milestone amount.
    error InsufficientFunds(uint256 balance, uint256 required);

    /// @notice Milestone index out of range, or a zero amount in the constructor table.
    error InvalidMilestone();

    /// @param pm Uniswap v4 PoolManager.
    /// @param quote_ Quote stablecoin.
    /// @param tix_ TIX token.
    /// @param minChunk_ Per-`execute` spend floor in raw quote units.
    /// @param initialOwner Route administrator and milestone attester.
    /// @param table Milestone table; `done` flags are ignored and every amount must be nonzero.
    constructor(
        IPoolManager pm,
        address quote_,
        address tix_,
        uint256 minChunk_,
        address initialOwner,
        Milestone[] memory table
    ) V4Swapper(pm, initialOwner) {
        if (quote_ == address(0) || tix_ == address(0)) revert ZeroAddress();
        quote = Currency.wrap(quote_);
        tix = Currency.wrap(tix_);
        minChunk = minChunk_;
        for (uint256 i = 0; i < table.length; ++i) {
            if (table[i].amountQuote == 0) revert InvalidMilestone();
            _milestones.push(
                Milestone({holderCount: table[i].holderCount, amountQuote: table[i].amountQuote, done: false})
            );
        }
    }

    /// @notice Buy TIX with a chunk of the quote balance and burn it. Anyone may call once per `MIN_INTERVAL`.
    /// @dev spend = max(balance * 20%, min(balance, minChunk)), capped at the route's `maxIn` when set. The caller
    ///      receives 0.5% of `spend` in quote; the rest is swapped with TIX taken directly to `DEAD`.
    function execute() external nonReentrant {
        uint256 nextAllowed = lastExecution + MIN_INTERVAL;
        // A six-hour cadence is unaffected by second-level timestamp drift.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < nextAllowed) revert TooSoon(nextAllowed);

        uint256 bal = quote.balanceOfSelf();
        uint256 spend = bal * CHUNK_BPS / BPS;
        uint256 floorAmount = bal < minChunk ? bal : minChunk;
        if (spend < floorAmount) spend = floorAmount;
        if (spend == 0) revert NothingToBuy();

        Route memory route = _routes[ROUTE_QUOTE_TO_TIX];
        if (!route.active) revert RouteMissing();
        if (route.maxIn != 0 && spend > route.maxIn) spend = route.maxIn;

        uint256 bounty = spend * BOUNTY_BPS / BPS;
        uint256 swapIn = spend - bounty;
        lastExecution = block.timestamp;
        if (bounty != 0) IERC20(Currency.unwrap(quote)).safeTransfer(msg.sender, bounty);

        uint256 out = _swapExactIn(route, quote, tix, swapIn, DEAD);
        totalBurned += out;
        emit Burn(out);
        emit Buyback(msg.sender, swapIn, out, bounty);
    }

    /// @notice Burn milestone `index` from funds already held here. Owner only; ignores `MIN_INTERVAL`; no bounty.
    /// @dev The owner attests the holder count was reached; the contract cannot verify it. See contract notes.
    /// @param index Milestone index.
    function triggerMilestone(uint256 index) external onlyOwner nonReentrant {
        if (index >= _milestones.length) revert InvalidMilestone();
        Milestone storage m = _milestones[index];
        if (m.done) revert MilestoneDone();
        uint256 bal = quote.balanceOfSelf();
        if (bal < m.amountQuote) revert InsufficientFunds(bal, m.amountQuote);
        Route memory route = _routes[ROUTE_QUOTE_TO_TIX];
        if (!route.active) revert RouteMissing();

        m.done = true;
        uint256 out = _swapExactIn(route, quote, tix, m.amountQuote, DEAD);
        totalBurned += out;
        emit Burn(out);
        emit MilestoneBurn(index, m.holderCount, m.amountQuote, out);
    }

    /// @notice Earliest timestamp at which `execute` may run.
    /// @return at `lastExecution + MIN_INTERVAL`.
    function nextExecutionAt() external view returns (uint256 at) {
        return lastExecution + MIN_INTERVAL;
    }

    /// @notice Number of milestones in the table.
    /// @return count Table length.
    function milestoneCount() external view returns (uint256 count) {
        return _milestones.length;
    }

    /// @notice Milestone `index`.
    /// @param index Milestone index.
    /// @return milestone Table entry.
    function milestones(uint256 index) external view returns (Milestone memory milestone) {
        if (index >= _milestones.length) revert InvalidMilestone();
        return _milestones[index];
    }

    /// @inheritdoc V4Swapper
    /// @dev Only `ROUTE_QUOTE_TO_TIX` is routed.
    function _expectedPair(bytes32 slot, PoolKey calldata)
        internal
        view
        override
        returns (Currency tokenIn, Currency tokenOut)
    {
        if (slot != ROUTE_QUOTE_TO_TIX) revert UnknownSlot(slot);
        return (quote, tix);
    }
}
