// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TicketRouter} from "../src/TicketRouter.sol";
import {TicketHook} from "../src/TicketHook.sol";

/// @title TicketRouterTest
/// @notice Exact-input and exact-output swaps with slippage limits, settlement straight from and to the caller,
///         rejected inputs, and the hookData the router reports to a TicketHook pool.
contract TicketRouterTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;

    uint160 internal constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG
        | Hooks.AFTER_SWAP_FLAG;
    address internal constant HOOK_ADDR = address(HOOK_FLAGS | (uint160(0x4444) << 144));
    bytes32 internal constant TICKET_SWAP_SIG = keccak256("TicketSwap(bytes32,address,int128,int128)");

    TicketRouter internal router;
    address internal alice;
    address internal bob;

    function setUp() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        (key,) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        _addWideLiquidity(key);

        router = new TicketRouter(manager);
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        _fund(alice);
        _fund(bob);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------------------------------------------

    function _addWideLiquidity(PoolKey memory k) internal {
        modifyLiquidityRouter.modifyLiquidity(
            k, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e21, salt: 0}), ZERO_BYTES
        );
    }

    /// @dev Mint both tokens to `who` and approve only the router (never the v4 test routers).
    function _fund(address who) internal {
        MockERC20(Currency.unwrap(currency0)).mint(who, 1_000e18);
        MockERC20(Currency.unwrap(currency1)).mint(who, 1_000e18);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(router), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return MockERC20(Currency.unwrap(c)).balanceOf(who);
    }

    /// @dev The router keeps nothing: no ERC20 balance and no ERC6909 claims on either side.
    function _assertRouterEmpty() internal view {
        assertEq(_bal(currency0, address(router)), 0);
        assertEq(_bal(currency1, address(router)), 0);
        assertEq(manager.balanceOf(address(router), currency0.toId()), 0);
        assertEq(manager.balanceOf(address(router), currency1.toId()), 0);
    }

    /// @dev Magnitude of a signed delta. Widening to int256 first makes the negation and the final cast lossless.
    function _mag(int128 x) internal pure returns (uint256) {
        int256 w = int256(x);
        // Non-negative by construction on both branches, so the cast cannot change the value.
        // forge-lint: disable-next-line(unsafe-typecast)
        return w < 0 ? uint256(-w) : uint256(w);
    }

    /// @dev Exact bytes PoolManager reverts with when a hook call fails.
    function _wrapped(address target, bytes4 hookFn, bytes memory inner) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            target,
            hookFn,
            inner,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    // ------------------------------------------------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------------------------------------------------

    function test_Deploy_State() public view {
        assertEq(address(router.manager()), address(manager));
        _assertRouterEmpty();
    }

    /// @dev R1: exact output delivers exactly the requested tokens and pulls at most `limit`.
    function test_ExactOutputBuy() public {
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);

        vm.prank(alice);
        BalanceDelta d = router.swap(key, false, 1e18, MAX_PRICE_LIMIT, 1.01e18);
        assertEq(d.amount0(), 1e18);
        assertLt(d.amount1(), 0);
        uint256 paid = _mag(d.amount1());
        assertGt(paid, 1e18); // fee plus price impact
        assertLe(paid, 1.01e18);
        assertEq(_bal(currency0, alice), b0 + 1e18);
        assertEq(_bal(currency1, alice), b1 - paid);
        _assertRouterEmpty();
    }

    /// @dev R2: an exact-output limit one wei below the true cost reverts with the exact (actual, limit) pair.
    function test_ExactOutput_SlippageExceeded() public {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        BalanceDelta d = router.swap(key, false, 1e18, MAX_PRICE_LIMIT, type(uint256).max);
        uint256 paid = _mag(d.amount1());
        assertTrue(vm.revertToState(snap));

        vm.expectRevert(abi.encodeWithSelector(TicketRouter.SlippageExceeded.selector, paid, paid - 1));
        vm.prank(alice);
        router.swap(key, false, 1e18, MAX_PRICE_LIMIT, paid - 1);
        _assertRouterEmpty();

        // Exactly the true cost is accepted.
        vm.prank(alice);
        d = router.swap(key, false, 1e18, MAX_PRICE_LIMIT, paid);
        assertEq(_mag(d.amount1()), paid);
        _assertRouterEmpty();
    }

    /// @dev R3: exact input delivers at least the minimum; one wei above the true output reverts with exact args.
    function test_ExactInputSell() public {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        BalanceDelta d = router.swap(key, true, -1e18, MIN_PRICE_LIMIT, 0);
        assertEq(d.amount0(), -1e18);
        uint256 got = _mag(d.amount1());
        assertGt(got, 0.99e18);
        assertLt(got, 1e18);
        assertTrue(vm.revertToState(snap));

        vm.expectRevert(abi.encodeWithSelector(TicketRouter.SlippageExceeded.selector, got, got + 1));
        vm.prank(alice);
        router.swap(key, true, -1e18, MIN_PRICE_LIMIT, got + 1);

        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        vm.prank(alice);
        d = router.swap(key, true, -1e18, MIN_PRICE_LIMIT, got);
        assertEq(d.amount0(), -1e18);
        assertEq(_mag(d.amount1()), got);
        assertEq(_bal(currency0, alice), b0 - 1e18);
        assertEq(_bal(currency1, alice), b1 + got);
        _assertRouterEmpty();
    }

    /// @dev The other two direction/kind combinations, each with its limit binding: exact-input oneForZero and
    ///      exact-output zeroForOne.
    function test_OtherDirections() public {
        // Exact-input oneForZero: pay 1e18 currency1, receive at least `limit` currency0.
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        BalanceDelta d = router.swap(key, false, -1e18, MAX_PRICE_LIMIT, 0);
        uint256 got = _mag(d.amount0());
        assertTrue(vm.revertToState(snap));

        vm.expectRevert(abi.encodeWithSelector(TicketRouter.SlippageExceeded.selector, got, got + 1));
        vm.prank(alice);
        router.swap(key, false, -1e18, MAX_PRICE_LIMIT, got + 1);

        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        vm.prank(alice);
        d = router.swap(key, false, -1e18, MAX_PRICE_LIMIT, got);
        assertEq(d.amount1(), -1e18);
        assertEq(_mag(d.amount0()), got);
        assertEq(_bal(currency1, alice), b1 - 1e18);
        assertEq(_bal(currency0, alice), b0 + got);

        // Exact-output zeroForOne: receive 1e18 currency1, pay at most `limit` currency0.
        snap = vm.snapshotState();
        vm.prank(alice);
        d = router.swap(key, true, 1e18, MIN_PRICE_LIMIT, type(uint256).max);
        uint256 cost = _mag(d.amount0());
        assertTrue(vm.revertToState(snap));

        vm.expectRevert(abi.encodeWithSelector(TicketRouter.SlippageExceeded.selector, cost, cost - 1));
        vm.prank(alice);
        router.swap(key, true, 1e18, MIN_PRICE_LIMIT, cost - 1);

        b0 = _bal(currency0, alice);
        b1 = _bal(currency1, alice);
        vm.prank(alice);
        d = router.swap(key, true, 1e18, MIN_PRICE_LIMIT, cost);
        assertEq(d.amount1(), 1e18);
        assertEq(_mag(d.amount0()), cost);
        assertEq(_bal(currency1, alice), b1 + 1e18);
        assertEq(_bal(currency0, alice), b0 - cost);
        _assertRouterEmpty();
    }

    /// @dev The caller's sqrtPriceLimitX96 reaches the PoolManager unchanged. A limit ten ticks away stops the swap
    ///      exactly there in both directions and for both kinds: the unfilled remainder is neither pulled nor owed,
    ///      and `limit` is checked against what actually filled, not the nominal amount.
    function test_PriceLimit_PassedThrough_PartialFill() public {
        uint160 lim = TickMath.getSqrtPriceAtTick(10);
        uint256 snap = vm.snapshotState();

        // Exact input, oneForZero: alice offers 100e18 currency1 but the pool may only move up to tick 10.
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        vm.prank(alice);
        BalanceDelta d = router.swap(key, false, -100e18, lim, 0);
        (uint160 post,,,) = manager.getSlot0(key.toId());
        assertEq(post, lim);
        assertLt(d.amount1(), 0);
        assertGt(d.amount1(), -1e18); // only the part up to the limit was paid (about 0.5e18 of the 100e18)
        assertGt(d.amount0(), 0);
        uint256 paid = _mag(d.amount1());
        uint256 got = _mag(d.amount0());
        assertEq(_bal(currency1, alice), b1 - paid);
        assertEq(_bal(currency0, alice), b0 + got);
        _assertRouterEmpty();

        // The minimum-output check applies to the partial fill.
        assertTrue(vm.revertToState(snap));
        vm.expectRevert(abi.encodeWithSelector(TicketRouter.SlippageExceeded.selector, got, got + 1));
        vm.prank(alice);
        router.swap(key, false, -100e18, lim, got + 1);

        // Exact output, oneForZero: alice asks for 100e18 currency0 and receives only what the limit allows. The
        // same price move costs the same, so the fill matches the exact-input case above.
        assertTrue(vm.revertToState(snap));
        b0 = _bal(currency0, alice);
        b1 = _bal(currency1, alice);
        vm.prank(alice);
        d = router.swap(key, false, 100e18, lim, type(uint256).max);
        (post,,,) = manager.getSlot0(key.toId());
        assertEq(post, lim);
        assertLt(d.amount0(), 100e18); // shortfall: the request was not met
        assertEq(_mag(d.amount0()), got);
        assertEq(_mag(d.amount1()), paid);
        assertEq(_bal(currency0, alice), b0 + got);
        assertEq(_bal(currency1, alice), b1 - paid);
        _assertRouterEmpty();

        // The maximum-input check applies to what the partial fill actually cost.
        assertTrue(vm.revertToState(snap));
        vm.expectRevert(abi.encodeWithSelector(TicketRouter.SlippageExceeded.selector, paid, paid - 1));
        vm.prank(alice);
        router.swap(key, false, 100e18, lim, paid - 1);

        // Mirror: zeroForOne with a limit ten ticks below, exact input then exact output.
        assertTrue(vm.revertToState(snap));
        lim = TickMath.getSqrtPriceAtTick(-10);
        b0 = _bal(currency0, alice);
        b1 = _bal(currency1, alice);
        vm.prank(alice);
        d = router.swap(key, true, -100e18, lim, 0);
        (post,,,) = manager.getSlot0(key.toId());
        assertEq(post, lim);
        assertLt(d.amount0(), 0);
        assertGt(d.amount0(), -1e18);
        assertGt(d.amount1(), 0);
        assertEq(_bal(currency0, alice), b0 - _mag(d.amount0()));
        assertEq(_bal(currency1, alice), b1 + _mag(d.amount1()));
        _assertRouterEmpty();

        assertTrue(vm.revertToState(snap));
        vm.prank(alice);
        d = router.swap(key, true, 100e18, lim, type(uint256).max);
        (post,,,) = manager.getSlot0(key.toId());
        assertEq(post, lim);
        assertGt(d.amount1(), 0);
        assertLt(d.amount1(), 100e18);
        _assertRouterEmpty();
    }

    /// @dev R4: after a run of swaps by different callers nothing is left in the router.
    function test_RouterHoldsNothing() public {
        vm.prank(alice);
        router.swap(key, false, 5e18, MAX_PRICE_LIMIT, 6e18);
        vm.prank(bob);
        router.swap(key, true, -3e18, MIN_PRICE_LIMIT, 0);
        vm.prank(alice);
        router.swap(key, true, 2e18, MIN_PRICE_LIMIT, 3e18);
        vm.prank(bob);
        router.swap(key, false, -4e18, MAX_PRICE_LIMIT, 0);
        _assertRouterEmpty();
        assertEq(manager.currencyDelta(address(router), currency0), 0);
        assertEq(manager.currencyDelta(address(router), currency1), 0);
    }

    /// @dev Without an approval the router cannot pull the input, so the whole swap reverts.
    function test_NoApprovalReverts() public {
        address carol = makeAddr("carol");
        MockERC20(Currency.unwrap(currency1)).mint(carol, 10e18);
        vm.expectRevert();
        vm.prank(carol);
        router.swap(key, false, 1e18, MAX_PRICE_LIMIT, 2e18);
        _assertRouterEmpty();
    }

    /// @dev R5.
    function test_NativeNotSupported() public {
        PoolKey memory nativeKey = PoolKey(CurrencyLibrary.ADDRESS_ZERO, currency1, 3000, 60, IHooks(address(0)));
        vm.expectRevert(TicketRouter.NativeNotSupported.selector);
        router.swap(nativeKey, true, -1e18, MIN_PRICE_LIMIT, 0);

        // Checked on either side, even for a key the PoolManager could never initialize.
        PoolKey memory bad = PoolKey(currency0, CurrencyLibrary.ADDRESS_ZERO, 3000, 60, IHooks(address(0)));
        vm.expectRevert(TicketRouter.NativeNotSupported.selector);
        router.swap(bad, false, 1e18, MAX_PRICE_LIMIT, 1e18);
    }

    /// @dev R6.
    function test_CallbackOnlyManager() public {
        vm.expectRevert(TicketRouter.NotPoolManager.selector);
        router.unlockCallback("");

        vm.expectRevert(TicketRouter.NotPoolManager.selector);
        vm.prank(alice);
        router.unlockCallback(abi.encode(alice, key, 0, 0));
    }

    /// @dev R7.
    function test_InvalidAmount() public {
        vm.expectRevert(TicketRouter.InvalidAmount.selector);
        router.swap(key, true, 0, MIN_PRICE_LIMIT, 0);
        vm.expectRevert(TicketRouter.InvalidAmount.selector);
        vm.prank(alice);
        router.swap(key, false, 0, MAX_PRICE_LIMIT, type(uint256).max);
    }

    /// @dev R8: through a TicketHook event pool the hook sees `abi.encode(msg.sender)` and names the real caller;
    ///      hook reverts bubble through the router wrapped exactly as they do through PoolSwapTest.
    function test_HookSeesRealCaller() public {
        deployCodeTo("TicketHook.sol:TicketHook", abi.encode(manager, currency1, address(this)), HOOK_ADDR);
        TicketHook hook = TicketHook(HOOK_ADDR);
        PoolKey memory hk = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, hook);
        PoolId hid = hk.toId();
        manager.initialize(hk, SQRT_PRICE_1_1);
        _addWideLiquidity(hk);

        uint64 saleOpen = uint64(block.timestamp + 1 hours);
        uint64 eventStart = uint64(block.timestamp + 1 days);
        hook.registerEvent(
            hk,
            TicketHook.EventConfig({
                saleOpen: saleOpen,
                eventStart: eventStart,
                capSqrtPriceX96: TickMath.getSqrtPriceAtTick(4000),
                baseFee: 3000,
                scalpFee: 100_000,
                organizer: makeAddr("organizer"),
                active: true,
                presaleUntil: 0,
                presaleMinPoints: 0
            })
        );

        // Before the window: the hook's revert surfaces wrapped, and nothing moved.
        vm.expectRevert(
            _wrapped(
                address(hook),
                IHooks.beforeSwap.selector,
                abi.encodeWithSelector(TicketHook.TradingClosed.selector, saleOpen, eventStart)
            )
        );
        vm.prank(alice);
        router.swap(hk, false, 2e18, MAX_PRICE_LIMIT, 3e18);
        _assertRouterEmpty();

        vm.warp(saleOpen);
        vm.recordLogs();
        vm.prank(alice);
        BalanceDelta d = router.swap(hk, false, 2e18, MAX_PRICE_LIMIT, 3e18);
        assertEq(d.amount0(), 2e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == TICKET_SWAP_SIG) {
                assertEq(logs[i].topics[1], PoolId.unwrap(hid));
                assertEq(address(uint160(uint256(logs[i].topics[2]))), alice);
                (int128 a0, int128 a1) = abi.decode(logs[i].data, (int128, int128));
                assertEq(a0, d.amount0());
                assertEq(a1, d.amount1());
                found++;
            }
        }
        assertEq(found, 1);

        // A different caller is reported as itself.
        vm.expectEmit(true, true, false, false, address(hook));
        emit TicketHook.TicketSwap(hid, bob, 0, 0);
        vm.prank(bob);
        router.swap(hk, false, 1e18, MAX_PRICE_LIMIT, 2e18);
        _assertRouterEmpty();
    }
}
