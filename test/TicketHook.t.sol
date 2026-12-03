// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IERC20Errors, IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TicketHook} from "../src/TicketHook.sol";
import {TicketTier} from "../src/TicketTier.sol";
import {SeatNFT} from "../src/SeatNFT.sol";
import {FanPoints} from "../src/FanPoints.sol";
import {TicketRouter} from "../src/TicketRouter.sol";

/// @title TicketHookTest
/// @notice Behavioural tests for TicketHook (window, cap, scalp fee, presale gate, admin), TicketTier and SeatNFT.
/// @dev Main fixture: quote = currency1 so the ticket is currency0 and a HIGHER sqrtPrice means a pricier ticket.
///      A second hook instance (`HOOK_Q0_ADDR`, quote = currency0) covers the mirrored ordering.
contract TicketHookTest is Test, Deployers {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    // ------------------------------------------------------------------------------------------------------------
    // Constants
    // ------------------------------------------------------------------------------------------------------------

    uint160 internal constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG
        | Hooks.AFTER_SWAP_FLAG;
    address internal constant HOOK_ADDR = address(HOOK_FLAGS | (uint160(0x4444) << 144));
    address internal constant HOOK_Q0_ADDR = address(HOOK_FLAGS | (uint160(0x5555) << 144));

    bytes32 internal constant SWAP_SIG = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
    bytes32 internal constant TICKET_SWAP_SIG = keccak256("TicketSwap(bytes32,address,int128,int128)");

    /// @dev Fan points (coin-hours) the presale fixture requires.
    uint256 internal constant PRESALE_MIN_POINTS = 100;

    uint24 internal constant DYNAMIC = LPFeeLibrary.DYNAMIC_FEE_FLAG;
    uint24 internal constant OVERRIDE = LPFeeLibrary.OVERRIDE_FEE_FLAG;
    uint24 internal constant BASE_FEE = 3000;
    uint24 internal constant SCALP_FEE = 100_000;

    /// @dev Exact-input amount large enough that a price-limited swap always stops exactly at its limit.
    int256 internal constant HUGE_INPUT = -1e30;

    // ------------------------------------------------------------------------------------------------------------
    // Fixture state
    // ------------------------------------------------------------------------------------------------------------

    TicketHook internal hook;
    PoolId internal poolId;
    uint160 internal cap;
    uint64 internal saleOpen;
    uint64 internal eventStart;

    /// @dev Dynamic-fee pool behind the hook (other vs quote) that is initialized but never registered.
    Currency internal other;
    PoolKey internal unregKey;
    PoolId internal unregId;

    /// @dev Presale fixture (section 7), populated by `_setUpPresale`.
    Currency internal tix;
    FanPoints internal points;
    TicketRouter internal router;
    PoolKey internal preKey;
    PoolId internal preId;
    uint64 internal presaleUntil;

    address internal alice;
    address internal bob;
    address internal organizer;

    // ------------------------------------------------------------------------------------------------------------
    // Setup
    // ------------------------------------------------------------------------------------------------------------

    function setUp() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();

        alice = makeAddr("alice");
        bob = makeAddr("bob");
        organizer = makeAddr("organizer");

        // Main hook: quote = currency1, so the ticket is currency0.
        deployCodeTo("TicketHook.sol:TicketHook", abi.encode(manager, currency1, address(this)), HOOK_ADDR);
        hook = TicketHook(HOOK_ADDR);

        // Main event pool with wide liquidity so price-limited swaps stop exactly at their limit.
        (key, poolId) = initPool(currency0, currency1, hook, DYNAMIC, SQRT_PRICE_1_1);
        _addWideLiquidity(key);

        cap = TickMath.getSqrtPriceAtTick(4000);
        // The sale opens 12 hours out so a presale buyer can accrue the required 10 coin-hours beforehand.
        saleOpen = uint64(block.timestamp + 12 hours);
        eventStart = uint64(block.timestamp + 1 days);
        hook.registerEvent(key, _cfg(cap));

        // Unregistered pool behind the hook.
        other = deployMintAndApproveCurrency();
        (Currency u0, Currency u1) = _sort(other, currency1);
        (unregKey, unregId) = initPool(u0, u1, hook, DYNAMIC, SQRT_PRICE_1_1);
        _addWideLiquidity(unregKey);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------------------------------------------

    /// @dev Exact bytes PoolManager reverts with when a hook call fails (Hooks.callHook -> bubbleUpAndRevertWith).
    function _wrapped(address target, bytes4 hookFn, bytes memory inner) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            target,
            hookFn,
            inner,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function _expectHookRevert(bytes4 hookFn, bytes memory inner) internal {
        vm.expectRevert(_wrapped(address(hook), hookFn, inner));
    }

    function _expectHookRevert(address target, bytes4 hookFn, bytes memory inner) internal {
        vm.expectRevert(_wrapped(target, hookFn, inner));
    }

    /// @dev Huge exact-input swap bounded by `limit`; with enough liquidity the post-swap price equals `limit`.
    function _swapTo(PoolKey memory k, bool zeroForOne, uint160 limit) internal returns (BalanceDelta) {
        return swapRouter.swap(
            k,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: HUGE_INPUT, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    /// @dev Fee of the last PoolManager.Swap event recorded since the previous `vm.recordLogs()`.
    function _lastSwapFee() internal returns (uint24 fee) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == SWAP_SIG) {
                (,,,,, fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                found = true;
            }
        }
        assertTrue(found, "no Swap event recorded");
    }

    function _countLogs(Vm.Log[] memory logs, address emitter, bytes32 sig) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == sig) n++;
        }
    }

    /// @dev Fee the hook would return from beforeSwap right now (includes the OVERRIDE flag).
    function _quotedFee(TicketHook h, PoolKey memory k) internal returns (uint24 fee) {
        vm.prank(address(manager));
        (,, fee) = h.beforeSwap(
            address(swapRouter),
            k,
            SwapParams({zeroForOne: false, amountSpecified: -1e18, sqrtPriceLimitX96: MAX_PRICE_LIMIT}),
            ""
        );
    }

    function _sqrtPrice(PoolId id) internal view returns (uint160 p) {
        (p,,,) = manager.getSlot0(id);
    }

    function _cfg(uint160 c) internal view returns (TicketHook.EventConfig memory) {
        return TicketHook.EventConfig({
            saleOpen: saleOpen,
            eventStart: eventStart,
            capSqrtPriceX96: c,
            baseFee: BASE_FEE,
            scalpFee: SCALP_FEE,
            organizer: organizer,
            active: true,
            presaleUntil: 0,
            presaleMinPoints: 0
        });
    }

    function _addWideLiquidity(PoolKey memory k) internal {
        modifyLiquidityRouter.modifyLiquidity(
            k, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e21, salt: 0}), ZERO_BYTES
        );
    }

    function _sort(Currency a, Currency b) internal pure returns (Currency, Currency) {
        return Currency.unwrap(a) < Currency.unwrap(b) ? (a, b) : (b, a);
    }

    /// @dev Uninitialized dynamic-fee key behind the hook (tickSpacing 120 makes it a distinct PoolId).
    function _freshKey() internal view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, DYNAMIC, 120, hook);
    }

    function _newTier() internal returns (TicketTier) {
        return
            new TicketTier("TIX Cup GA", "TIXGA", organizer, 1000, "TIX Cup Seat", "SEAT", "https://example.com/seat/");
    }

    /// @dev Mirrored fixture: quote = currency0, ticket = currency1, cap at tick -4000, warped into the sale window.
    function _setUpQ0() internal returns (TicketHook hq, PoolKey memory kq, PoolId idq, uint160 capQ0) {
        deployCodeTo("TicketHook.sol:TicketHook", abi.encode(manager, currency0, address(this)), HOOK_Q0_ADDR);
        hq = TicketHook(HOOK_Q0_ADDR);
        (kq, idq) = initPool(currency0, currency1, hq, DYNAMIC, SQRT_PRICE_1_1);
        _addWideLiquidity(kq);
        capQ0 = TickMath.getSqrtPriceAtTick(-4000);
        hq.registerEvent(kq, _cfg(capQ0));
        vm.warp(saleOpen);
    }

    /// @dev External so revert data can be sliced (memory bytes cannot be sliced in Solidity).
    function stripSelector(bytes calldata d) external pure returns (bytes4 sel, bytes memory rest) {
        sel = bytes4(d[:4]);
        rest = d[4:];
    }

    // ------------------------------------------------------------------------------------------------------------
    // 0. Deployment state
    // ------------------------------------------------------------------------------------------------------------

    function test_Deploy_State() public view {
        assertEq(Currency.unwrap(hook.quote()), Currency.unwrap(currency1));
        assertEq(hook.owner(), address(this));
        assertEq(address(hook.poolManager()), address(manager));
        // Runtime check on the etched address (read from storage, not a constant identity): every declared
        // permission must be present in the address bits and afterInitialize must be absent.
        IHooks etched = IHooks(address(hook));
        assertTrue(Hooks.hasPermission(etched, Hooks.BEFORE_INITIALIZE_FLAG));
        assertTrue(Hooks.hasPermission(etched, Hooks.BEFORE_SWAP_FLAG));
        assertTrue(Hooks.hasPermission(etched, Hooks.AFTER_SWAP_FLAG));
        assertFalse(Hooks.hasPermission(etched, Hooks.AFTER_INITIALIZE_FLAG));

        // Pin the protocol constants so a change to any of them cannot slip through unnoticed.
        assertEq(hook.SCALP_ZONE_BPS(), 9500);
        assertEq(hook.DEFAULT_BASE_FEE(), 3000);
        assertEq(hook.DEFAULT_SCALP_FEE(), 100_000);

        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.beforeInitialize);
        assertTrue(p.beforeSwap);
        assertTrue(p.afterSwap);
        assertFalse(p.afterInitialize);
        assertFalse(p.beforeAddLiquidity);
        assertFalse(p.beforeSwapReturnDelta);
        assertFalse(p.afterSwapReturnDelta);

        assertTrue(hook.ticketIsCurrency0(key));
        assertTrue(hook.getEvent(poolId).active);
        assertFalse(hook.getEvent(unregId).active);

        // Presale plumbing starts disabled.
        assertEq(address(hook.fanPoints()), address(0));
        assertEq(hook.trustedRouter(), address(0));
    }

    // ------------------------------------------------------------------------------------------------------------
    // 1. Init: dynamic fee required
    // ------------------------------------------------------------------------------------------------------------

    function test_Init_RevertsStaticFee() public {
        PoolKey memory staticKey = PoolKey(currency0, currency1, 3000, 60, hook);
        _expectHookRevert(IHooks.beforeInitialize.selector, abi.encodeWithSelector(TicketHook.NotDynamicFee.selector));
        manager.initialize(staticKey, SQRT_PRICE_1_1);
    }

    function test_Init_DynamicFeeSucceeds() public view {
        (uint160 sqrtP, int24 tick,, uint24 lpFee) = manager.getSlot0(poolId);
        assertEq(sqrtP, SQRT_PRICE_1_1);
        assertEq(tick, 0);
        // Dynamic-fee pools start with a zero stored LP fee; the hook overrides it on every swap.
        assertEq(lpFee, 0);
        assertEq(key.fee, DYNAMIC);
        assertEq(key.tickSpacing, 60);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 2. Sale window [saleOpen, eventStart)
    // ------------------------------------------------------------------------------------------------------------

    function _expectTradingClosed() internal {
        _expectHookRevert(
            IHooks.beforeSwap.selector, abi.encodeWithSelector(TicketHook.TradingClosed.selector, saleOpen, eventStart)
        );
    }

    function test_Window_RevertsBeforeSaleOpen() public {
        assertLt(block.timestamp, saleOpen);
        _expectTradingClosed();
        swap(key, false, -1e18, ZERO_BYTES);

        vm.warp(saleOpen - 1);
        _expectTradingClosed();
        swap(key, false, -1e18, ZERO_BYTES);
    }

    function test_Window_SucceedsAtSaleOpen() public {
        vm.warp(saleOpen);
        swap(key, false, -1e18, ZERO_BYTES);
        assertGt(_sqrtPrice(poolId), SQRT_PRICE_1_1);
    }

    function test_Window_SucceedsAtEventStartMinusOne() public {
        vm.warp(eventStart - 1);
        swap(key, false, -1e18, ZERO_BYTES);
        assertGt(_sqrtPrice(poolId), SQRT_PRICE_1_1);
    }

    function test_Window_RevertsAtEventStart() public {
        vm.warp(eventStart);
        _expectTradingClosed();
        swap(key, false, -1e18, ZERO_BYTES);
    }

    function test_Window_RevertsAfterEventStart() public {
        vm.warp(eventStart + 1);
        _expectTradingClosed();
        swap(key, false, -1e18, ZERO_BYTES);

        // Sells are gated by the same window.
        _expectTradingClosed();
        swap(key, true, -1e18, ZERO_BYTES);
    }

    function testFuzz_Window_Boundary(uint64 t) public {
        t = uint64(bound(t, 1, uint256(eventStart) + 365 days));
        vm.warp(t);
        if (t < saleOpen || t >= eventStart) _expectTradingClosed();
        swap(key, false, -1e18, ZERO_BYTES);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 3. Unregistered pools behind the hook
    // ------------------------------------------------------------------------------------------------------------

    function test_Unregistered_SwapReverts() public {
        vm.warp(saleOpen);
        _expectHookRevert(IHooks.beforeSwap.selector, abi.encodeWithSelector(TicketHook.PoolNotRegistered.selector));
        swap(unregKey, false, -1e18, ZERO_BYTES);
    }

    function test_Unregistered_LiquidityCanStillBeRemoved() public {
        _expectHookRevert(IHooks.beforeSwap.selector, abi.encodeWithSelector(TicketHook.PoolNotRegistered.selector));
        swap(unregKey, false, 1e18, ZERO_BYTES);

        // Liquidity can still be pulled: the hook has no liquidity permissions.
        modifyLiquidityRouter.modifyLiquidity(
            unregKey,
            ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: -1e21, salt: 0}),
            ZERO_BYTES
        );
        assertEq(manager.getLiquidity(unregId), 0);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 4. Face-value cap (ticket = currency0: sqrtPrice must not exceed cap)
    // ------------------------------------------------------------------------------------------------------------

    function test_Cap_BuyPastCapReverts() public {
        vm.warp(saleOpen);
        _expectHookRevert(
            IHooks.afterSwap.selector, abi.encodeWithSelector(TicketHook.AboveFaceValue.selector, cap + 1, cap)
        );
        _swapTo(key, false, cap + 1);
        // Revert rolled the swap back: price unchanged.
        assertEq(_sqrtPrice(poolId), SQRT_PRICE_1_1);
    }

    function test_Cap_BuyToCapSucceeds() public {
        vm.warp(saleOpen);
        BalanceDelta d = _swapTo(key, false, cap);
        assertEq(_sqrtPrice(poolId), cap);
        assertGt(d.amount0(), 0); // received tickets
        assertLt(d.amount1(), 0); // paid quote
    }

    function test_Cap_TinyBuyFromCapReverts() public {
        vm.warp(saleOpen);
        _swapTo(key, false, cap);
        assertEq(_sqrtPrice(poolId), cap);

        // Deterministic variant: one more wei of sqrtPrice above the cap.
        _expectHookRevert(
            IHooks.afterSwap.selector, abi.encodeWithSelector(TicketHook.AboveFaceValue.selector, cap + 1, cap)
        );
        _swapTo(key, false, cap + 1);

        // Unbounded tiny buy: decode the wrapped error and check the post-swap price is above the cap.
        try swapRouter.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: -1e15, sqrtPriceLimitX96: MAX_PRICE_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        ) {
            assertTrue(false, "tiny buy above cap must revert");
        } catch (bytes memory reason) {
            (bytes4 outer, bytes memory body) = this.stripSelector(reason);
            assertEq(bytes32(outer), bytes32(CustomRevert.WrappedError.selector));
            (address target, bytes4 fn, bytes memory inner, bytes memory details) =
                abi.decode(body, (address, bytes4, bytes, bytes));
            assertEq(target, address(hook));
            assertEq(bytes32(fn), bytes32(IHooks.afterSwap.selector));
            assertEq(details, abi.encodeWithSelector(Hooks.HookCallFailed.selector));
            (bytes4 innerSel, bytes memory args) = this.stripSelector(inner);
            assertEq(bytes32(innerSel), bytes32(TicketHook.AboveFaceValue.selector));
            (uint160 postPrice, uint160 capArg) = abi.decode(args, (uint160, uint160));
            assertGt(postPrice, cap);
            assertEq(capArg, cap);
        }
        assertEq(_sqrtPrice(poolId), cap);
    }

    function test_Cap_SellFromCapSucceeds() public {
        vm.warp(saleOpen);
        _swapTo(key, false, cap);
        BalanceDelta d = swap(key, true, -1e18, ZERO_BYTES);
        assertLt(_sqrtPrice(poolId), cap);
        assertEq(d.amount0(), -1e18);
        assertGt(d.amount1(), 0);
    }

    function test_Cap_RegisterRevertsWhenPoolAboveCap() public {
        PoolKey memory k = _freshKey();
        uint160 high = TickMath.getSqrtPriceAtTick(4200);
        manager.initialize(k, high);
        vm.expectRevert(abi.encodeWithSelector(TicketHook.AboveFaceValue.selector, high, cap));
        hook.registerEvent(k, _cfg(cap));
        assertFalse(hook.getEvent(k.toId()).active);
    }

    function test_Cap_RegisterAcceptsPoolExactlyAtCap() public {
        PoolKey memory k = _freshKey();
        manager.initialize(k, cap);
        hook.registerEvent(k, _cfg(cap));
        assertTrue(hook.getEvent(k.toId()).active);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 5. Scalp-zone fee (ticket = currency0: zone when sqrtPrice > cap * 9500 / 10000)
    // ------------------------------------------------------------------------------------------------------------

    function test_ScalpFee_BaseFeeAtParPrice() public {
        vm.warp(saleOpen);
        assertEq(_quotedFee(hook, key), BASE_FEE | OVERRIDE);

        vm.recordLogs();
        swap(key, false, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), BASE_FEE);
    }

    function test_ScalpFee_ScalpFeeInsideZone() public {
        vm.warp(saleOpen);
        uint160 inside = uint160(uint256(cap) * 97 / 100);
        // This swap itself is quoted at the pre-swap price (par), so it pays baseFee.
        vm.recordLogs();
        _swapTo(key, false, inside);
        assertEq(_lastSwapFee(), BASE_FEE);
        assertEq(_sqrtPrice(poolId), inside);

        assertEq(_quotedFee(hook, key), SCALP_FEE | OVERRIDE);

        vm.recordLogs();
        swap(key, false, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), SCALP_FEE);

        // Sells inside the zone pay the scalp fee as well.
        vm.recordLogs();
        swap(key, true, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), SCALP_FEE);
    }

    function test_ScalpFee_BoundaryIsStrict() public {
        vm.warp(saleOpen);
        // Literal 95%: deriving this from hook.SCALP_ZONE_BPS() would make the test track any constant change.
        uint160 threshold = uint160(uint256(cap) * 9500 / 10_000);

        _swapTo(key, false, threshold);
        assertEq(_sqrtPrice(poolId), threshold);
        assertEq(_quotedFee(hook, key), BASE_FEE | OVERRIDE);

        _swapTo(key, false, threshold + 1);
        assertEq(_sqrtPrice(poolId), threshold + 1);
        assertEq(_quotedFee(hook, key), SCALP_FEE | OVERRIDE);

        vm.recordLogs();
        swap(key, false, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), SCALP_FEE);
    }

    function test_ScalpFee_BaseFeeJustBelowZone() public {
        vm.warp(saleOpen);
        // 93% of the sqrt cap sits between a hypothetical 90% zone and the real 95% zone, so it pins the 95%.
        uint160 below = uint160(uint256(cap) * 93 / 100);
        _swapTo(key, false, below);
        assertEq(_sqrtPrice(poolId), below);
        assertEq(_quotedFee(hook, key), BASE_FEE | OVERRIDE);

        vm.recordLogs();
        swap(key, false, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), BASE_FEE);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 6. Mirrored ordering (quote = currency0, ticket = currency1: sqrtPrice must not drop below cap)
    // ------------------------------------------------------------------------------------------------------------

    function test_Mirrored_Fixture() public {
        (TicketHook hq, PoolKey memory kq, PoolId idq, uint160 capQ0) = _setUpQ0();
        assertEq(Currency.unwrap(hq.quote()), Currency.unwrap(currency0));
        assertFalse(hq.ticketIsCurrency0(kq));
        assertEq(hq.getEvent(idq).capSqrtPriceX96, capQ0);
        assertLt(capQ0, SQRT_PRICE_1_1);
    }

    function test_Mirrored_BuyPastCapReverts() public {
        (TicketHook hq, PoolKey memory kq, PoolId idq, uint160 capQ0) = _setUpQ0();
        _expectHookRevert(
            address(hq),
            IHooks.afterSwap.selector,
            abi.encodeWithSelector(TicketHook.AboveFaceValue.selector, capQ0 - 1, capQ0)
        );
        _swapTo(kq, true, capQ0 - 1);
        assertEq(_sqrtPrice(idq), SQRT_PRICE_1_1);
    }

    function test_Mirrored_BuyToCapSucceeds() public {
        (, PoolKey memory kq, PoolId idq, uint160 capQ0) = _setUpQ0();
        BalanceDelta d = _swapTo(kq, true, capQ0);
        assertEq(_sqrtPrice(idq), capQ0);
        assertGt(d.amount1(), 0); // received tickets (currency1)
        assertLt(d.amount0(), 0); // paid quote (currency0)

        // Selling the ticket (oneForZero) from the cap moves the price back up.
        swap(kq, false, -1e18, ZERO_BYTES);
        assertGt(_sqrtPrice(idq), capQ0);
    }

    function test_Mirrored_ScalpZone() public {
        (TicketHook hq, PoolKey memory kq, PoolId idq, uint160 capQ0) = _setUpQ0();
        assertEq(_quotedFee(hq, kq), BASE_FEE | OVERRIDE);

        vm.recordLogs();
        swap(kq, true, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), BASE_FEE);

        // 1.03 * cap is inside the zone since 1.03 < 1 / 0.95.
        uint160 inside = uint160(uint256(capQ0) * 103 / 100);
        _swapTo(kq, true, inside);
        assertEq(_sqrtPrice(idq), inside);
        assertEq(_quotedFee(hq, kq), SCALP_FEE | OVERRIDE);

        vm.recordLogs();
        swap(kq, true, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), SCALP_FEE);
    }

    function test_Mirrored_BoundaryIsStrict() public {
        (TicketHook hq, PoolKey memory kq, PoolId idq, uint160 capQ0) = _setUpQ0();
        // Literal 95% (mirrored: zone when sqrtPrice < cap / 0.95).
        uint160 threshold = uint160(uint256(capQ0) * 10_000 / 9500);

        _swapTo(kq, true, threshold);
        assertEq(_sqrtPrice(idq), threshold);
        assertEq(_quotedFee(hq, kq), BASE_FEE | OVERRIDE);

        _swapTo(kq, true, threshold - 1);
        assertEq(_sqrtPrice(idq), threshold - 1);
        assertEq(_quotedFee(hq, kq), SCALP_FEE | OVERRIDE);
    }

    function test_Mirrored_BaseFeeJustBelowZone() public {
        (TicketHook hq, PoolKey memory kq, PoolId idq, uint160 capQ0) = _setUpQ0();
        // 1.07 * cap lies between 1 / 0.95 (1.0526) and 1 / 0.90 (1.111): outside the real zone, inside a 90% one.
        uint160 below = uint160(uint256(capQ0) * 107 / 100);
        _swapTo(kq, true, below);
        assertEq(_sqrtPrice(idq), below);
        assertEq(_quotedFee(hq, kq), BASE_FEE | OVERRIDE);

        vm.recordLogs();
        swap(kq, true, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), BASE_FEE);
    }

    function test_Mirrored_RegisterRevertsWhenPoolBelowCap() public {
        deployCodeTo("TicketHook.sol:TicketHook", abi.encode(manager, currency0, address(this)), HOOK_Q0_ADDR);
        TicketHook hq = TicketHook(HOOK_Q0_ADDR);
        uint160 capQ0 = TickMath.getSqrtPriceAtTick(-4000);

        // Mirrored orientation: a LOWER sqrtPrice is a pricier ticket, so a pool below the cap must be refused.
        PoolKey memory k = PoolKey(currency0, currency1, DYNAMIC, 120, hq);
        uint160 low = TickMath.getSqrtPriceAtTick(-4200);
        manager.initialize(k, low);
        vm.expectRevert(abi.encodeWithSelector(TicketHook.AboveFaceValue.selector, low, capQ0));
        hq.registerEvent(k, _cfg(capQ0));
        assertFalse(hq.getEvent(k.toId()).active);

        // Exactly at the cap is accepted.
        PoolKey memory kAt = PoolKey(currency0, currency1, DYNAMIC, 180, hq);
        manager.initialize(kAt, capQ0);
        hq.registerEvent(kAt, _cfg(capQ0));
        assertTrue(hq.getEvent(kAt.toId()).active);
    }

    /// @dev The `cur != 0` skip of the price guard only changes behaviour here: an uninitialized pool reads
    ///      sqrtPrice 0, and in the mirrored orientation `0 < cap` is true, so without the skip every
    ///      pre-initialization registration would revert AboveFaceValue(0, cap).
    function test_Mirrored_RegisterBeforeInitialize() public {
        deployCodeTo("TicketHook.sol:TicketHook", abi.encode(manager, currency0, address(this)), HOOK_Q0_ADDR);
        TicketHook hq = TicketHook(HOOK_Q0_ADDR);
        uint160 capQ0 = TickMath.getSqrtPriceAtTick(-4000);
        PoolKey memory k = PoolKey(currency0, currency1, DYNAMIC, 120, hq);
        assertEq(_sqrtPrice(k.toId()), 0); // uninitialized: price guard must be skipped

        hq.registerEvent(k, _cfg(capQ0));
        assertTrue(hq.getEvent(k.toId()).active);
        assertEq(hq.getEvent(k.toId()).capSqrtPriceX96, capQ0);

        // Once initialized the pool trades normally and the cap is enforced as usual.
        manager.initialize(k, SQRT_PRICE_1_1);
        _addWideLiquidity(k);
        vm.warp(saleOpen);
        swap(k, true, -1e18, ZERO_BYTES);
        assertLt(_sqrtPrice(k.toId()), SQRT_PRICE_1_1);

        _expectHookRevert(
            address(hq),
            IHooks.afterSwap.selector,
            abi.encodeWithSelector(TicketHook.AboveFaceValue.selector, capQ0 - 1, capQ0)
        );
        _swapTo(k, true, capQ0 - 1);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 7. Presale gate: buys in [saleOpen, presaleUntil) only through the trusted router, only with enough points
    // ------------------------------------------------------------------------------------------------------------

    /// @dev Presale fixture: a FanPoints meter over a fresh TIX token, a TicketRouter the hook trusts, and a second
    ///      event pool (tickSpacing 120) whose first two hours of sale are a presale for wallets holding at least
    ///      PRESALE_MIN_POINTS. alice and bob hold USDG and have approved the router. Time is not moved.
    function _setUpPresale() internal {
        tix = deployMintAndApproveCurrency();
        points = new FanPoints(IERC20(Currency.unwrap(tix)));
        router = new TicketRouter(manager);
        hook.setFanPoints(address(points));
        hook.setTrustedRouter(address(router));

        presaleUntil = saleOpen + 2 hours;
        preKey = _freshKey();
        preId = preKey.toId();
        manager.initialize(preKey, SQRT_PRICE_1_1);
        _addWideLiquidity(preKey);
        hook.registerEvent(preKey, _presaleCfg(cap, presaleUntil));

        _fundBuyer(alice, currency1);
        _fundBuyer(bob, currency1);
    }

    function _presaleCfg(uint160 c, uint64 until) internal view returns (TicketHook.EventConfig memory cfg) {
        cfg = _cfg(c);
        cfg.presaleUntil = until;
        cfg.presaleMinPoints = PRESALE_MIN_POINTS;
    }

    /// @dev Mint 1000 units of `c` to `who` and approve the router to pull them.
    function _fundBuyer(address who, Currency c) internal {
        MockERC20(Currency.unwrap(c)).mint(who, 1_000e18);
        vm.prank(who);
        MockERC20(Currency.unwrap(c)).approve(address(router), type(uint256).max);
    }

    /// @dev Give `who` `amount` TIX and sync their meter, starting the clock now.
    function _holdTix(address who, uint256 amount) internal {
        MockERC20(Currency.unwrap(tix)).mint(who, amount);
        vm.prank(who);
        points.sync();
    }

    /// @dev Exact-output buy of `tickets` currency0 on `k` through the trusted router as `who`, paying at most
    ///      `maxIn` of currency1.
    function _routerBuy(address who, PoolKey memory k, int256 tickets, uint256 maxIn) internal returns (BalanceDelta) {
        vm.prank(who);
        return router.swap(k, false, tickets, MAX_PRICE_LIMIT, maxIn);
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return MockERC20(Currency.unwrap(c)).balanceOf(who);
    }

    function _expectPresaleRouterOnly() internal {
        _expectHookRevert(IHooks.beforeSwap.selector, abi.encodeWithSelector(TicketHook.PresaleRouterOnly.selector));
    }

    function _expectNotEligible(address user, uint256 pts) internal {
        _expectHookRevert(
            IHooks.beforeSwap.selector,
            abi.encodeWithSelector(TicketHook.PresaleNotEligible.selector, user, pts, PRESALE_MIN_POINTS)
        );
    }

    /// @dev P1: during the presale an untrusted router cannot buy, whatever it puts in hookData; sells are free.
    function test_Presale_UntrustedRouterCannotBuy() public {
        _setUpPresale();
        vm.warp(saleOpen);

        _expectPresaleRouterOnly();
        swap(preKey, false, 1e18, ZERO_BYTES);
        _expectPresaleRouterOnly();
        swap(preKey, false, -1e18, abi.encode(alice));

        // Sells through PoolSwapTest are not gated.
        BalanceDelta d = swap(preKey, true, -1e18, ZERO_BYTES);
        assertEq(d.amount0(), -1e18);
        assertGt(d.amount1(), 0);

        // Nor are sells through the trusted router: bob holds tickets and zero points.
        _fundBuyer(bob, currency0);
        assertEq(points.pointsOf(bob), 0);
        uint256 tickets = _bal(currency0, bob);
        uint256 usdg = _bal(currency1, bob);
        vm.prank(bob);
        d = router.swap(preKey, true, -1e18, MIN_PRICE_LIMIT, 0);
        assertEq(d.amount0(), -1e18);
        assertGt(d.amount1(), 0);
        assertEq(_bal(currency0, bob), tickets - 1e18);
        assertEq(_bal(currency1, bob), usdg + uint256(uint128(d.amount1())));
    }

    /// @dev Mirrored ordering (quote = currency0): a BUY is zeroForOne there, and only that direction is gated.
    function test_Presale_MirroredOrdering_BuyDirection() public {
        _setUpPresale();
        deployCodeTo("TicketHook.sol:TicketHook", abi.encode(manager, currency0, address(this)), HOOK_Q0_ADDR);
        TicketHook hq = TicketHook(HOOK_Q0_ADDR);
        hq.setFanPoints(address(points));
        hq.setTrustedRouter(address(router));
        PoolKey memory kq = PoolKey(currency0, currency1, DYNAMIC, 120, hq);
        manager.initialize(kq, SQRT_PRICE_1_1);
        _addWideLiquidity(kq);
        hq.registerEvent(kq, _presaleCfg(TickMath.getSqrtPriceAtTick(-4000), presaleUntil));
        assertFalse(hq.ticketIsCurrency0(kq));

        vm.warp(saleOpen - 10 hours);
        _holdTix(alice, 10e18);
        _fundBuyer(alice, currency0); // the quote is currency0 on this hook
        vm.warp(saleOpen);

        // Buying tickets (currency1) is zeroForOne: gated.
        _expectHookRevert(
            address(hq), IHooks.beforeSwap.selector, abi.encodeWithSelector(TicketHook.PresaleRouterOnly.selector)
        );
        swap(kq, true, 1e18, ZERO_BYTES);
        // Selling tickets is oneForZero: open to anyone.
        BalanceDelta d = swap(kq, false, -1e18, ZERO_BYTES);
        assertEq(d.amount1(), -1e18);
        // Through the trusted router as well, with zero points (bob holds currency1 from the fixture).
        assertEq(points.pointsOf(bob), 0);
        vm.prank(bob);
        d = router.swap(kq, false, -1e18, MAX_PRICE_LIMIT, 0);
        assertEq(d.amount1(), -1e18);
        assertGt(d.amount0(), 0);

        // bob through the router: real identity, zero points.
        _expectHookRevert(
            address(hq),
            IHooks.beforeSwap.selector,
            abi.encodeWithSelector(TicketHook.PresaleNotEligible.selector, bob, 0, PRESALE_MIN_POINTS)
        );
        vm.prank(bob);
        router.swap(kq, true, 1e18, MIN_PRICE_LIMIT, 2e18);

        // alice through the router: eligible, receives currency1 tickets, pays currency0 quote.
        uint256 t1 = _bal(currency1, alice);
        uint256 t0 = _bal(currency0, alice);
        vm.prank(alice);
        d = router.swap(kq, true, 1e18, MIN_PRICE_LIMIT, 2e18);
        assertEq(d.amount1(), 1e18);
        assertLt(d.amount0(), 0);
        assertEq(_bal(currency1, alice), t1 + 1e18);
        assertEq(_bal(currency0, alice), t0 - uint256(uint128(-d.amount0())));
    }

    /// @dev P2: the trusted router alone is not enough; the named buyer needs the points.
    function test_Presale_ZeroPointsNotEligible() public {
        _setUpPresale();
        vm.warp(saleOpen);
        assertEq(points.pointsOf(alice), 0);
        _expectNotEligible(alice, 0);
        _routerBuy(alice, preKey, 1e18, 2e18);
        assertEq(_bal(currency0, alice), 0);
    }

    /// @dev P3: 10 TIX held for 10 hours is exactly 100 points; one second less is 99 and not enough.
    function test_Presale_EligibleAfterTenHours() public {
        _setUpPresale();
        // Start holding 9 hours before the sale opens so both the 99- and 100-point moments fall in the presale.
        uint256 t0 = saleOpen - 9 hours;
        vm.warp(t0);
        _holdTix(alice, 10e18);

        vm.warp(t0 + 10 hours - 1);
        assertEq(points.pointsOf(alice), 99);
        _expectNotEligible(alice, 99);
        _routerBuy(alice, preKey, 3e18, 4e18);

        vm.warp(t0 + 10 hours);
        assertEq(points.pointsOf(alice), 100);
        assertLt(block.timestamp, presaleUntil);
        uint256 ticketsBefore = _bal(currency0, alice);
        uint256 usdgBefore = _bal(currency1, alice);
        BalanceDelta d = _routerBuy(alice, preKey, 3e18, 4e18);
        assertEq(d.amount0(), 3e18);
        assertLt(d.amount1(), 0);
        uint256 paid = uint256(uint128(-d.amount1()));
        assertLe(paid, 4e18);
        assertEq(_bal(currency0, alice), ticketsBefore + 3e18);
        assertEq(_bal(currency1, alice), usdgBefore - paid);
        assertEq(_bal(currency0, address(router)), 0);
        assertEq(_bal(currency1, address(router)), 0);
        assertEq(_bal(tix, address(router)), 0);
    }

    /// @dev P4: any decrease (one wei out) zeroes the meter at once; eligibility returns only after re-accruing.
    function test_Presale_AnyDecreaseResetsEligibility() public {
        _setUpPresale();
        // A full-length presale so the reset and the re-accrual both land inside the window.
        PoolKey memory k = PoolKey(currency0, currency1, DYNAMIC, 240, hook);
        manager.initialize(k, SQRT_PRICE_1_1);
        _addWideLiquidity(k);
        hook.registerEvent(k, _presaleCfg(cap, eventStart));

        vm.warp(saleOpen - 10 hours);
        _holdTix(alice, 10e18 + 1);
        vm.warp(saleOpen);
        assertEq(points.pointsOf(alice), 100);
        BalanceDelta d = _routerBuy(alice, k, 1e18, 2e18);
        assertEq(d.amount0(), 1e18);

        vm.prank(alice);
        assertTrue(MockERC20(Currency.unwrap(tix)).transfer(bob, 1));
        assertEq(points.pointsOf(alice), 0);
        _expectNotEligible(alice, 0);
        _routerBuy(alice, k, 1e18, 2e18);

        // Sync records the reset; ten more hours of holding 10 TIX make her eligible again.
        vm.prank(alice);
        points.sync();
        assertEq(points.pointsOf(alice), 0);
        vm.warp(saleOpen + 10 hours - 1);
        assertEq(points.pointsOf(alice), 99);
        _expectNotEligible(alice, 99);
        _routerBuy(alice, k, 1e18, 2e18);
        vm.warp(saleOpen + 10 hours);
        assertEq(points.pointsOf(alice), 100);
        assertLt(block.timestamp, eventStart);
        d = _routerBuy(alice, k, 1e18, 2e18);
        assertEq(d.amount0(), 1e18);
    }

    /// @dev P5: hookData cannot be spoofed. The router has no hookData parameter and always encodes msg.sender;
    ///      an untrusted router naming alice is refused before points are consulted.
    function test_Presale_HookDataCannotBeSpoofed() public {
        _setUpPresale();
        vm.warp(saleOpen - 10 hours);
        _holdTix(alice, 10e18);
        vm.warp(saleOpen);
        assertEq(points.pointsOf(alice), 100);
        assertEq(points.pointsOf(bob), 0);

        _expectPresaleRouterOnly();
        swap(preKey, false, 1e18, abi.encode(alice));

        _expectNotEligible(bob, 0);
        _routerBuy(bob, preKey, 1e18, 2e18);
        assertEq(_bal(currency0, bob), 0);

        // The TicketSwap event names the real buyer and matches the returned delta.
        vm.recordLogs();
        BalanceDelta d = _routerBuy(alice, preKey, 1e18, 2e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_countLogs(logs, address(hook), TICKET_SWAP_SIG), 1);
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == TICKET_SWAP_SIG) {
                assertEq(logs[i].topics[1], PoolId.unwrap(preId));
                assertEq(address(uint160(uint256(logs[i].topics[2]))), alice);
                (int128 a0, int128 a1) = abi.decode(logs[i].data, (int128, int128));
                assertEq(a0, d.amount0());
                assertEq(a1, d.amount1());
            }
        }
        assertEq(_bal(currency0, alice), 1e18);
    }

    /// @dev Buy exactly 1e18 tickets on `k` through PoolSwapTest with `hookData` and assert the hook's TicketSwap
    ///      names `expectedUser` and carries the swap's exact deltas. The deltas are learned from a dry run on a
    ///      state snapshot so the emit check can compare the full event data.
    function _assertTicketSwapUser(PoolKey memory k, bool zeroForOne, bytes memory hookData, address expectedUser)
        internal
    {
        uint256 snap = vm.snapshotState();
        BalanceDelta dry = swap(k, zeroForOne, 1e18, hookData);
        assertTrue(vm.revertToState(snap));

        vm.expectEmit(true, true, false, true, address(k.hooks));
        emit TicketHook.TicketSwap(k.toId(), expectedUser, dry.amount0(), dry.amount1());
        BalanceDelta d = swap(k, zeroForOne, 1e18, hookData);
        assertEq(d.amount0(), dry.amount0());
        assertEq(d.amount1(), dry.amount1());
        assertEq(zeroForOne ? d.amount1() : d.amount0(), 1e18); // received tickets
        assertLt(zeroForOne ? d.amount0() : d.amount1(), 0); // paid quote
    }

    /// @dev The _userFromHookData cases: empty or short data (including a 31-byte payload and a bare 20-byte
    ///      address) names nobody, a longer payload uses its first word, and dirty upper bits are truncated to
    ///      the low 20 bytes. None of them may revert the swap.
    function _runHookDataCases(PoolKey memory k, bool zeroForOne) internal {
        _assertTicketSwapUser(k, zeroForOne, ZERO_BYTES, address(0));
        _assertTicketSwapUser(k, zeroForOne, hex"deadbeef", address(0));

        bytes memory d31 = abi.encodePacked(bytes11(0), alice);
        assertEq(d31.length, 31);
        _assertTicketSwapUser(k, zeroForOne, d31, address(0));
        _assertTicketSwapUser(k, zeroForOne, abi.encodePacked(alice), address(0));

        _assertTicketSwapUser(k, zeroForOne, abi.encode(bob, uint256(7)), bob);

        bytes memory dirty = abi.encodePacked(bytes12(type(uint96).max), alice);
        assertEq(dirty.length, 32);
        assertTrue(abi.decode(dirty, (uint256)) > type(uint160).max, "upper bits must be dirty");
        _assertTicketSwapUser(k, zeroForOne, dirty, alice);
    }

    /// @dev TicketSwap's user is whatever the first hookData word truncates to, and decoding never reverts. A
    ///      regression to abi.decode(d[:32], (address)) would revert the whole swap on the dirty word; a regression
    ///      of `d.length < 32` to `== 0` would make the short payloads revert. No presale on `key`, so PoolSwapTest
    ///      can carry arbitrary hookData.
    function test_TicketSwap_UserFromHookData_EdgeCases() public {
        vm.warp(saleOpen);
        _runHookDataCases(key, false);
    }

    /// @dev Same decoding on the mirrored ordering, where a buy is zeroForOne.
    function test_Mirrored_TicketSwap_UserFromHookData() public {
        (, PoolKey memory kq,,) = _setUpQ0();
        _runHookDataCases(kq, true);
    }

    /// @dev P6: the gate is strict `<`: closed one second before presaleUntil, open exactly at it.
    function test_Presale_GateOffAtPresaleUntil() public {
        _setUpPresale();
        vm.warp(presaleUntil - 1);
        _expectPresaleRouterOnly();
        swap(preKey, false, 1e18, ZERO_BYTES);

        vm.warp(presaleUntil);
        assertEq(points.pointsOf(address(this)), 0);
        BalanceDelta d = swap(preKey, false, 1e18, ZERO_BYTES);
        assertEq(d.amount0(), 1e18);

        vm.warp(eventStart - 1);
        d = swap(preKey, false, 1e18, ZERO_BYTES);
        assertEq(d.amount0(), 1e18);
        assertEq(points.pointsOf(bob), 0);
        d = _routerBuy(bob, preKey, 1e18, 2e18);
        assertEq(d.amount0(), 1e18);
    }

    /// @dev P7: with the meter unset the router cannot serve presale buys; with the router unset nobody can (not
    ///      even a sender of address(0), which only the `trustedRouter == address(0)` clause catches), and the
    ///      router check is evaluated first.
    function test_Presale_NotConfiguredAndRouterUnset() public {
        _setUpPresale();
        vm.warp(saleOpen - 10 hours);
        _holdTix(alice, 10e18);
        vm.warp(saleOpen);

        hook.setFanPoints(address(0));
        _expectHookRevert(IHooks.beforeSwap.selector, abi.encodeWithSelector(TicketHook.PresaleNotConfigured.selector));
        _routerBuy(alice, preKey, 1e18, 2e18);

        hook.setFanPoints(address(points));
        hook.setTrustedRouter(address(0));
        _expectPresaleRouterOnly();
        _routerBuy(alice, preKey, 1e18, 2e18);
        // Direct call with sender == trustedRouter == address(0): `sender != trustedRouter` alone would pass.
        vm.expectRevert(TicketHook.PresaleRouterOnly.selector);
        vm.prank(address(manager));
        hook.beforeSwap(
            address(0),
            preKey,
            SwapParams({zeroForOne: false, amountSpecified: 1e18, sqrtPriceLimitX96: MAX_PRICE_LIMIT}),
            abi.encode(alice)
        );

        hook.setFanPoints(address(0));
        _expectPresaleRouterOnly();
        _routerBuy(alice, preKey, 1e18, 2e18);

        // Sells are never gated, configured or not.
        BalanceDelta d = swap(preKey, true, -1e18, ZERO_BYTES);
        assertEq(d.amount0(), -1e18);

        hook.setFanPoints(address(points));
        hook.setTrustedRouter(address(router));
        d = _routerBuy(alice, preKey, 1e18, 2e18);
        assertEq(d.amount0(), 1e18);
    }

    /// @dev P8: presaleUntil is 0 or strictly inside (saleOpen, eventStart].
    function test_Presale_RegisterEvent_InvalidPresaleUntil() public {
        TicketHook.EventConfig memory cfg = _cfg(cap);
        cfg.presaleMinPoints = PRESALE_MIN_POINTS;
        cfg.presaleUntil = saleOpen;
        _expectInvalidConfig(cfg);
        cfg.presaleUntil = saleOpen - 1;
        _expectInvalidConfig(cfg);
        cfg.presaleUntil = eventStart + 1;
        _expectInvalidConfig(cfg);

        cfg.presaleUntil = eventStart;
        PoolKey memory k1 = _freshKey();
        hook.registerEvent(k1, cfg);
        TicketHook.EventConfig memory ev = hook.getEvent(k1.toId());
        assertTrue(ev.active);
        assertEq(ev.presaleUntil, eventStart);
        assertEq(ev.presaleMinPoints, PRESALE_MIN_POINTS);

        cfg.presaleUntil = saleOpen + 1;
        PoolKey memory k2 = PoolKey(currency0, currency1, DYNAMIC, 180, hook);
        hook.registerEvent(k2, cfg);
        assertEq(hook.getEvent(k2.toId()).presaleUntil, saleOpen + 1);

        // No presale: presaleMinPoints is stored but never consulted.
        cfg.presaleUntil = 0;
        PoolKey memory k3 = PoolKey(currency0, currency1, DYNAMIC, 240, hook);
        hook.registerEvent(k3, cfg);
        assertEq(hook.getEvent(k3.toId()).presaleUntil, 0);
        assertEq(hook.getEvent(k3.toId()).presaleMinPoints, PRESALE_MIN_POINTS);
    }

    /// @dev P9: the two presale setters are owner-only, emit, and accept zero.
    function test_Presale_Setters() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        hook.setFanPoints(address(0xF00D));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        hook.setTrustedRouter(address(0xF00D));
        assertEq(address(hook.fanPoints()), address(0));
        assertEq(hook.trustedRouter(), address(0));

        vm.expectEmit(false, false, false, true, address(hook));
        emit TicketHook.FanPointsSet(address(0xF00D));
        hook.setFanPoints(address(0xF00D));
        assertEq(address(hook.fanPoints()), address(0xF00D));

        vm.expectEmit(false, false, false, true, address(hook));
        emit TicketHook.TrustedRouterSet(address(0xBEEF));
        hook.setTrustedRouter(address(0xBEEF));
        assertEq(hook.trustedRouter(), address(0xBEEF));

        vm.expectEmit(false, false, false, true, address(hook));
        emit TicketHook.FanPointsSet(address(0));
        hook.setFanPoints(address(0));
        assertEq(address(hook.fanPoints()), address(0));

        vm.expectEmit(false, false, false, true, address(hook));
        emit TicketHook.TrustedRouterSet(address(0));
        hook.setTrustedRouter(address(0));
        assertEq(hook.trustedRouter(), address(0));
    }

    /// @dev P10: an event without a presale never consults points, through any router.
    function test_Presale_NoPresaleIgnoresPoints() public {
        _setUpPresale();
        assertEq(hook.getEvent(poolId).presaleUntil, 0);
        vm.warp(saleOpen);

        assertEq(points.pointsOf(address(this)), 0);
        BalanceDelta d = swap(key, false, 1e18, ZERO_BYTES);
        assertEq(d.amount0(), 1e18);

        assertEq(points.pointsOf(bob), 0);
        d = _routerBuy(bob, key, 1e18, 2e18);
        assertEq(d.amount0(), 1e18);
        assertEq(_bal(currency0, bob), 1e18);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 8. Admin: registerEvent / ownership
    // ------------------------------------------------------------------------------------------------------------

    function test_Admin_RegisterEvent_NotOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        hook.registerEvent(_freshKey(), _cfg(cap));
    }

    function test_Admin_RegisterEvent_WrongHook() public {
        PoolKey memory k = _freshKey();
        k.hooks = IHooks(address(0xBEEF));
        vm.expectRevert(TicketHook.WrongHook.selector);
        hook.registerEvent(k, _cfg(cap));

        k.hooks = IHooks(HOOK_Q0_ADDR);
        vm.expectRevert(TicketHook.WrongHook.selector);
        hook.registerEvent(k, _cfg(cap));
    }

    function test_Admin_RegisterEvent_NotDynamicFee() public {
        PoolKey memory k = _freshKey();
        k.fee = 3000;
        vm.expectRevert(TicketHook.NotDynamicFee.selector);
        hook.registerEvent(k, _cfg(cap));
    }

    function test_Admin_RegisterEvent_QuoteMismatch() public {
        // Neither currency is the quote.
        (Currency a, Currency b) = _sort(currency0, other);
        PoolKey memory k = PoolKey(a, b, DYNAMIC, 60, hook);
        vm.expectRevert(TicketHook.QuoteMismatch.selector);
        hook.registerEvent(k, _cfg(cap));

        // Both currencies are the quote. The PoolManager can never initialize such a pool, but registerEvent
        // takes an arbitrary calldata key, and this is the only input that separates `q0 != q1` from `q0 || q1`.
        PoolKey memory both = PoolKey(currency1, currency1, DYNAMIC, 60, hook);
        vm.expectRevert(TicketHook.QuoteMismatch.selector);
        hook.registerEvent(both, _cfg(cap));
    }

    function test_Admin_RegisterEvent_AlreadyRegistered() public {
        vm.expectRevert(TicketHook.AlreadyRegistered.selector);
        hook.registerEvent(key, _cfg(cap));
    }

    /// @dev Dedicated pin for the XOR in `_pairsQuote`. Under a `q0 || q1` regression registerEvent would store
    ///      the config, so the state assertion catches it as well.
    function test_Admin_RegisterEvent_QuoteMismatch_BothQuote() public {
        PoolKey memory k = PoolKey(currency1, currency1, DYNAMIC, 60, hook);

        vm.expectRevert(TicketHook.QuoteMismatch.selector);
        hook.registerEvent(k, _cfg(cap));
        assertFalse(hook.getEvent(k.toId()).active);
    }

    function _expectInvalidConfig(TicketHook.EventConfig memory cfg) internal {
        vm.expectRevert(TicketHook.InvalidConfig.selector);
        hook.registerEvent(_freshKey(), cfg);
    }

    function test_Admin_RegisterEvent_InvalidConfig_Inactive() public {
        TicketHook.EventConfig memory cfg = _cfg(cap);
        cfg.active = false;
        _expectInvalidConfig(cfg);
    }

    function test_Admin_RegisterEvent_InvalidConfig_ZeroOrganizer() public {
        TicketHook.EventConfig memory cfg = _cfg(cap);
        cfg.organizer = address(0);
        _expectInvalidConfig(cfg);
    }

    function test_Admin_RegisterEvent_InvalidConfig_SaleOpenNotBeforeEventStart() public {
        TicketHook.EventConfig memory cfg = _cfg(cap);
        cfg.saleOpen = cfg.eventStart;
        _expectInvalidConfig(cfg);
        cfg.saleOpen = cfg.eventStart + 1;
        _expectInvalidConfig(cfg);
    }

    function test_Admin_RegisterEvent_InvalidConfig_EventStartNotInFuture() public {
        TicketHook.EventConfig memory cfg = _cfg(cap);
        cfg.eventStart = uint64(block.timestamp);
        cfg.saleOpen = cfg.eventStart - 1;
        _expectInvalidConfig(cfg);
        // Strictly in the past (block.timestamp starts at 1, so warp forward to express it).
        vm.warp(1000);
        cfg.eventStart = 500;
        cfg.saleOpen = 100;
        _expectInvalidConfig(cfg);
        // eventStart == block.timestamp + 1 is the first accepted value.
        cfg.eventStart = uint64(block.timestamp + 1);
        cfg.saleOpen = cfg.eventStart - 1;
        hook.registerEvent(_freshKey(), cfg);
        assertTrue(hook.getEvent(_freshKey().toId()).active);
    }

    function test_Admin_RegisterEvent_InvalidConfig_CapTooLow() public {
        TicketHook.EventConfig memory cfg = _cfg(TickMath.MIN_SQRT_PRICE);
        _expectInvalidConfig(cfg);
        cfg.capSqrtPriceX96 = 0;
        _expectInvalidConfig(cfg);
    }

    function test_Admin_RegisterEvent_InvalidConfig_CapTooHigh() public {
        TicketHook.EventConfig memory cfg = _cfg(TickMath.MAX_SQRT_PRICE);
        _expectInvalidConfig(cfg);
        cfg.capSqrtPriceX96 = type(uint160).max;
        _expectInvalidConfig(cfg);
    }

    function test_Admin_RegisterEvent_AcceptsCapJustInsideBounds() public {
        // Uninitialized keys, so the on-chain price guard is skipped and only the bounds check is exercised.
        PoolKey memory k1 = _freshKey();
        hook.registerEvent(k1, _cfg(TickMath.MIN_SQRT_PRICE + 1));
        assertEq(hook.getEvent(k1.toId()).capSqrtPriceX96, TickMath.MIN_SQRT_PRICE + 1);

        PoolKey memory k2 = PoolKey(currency0, currency1, DYNAMIC, 180, hook);
        hook.registerEvent(k2, _cfg(TickMath.MAX_SQRT_PRICE - 1));
        assertEq(hook.getEvent(k2.toId()).capSqrtPriceX96, TickMath.MAX_SQRT_PRICE - 1);
    }

    function test_Admin_RegisterEvent_InvalidConfig_BaseFeeMax() public {
        TicketHook.EventConfig memory cfg = _cfg(cap);
        cfg.baseFee = LPFeeLibrary.MAX_LP_FEE;
        _expectInvalidConfig(cfg);
    }

    function test_Admin_RegisterEvent_InvalidConfig_ScalpFeeMax() public {
        TicketHook.EventConfig memory cfg = _cfg(cap);
        cfg.scalpFee = LPFeeLibrary.MAX_LP_FEE;
        _expectInvalidConfig(cfg);
    }

    function test_Admin_RegisterEvent_AcceptsFeesJustBelowMax() public {
        TicketHook.EventConfig memory cfg = _cfg(cap);
        cfg.baseFee = LPFeeLibrary.MAX_LP_FEE - 1;
        cfg.scalpFee = LPFeeLibrary.MAX_LP_FEE - 1;
        PoolKey memory k = _freshKey();
        hook.registerEvent(k, cfg);
        TicketHook.EventConfig memory ev = hook.getEvent(k.toId());
        assertTrue(ev.active);
        assertEq(ev.baseFee, LPFeeLibrary.MAX_LP_FEE - 1);
        assertEq(ev.scalpFee, LPFeeLibrary.MAX_LP_FEE - 1);
    }

    function test_Admin_RegisterEvent_EmitsEventRegistered() public {
        PoolKey memory k = _freshKey();
        // A presale config, so the event data carries non-zero presaleUntil and presaleMinPoints too.
        TicketHook.EventConfig memory cfg = _presaleCfg(cap, saleOpen + 2 hours);
        vm.expectEmit(true, false, false, true, address(hook));
        emit TicketHook.EventRegistered(k.toId(), cfg);
        hook.registerEvent(k, cfg);
        TicketHook.EventConfig memory ev = hook.getEvent(k.toId());
        assertEq(ev.presaleUntil, saleOpen + 2 hours);
        assertEq(ev.presaleMinPoints, PRESALE_MIN_POINTS);
    }

    function test_Admin_GetEvent_StoresConfig() public view {
        TicketHook.EventConfig memory ev = hook.getEvent(poolId);
        assertEq(ev.saleOpen, saleOpen);
        assertEq(ev.eventStart, eventStart);
        assertEq(ev.capSqrtPriceX96, cap);
        assertEq(ev.baseFee, BASE_FEE);
        assertEq(ev.scalpFee, SCALP_FEE);
        assertEq(ev.organizer, organizer);
        assertTrue(ev.active);
        assertEq(ev.presaleUntil, 0);
        assertEq(ev.presaleMinPoints, 0);

        TicketHook.EventConfig memory none = hook.getEvent(unregId);
        assertFalse(none.active);
        assertEq(none.saleOpen, 0);
        assertEq(none.eventStart, 0);
        assertEq(none.capSqrtPriceX96, 0);
        assertEq(none.organizer, address(0));
        assertEq(none.presaleUntil, 0);
        assertEq(none.presaleMinPoints, 0);
    }

    /// @dev Pins the ABI layout of EventConfig: presaleUntil and presaleMinPoints sit at the END, after `active`.
    ///      Struct literals, `getEvent` field reads and `emit EventRegistered(id, cfg)` are all order-agnostic, so
    ///      only literal selectors, signatures and hand-built encodings catch a reordering.
    function test_Admin_EventConfig_AbiLayoutPinned() public {
        assertEq(
            TicketHook.registerEvent.selector,
            bytes4(
                keccak256(
                    "registerEvent((address,address,uint24,int24,address),(uint64,uint64,uint160,uint24,uint24,address,bool,uint64,uint256))"
                )
            )
        );

        // Non-zero values in every field, so a swapped pair of fields changes the bytes.
        PoolKey memory k = _freshKey();
        uint64 until = saleOpen + 2 hours;
        bytes memory expected =
            abi.encode(saleOpen, eventStart, cap, BASE_FEE, SCALP_FEE, organizer, true, until, PRESALE_MIN_POINTS);

        vm.recordLogs();
        hook.registerEvent(k, _presaleCfg(cap, until));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(hook));
        assertEq(
            logs[0].topics[0],
            keccak256("EventRegistered(bytes32,(uint64,uint64,uint160,uint24,uint24,address,bool,uint64,uint256))")
        );
        assertEq(logs[0].topics[1], PoolId.unwrap(k.toId()));
        assertEq(logs[0].data, expected);

        assertEq(abi.encode(hook.getEvent(k.toId())), expected);
    }

    function test_Admin_Ownable2Step_Transfer() public {
        address newOwner = makeAddr("newOwner");

        hook.transferOwnership(newOwner);
        // Two-step: nothing changes until the new owner accepts.
        assertEq(hook.owner(), address(this));
        assertEq(hook.pendingOwner(), newOwner);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        hook.acceptOwnership();

        vm.prank(newOwner);
        hook.acceptOwnership();
        assertEq(hook.owner(), newOwner);
        assertEq(hook.pendingOwner(), address(0));

        PoolKey memory k = _freshKey();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        hook.registerEvent(k, _cfg(cap));

        vm.prank(newOwner);
        hook.registerEvent(k, _cfg(cap));
        assertTrue(hook.getEvent(k.toId()).active);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 9. TicketTier / SeatNFT redemption
    // ------------------------------------------------------------------------------------------------------------

    function test_Redeem_TierDeployState() public {
        TicketTier tier = _newTier();
        SeatNFT seat = tier.seat();

        assertEq(tier.name(), "TIX Cup GA");
        assertEq(tier.symbol(), "TIXGA");
        assertEq(tier.decimals(), 18);
        assertEq(tier.TICKET(), 1e18);
        assertEq(tier.totalSupply(), 1000e18);
        assertEq(tier.balanceOf(organizer), 1000e18);
        assertEq(tier.organizer(), organizer);

        assertEq(seat.name(), "TIX Cup Seat");
        assertEq(seat.symbol(), "SEAT");
        assertEq(seat.minter(), address(tier));
        assertEq(seat.nextId(), 1);
    }

    function test_Redeem_BurnsTicketMintsSeat() public {
        TicketTier tier = _newTier();
        SeatNFT seat = tier.seat();

        vm.prank(organizer);
        assertTrue(tier.transfer(alice, 1e18));
        assertEq(tier.balanceOf(alice), 1e18);

        vm.expectEmit(true, true, false, true, address(seat));
        emit SeatNFT.SeatMinted(alice, 1);
        vm.expectEmit(true, true, false, true, address(tier));
        emit TicketTier.Redeemed(alice, 1);
        vm.prank(alice);
        uint256 tokenId = tier.redeem();

        assertEq(tokenId, 1);
        assertEq(tier.balanceOf(alice), 0);
        assertEq(tier.totalSupply(), 999e18);
        assertEq(tier.balanceOf(organizer), 999e18);
        assertEq(seat.ownerOf(1), alice);
        assertEq(seat.balanceOf(alice), 1);
        assertEq(seat.nextId(), 2);
        assertEq(seat.tokenURI(1), "https://example.com/seat/1");
    }

    function test_Redeem_SecondRedeemInsufficientBalance() public {
        TicketTier tier = _newTier();
        vm.prank(organizer);
        assertTrue(tier.transfer(alice, 1e18));

        vm.startPrank(alice);
        tier.redeem();
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 0, 1e18));
        tier.redeem();
        vm.stopPrank();

        // Partial tickets cannot be redeemed either.
        vm.prank(organizer);
        assertTrue(tier.transfer(bob, 1e18 - 1));
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 1e18 - 1, 1e18));
        vm.prank(bob);
        tier.redeem();
    }

    function test_Redeem_SequentialIds() public {
        TicketTier tier = _newTier();
        SeatNFT seat = tier.seat();

        vm.startPrank(organizer);
        assertTrue(tier.transfer(alice, 1e18));
        assertTrue(tier.transfer(bob, 2e18));
        vm.stopPrank();

        vm.prank(alice);
        assertEq(tier.redeem(), 1);

        vm.startPrank(bob);
        assertEq(tier.redeem(), 2);
        assertEq(tier.redeem(), 3);
        vm.stopPrank();

        assertEq(tier.balanceOf(bob), 0);
        assertEq(seat.ownerOf(2), bob);
        assertEq(seat.ownerOf(3), bob);
        assertEq(seat.balanceOf(bob), 2);
        assertEq(seat.nextId(), 4);
        assertEq(tier.totalSupply(), 997e18);
        assertEq(seat.tokenURI(3), "https://example.com/seat/3");
    }

    /// @dev Pins SeatNFT.mint's use of _safeMint: a contract holder that does not implement onERC721Received
    ///      cannot redeem, and the whole redeem (burn included) rolls back. A switch to _mint would pass silently.
    function test_Redeem_ContractWithoutReceiverReverts() public {
        TicketTier tier = _newTier();
        SeatNFT seat = tier.seat();
        // Any contract without onERC721Received and without a fallback works as the non-receiver.
        address rcv = address(new SeatNFT("r", "r", "r", address(1)));

        vm.prank(organizer);
        assertTrue(tier.transfer(rcv, 1e18));

        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidReceiver.selector, rcv));
        vm.prank(rcv);
        tier.redeem();

        // Nothing was burned or minted.
        assertEq(tier.balanceOf(rcv), 1e18);
        assertEq(tier.totalSupply(), 1000e18);
        assertEq(seat.nextId(), 1);
        assertEq(seat.balanceOf(rcv), 0);
    }

    function test_Redeem_SeatMintOnlyMinter() public {
        TicketTier tier = _newTier();
        SeatNFT seat = tier.seat();

        vm.expectRevert(SeatNFT.NotMinter.selector);
        vm.prank(bob);
        seat.mint(bob);

        vm.expectRevert(SeatNFT.NotMinter.selector);
        seat.mint(bob);

        assertEq(seat.nextId(), 1);
        assertEq(seat.balanceOf(bob), 0);
    }

    function test_Redeem_ConstructorReverts() public {
        vm.expectRevert(TicketTier.ZeroOrganizer.selector);
        new TicketTier("TIX Cup GA", "TIXGA", address(0), 1000, "TIX Cup Seat", "SEAT", "https://example.com/seat/");

        vm.expectRevert(TicketTier.ZeroSupply.selector);
        new TicketTier("TIX Cup GA", "TIXGA", organizer, 0, "TIX Cup Seat", "SEAT", "https://example.com/seat/");

        vm.expectRevert(SeatNFT.ZeroMinter.selector);
        new SeatNFT("TIX Cup Seat", "SEAT", "https://example.com/seat/", address(0));
    }

    // ------------------------------------------------------------------------------------------------------------
    // 10. Hook address flags (why the deploy script must mine a salt)
    // ------------------------------------------------------------------------------------------------------------

    /// @dev Run the hook's initcode at `where` the same way deployCodeTo does, returning the raw outcome.
    function _tryDeployHookAt(address where) internal returns (bool ok, bytes memory ret) {
        bytes memory initcode =
            abi.encodePacked(vm.getCode("TicketHook.sol:TicketHook"), abi.encode(manager, currency1, address(this)));
        vm.etch(where, initcode);
        (ok, ret) = where.call("");
    }

    function test_HookAddress_MissingFlagReverts() public {
        // BEFORE_INITIALIZE missing.
        address bad = address(uint160(Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG) | (uint160(0x6666) << 144));
        (bool ok, bytes memory ret) = _tryDeployHookAt(bad);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(Hooks.HookAddressNotValid.selector, bad));
    }

    function test_HookAddress_ExtraFlagReverts() public {
        address bad = address(HOOK_FLAGS | Hooks.AFTER_INITIALIZE_FLAG | (uint160(0x7777) << 144));
        (bool ok, bytes memory ret) = _tryDeployHookAt(bad);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(Hooks.HookAddressNotValid.selector, bad));
    }

    function test_HookAddress_NoFlagsReverts() public {
        address bad = address(uint160(0x8888) << 144);
        (bool ok, bytes memory ret) = _tryDeployHookAt(bad);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(Hooks.HookAddressNotValid.selector, bad));
    }

    function test_HookAddress_CorrectFlagsDeploy() public {
        address good = address(HOOK_FLAGS | (uint160(0x9999) << 144));
        (bool ok, bytes memory ret) = _tryDeployHookAt(good);
        assertTrue(ok);
        assertGt(ret.length, 0);
    }
}
