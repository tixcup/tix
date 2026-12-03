// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {V4Swapper} from "./V4Swapper.sol";

/// @title Splitter
/// @notice Receives creator fees in any asset (native ETH, the quote stablecoin, the dividend asset, or any other
///         token with a route), converts them to the quote asset through Uniswap v4 and forwards them under a fixed
///         on-chain split: 50% BuybackBurner / 40% DividendVault / 10% Jackpot. Anyone may call `distribute`; the
///         caller earns a 0.5% bounty in the distributed asset so the pipeline runs without an operator.
/// @dev Trust properties: the split percentages and the recipients (burner, vault, jackpot, caller bounty) are
///      constants and immutables. The owner can only choose, after a 24h delay, which hookless pool a conversion
///      trades through (`proposeRoute` / `cancelRoute`; `executeRoute` is permissionless) plus `Ownable2Step`.
///      There is no withdraw, rescue, sweep, pause, upgrade or delegatecall.
///      Cap rule: when the input token's route has `maxIn != 0`, `processed = min(balance, maxIn)`, and each token
///      may be distributed at most once per `MIN_INTERVAL`, so at most `maxIn` of a token converts per 6 hours.
///      That rate, not the per-call cap alone, is what bounds a sandwich attacker. The bounty is 0.5% of
///      `processed`, so the swap input is always strictly below `maxIn`. Whatever is not processed stays in the
///      contract for a later call.
///      Tokens whose transfer does not deliver the exact amount (fee-on-transfer) cannot be converted and stay in
///      the contract by design.
///      Dividend leg: incoming dividend-asset fees pay the 40% leg in kind. For every other input the 40% leg is
///      swapped quote -> dividend asset when `ROUTE_QUOTE_TO_DIVIDEND` is active and the leg fits its `maxIn`;
///      otherwise the vault receives quote, which it treats as pending conversion. The vault accepts both assets.
///      When `ROUTE_QUOTE_TO_DIVIDEND` is active and its pool cannot fill the leg, `distribute` reverts until the
///      owner re-proposes the route inactive. When the dividend asset falls back to the quote asset the in-kind
///      path is unreachable and the vault always receives quote.
contract Splitter is V4Swapper, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @dev Per-call accounting carried through the internal steps and emitted at the end.
    struct Result {
        uint256 processed;
        uint256 bounty;
        uint256 quoteOut;
        uint256 burnAmount;
        uint256 dividendAmount;
        address dividendAssetUsed;
        uint256 jackpotAmount;
    }

    /// @notice Basis-point denominator.
    uint256 public constant BPS = 10_000;

    /// @notice Share of quote sent to the BuybackBurner.
    uint256 public constant BURN_BPS = 5000;

    /// @notice Share of quote (or in-kind dividend asset) sent to the DividendVault.
    uint256 public constant DIVIDEND_BPS = 4000;

    /// @notice Share of quote sent to the Jackpot.
    uint256 public constant JACKPOT_BPS = 1000;

    /// @notice Caller bounty, taken from the gross amount processed, paid in the distributed asset.
    uint256 public constant BOUNTY_BPS = 50;

    /// @notice Minimum time between two `distribute` calls for the same token.
    uint256 public constant MIN_INTERVAL = 6 hours;

    /// @notice Route slot for native ETH -> quote.
    bytes32 public constant ROUTE_NATIVE_TO_QUOTE = keccak256("native->quote");

    /// @notice Route slot for dividend asset -> quote (incoming dividend-asset fees).
    bytes32 public constant ROUTE_DIVIDEND_TO_QUOTE = keccak256("dividend->quote");

    /// @notice Route slot for quote -> dividend asset (the 40% leg).
    bytes32 public constant ROUTE_QUOTE_TO_DIVIDEND = keccak256("quote->dividend");

    /// @notice Quote stablecoin (USDG) every leg is denominated in.
    Currency public immutable quote;

    /// @notice Dividend asset (tokenized HOOD), or `quote` when falling back.
    Currency public immutable dividendAsset;

    /// @notice Receives the 50% leg in quote.
    address public immutable buybackBurner;

    /// @notice Receives the 40% leg in dividend asset or quote.
    address public immutable dividendVault;

    /// @notice Receives the 10% leg in quote.
    address public immutable jackpot;

    /// @notice Timestamp of the last `distribute(token)`; address(0) = native ETH.
    mapping(address token => uint256) public lastDistribution;

    /// @notice One completed distribution.
    /// @param token Asset distributed (address(0) = native ETH).
    /// @param processed Gross amount handled in this call (balance, or the route's `maxIn` cap).
    /// @param bounty Paid to `caller` in `token`.
    /// @param quoteOut Quote available after conversion (for in-kind dividend input: quote from the 60% swap).
    /// @param burnAmount Quote sent to the BuybackBurner.
    /// @param dividendAmount Amount sent to the DividendVault, denominated in `dividendAssetUsed`.
    /// @param dividendAssetUsed Asset the vault received (dividend asset or quote).
    /// @param jackpotAmount Quote sent to the Jackpot (absorbs rounding dust).
    /// @param caller Bounty recipient.
    event Distributed(
        address indexed token,
        uint256 processed,
        uint256 bounty,
        uint256 quoteOut,
        uint256 burnAmount,
        uint256 dividendAmount,
        address dividendAssetUsed,
        uint256 jackpotAmount,
        address indexed caller
    );

    /// @notice The contract holds none of the requested token.
    error NothingToDistribute();

    /// @notice `distribute(token)` was called before `nextAllowed`.
    error TooSoon(address token, uint256 nextAllowed);

    /// @param pm Uniswap v4 PoolManager.
    /// @param quote_ Quote stablecoin.
    /// @param dividendAsset_ Dividend asset; may equal `quote_`.
    /// @param buybackBurner_ 50% destination.
    /// @param dividendVault_ 40% destination.
    /// @param jackpot_ 10% destination.
    /// @param initialOwner Route administrator.
    constructor(
        IPoolManager pm,
        address quote_,
        address dividendAsset_,
        address buybackBurner_,
        address dividendVault_,
        address jackpot_,
        address initialOwner
    ) V4Swapper(pm, initialOwner) {
        if (
            quote_ == address(0) || dividendAsset_ == address(0) || buybackBurner_ == address(0)
                || dividendVault_ == address(0) || jackpot_ == address(0)
        ) revert ZeroAddress();
        quote = Currency.wrap(quote_);
        dividendAsset = Currency.wrap(dividendAsset_);
        buybackBurner = buybackBurner_;
        dividendVault = dividendVault_;
        jackpot = jackpot_;
    }

    /// @notice Accepts native ETH fees.
    receive() external payable {}

    /// @notice Convert and forward this contract's balance of `token` under the fixed split. Anyone may call, at
    ///         most once per `MIN_INTERVAL` per token.
    /// @param token Asset to distribute; address(0) = native ETH.
    function distribute(address token) external nonReentrant {
        uint256 nextAllowed = lastDistribution[token] + MIN_INTERVAL;
        // A six-hour cadence is unaffected by second-level timestamp drift.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < nextAllowed) revert TooSoon(token, nextAllowed);
        lastDistribution[token] = block.timestamp;

        Currency cur = Currency.wrap(token);
        Result memory r;
        r.processed = cur.balanceOfSelf();
        if (r.processed == 0) revert NothingToDistribute();

        if (cur == quote) {
            _takeBounty(cur, r);
            r.quoteOut = r.processed - r.bounty;
            _splitQuote(r);
        } else {
            Route memory route = _routes[routeSlot(token)];
            if (!route.active) revert RouteMissing();
            if (route.maxIn != 0 && r.processed > route.maxIn) r.processed = route.maxIn;
            _takeBounty(cur, r);
            uint256 remaining = r.processed - r.bounty;

            if (cur == dividendAsset) {
                // 40% in kind, the other 60% swapped to quote and split burn:jackpot = 5:1.
                r.dividendAmount = remaining * DIVIDEND_BPS / BPS;
                r.dividendAssetUsed = token;
                _pay(cur, dividendVault, r.dividendAmount);
                r.quoteOut = _swapExactIn(route, cur, quote, remaining - r.dividendAmount, address(this));
                r.burnAmount = r.quoteOut * BURN_BPS / (BURN_BPS + JACKPOT_BPS);
                r.jackpotAmount = r.quoteOut - r.burnAmount;
                _pay(quote, buybackBurner, r.burnAmount);
                _pay(quote, jackpot, r.jackpotAmount);
            } else {
                r.quoteOut = _swapExactIn(route, cur, quote, remaining, address(this));
                _splitQuote(r);
            }
        }
        _emitDistributed(token, r);
    }

    /// @notice Balance of `token` waiting to be distributed.
    /// @param token Asset; address(0) = native ETH.
    /// @return amount Raw balance held by this contract.
    function pendingBalance(address token) external view returns (uint256 amount) {
        return Currency.wrap(token).balanceOfSelf();
    }

    /// @notice Earliest timestamp at which `distribute(token)` may run.
    /// @param token Asset; address(0) = native ETH.
    /// @return at `lastDistribution[token] + MIN_INTERVAL`.
    function nextDistributionAt(address token) external view returns (uint256 at) {
        return lastDistribution[token] + MIN_INTERVAL;
    }

    /// @notice Route slot `distribute(token)` swaps through.
    /// @param token Input asset; address(0) = native ETH. Meaningless for the quote asset (never swapped).
    /// @return slot Named slot for native and dividend asset, `tokenRouteSlot(token)` otherwise.
    function routeSlot(address token) public view returns (bytes32 slot) {
        if (token == address(0)) return ROUTE_NATIVE_TO_QUOTE;
        if (token == Currency.unwrap(dividendAsset) && token != Currency.unwrap(quote)) return ROUTE_DIVIDEND_TO_QUOTE;
        return tokenRouteSlot(token);
    }

    /// @notice Route slot for an arbitrary input token -> quote.
    /// @param token Input ERC20.
    /// @return slot keccak256(abi.encode("token->quote", token)).
    function tokenRouteSlot(address token) public pure returns (bytes32 slot) {
        return keccak256(abi.encode("token->quote", token));
    }

    /// @dev Pay the caller bounty in the distributed asset and record it.
    function _takeBounty(Currency cur, Result memory r) internal {
        r.bounty = r.processed * BOUNTY_BPS / BPS;
        _pay(cur, msg.sender, r.bounty);
    }

    /// @dev Split `r.quoteOut` 50/40/10. The 40% leg is swapped to the dividend asset when a route allows it,
    ///      otherwise paid in quote. Jackpot takes the rounding dust.
    function _splitQuote(Result memory r) internal {
        uint256 q = r.quoteOut;
        r.burnAmount = q * BURN_BPS / BPS;
        uint256 dividend = q * DIVIDEND_BPS / BPS;
        r.jackpotAmount = q - r.burnAmount - dividend;
        _pay(quote, buybackBurner, r.burnAmount);

        Route memory dr = _routes[ROUTE_QUOTE_TO_DIVIDEND];
        bool convert = dividend != 0 && Currency.unwrap(dividendAsset) != Currency.unwrap(quote) && dr.active
            && (dr.maxIn == 0 || dividend <= dr.maxIn);
        if (convert) {
            r.dividendAmount = _swapExactIn(dr, quote, dividendAsset, dividend, dividendVault);
            r.dividendAssetUsed = Currency.unwrap(dividendAsset);
        } else {
            _pay(quote, dividendVault, dividend);
            r.dividendAmount = dividend;
            r.dividendAssetUsed = Currency.unwrap(quote);
        }
        _pay(quote, jackpot, r.jackpotAmount);
    }

    /// @dev Transfer `amount` of `cur` (native or ERC20) to `to`; no-op for zero.
    function _pay(Currency cur, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (cur.isAddressZero()) {
            CurrencyLibrary.transfer(cur, to, amount);
        } else {
            IERC20(Currency.unwrap(cur)).safeTransfer(to, amount);
        }
    }

    /// @dev Emit from a shallow frame; the event has nine arguments.
    function _emitDistributed(address token, Result memory r) internal {
        emit Distributed(
            token,
            r.processed,
            r.bounty,
            r.quoteOut,
            r.burnAmount,
            r.dividendAmount,
            r.dividendAssetUsed,
            r.jackpotAmount,
            msg.sender
        );
    }

    /// @inheritdoc V4Swapper
    /// @dev Named slots map to fixed pairs. Any other slot must equal `tokenRouteSlot(t)` where `t` is the
    ///      non-quote side of `key` and is neither native nor the dividend asset (those have named slots).
    function _expectedPair(bytes32 slot, PoolKey calldata key)
        internal
        view
        override
        returns (Currency tokenIn, Currency tokenOut)
    {
        if (slot == ROUTE_NATIVE_TO_QUOTE) return (CurrencyLibrary.ADDRESS_ZERO, quote);
        if (slot == ROUTE_DIVIDEND_TO_QUOTE) return (dividendAsset, quote);
        if (slot == ROUTE_QUOTE_TO_DIVIDEND) return (quote, dividendAsset);

        Currency token = key.currency0 == quote ? key.currency1 : key.currency0;
        if (token.isAddressZero() || token == dividendAsset || slot != tokenRouteSlot(Currency.unwrap(token))) {
            revert UnknownSlot(slot);
        }
        return (token, quote);
    }
}
