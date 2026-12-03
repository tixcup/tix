// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {V4Swapper} from "../../src/tokenomics/V4Swapper.sol";
import {BuybackBurner} from "../../src/tokenomics/BuybackBurner.sol";

/// @title BuybackBurnerTest
/// @notice Permissionless buybacks (cadence, chunk sizing, bounty), owner milestones, timelock and proposal expiry,
///         and the absence of any owner escape hatch.
contract BuybackBurnerTest is Test, Deployers {
    int24 internal constant TICK_SPACING = 60;
    uint24 internal constant FEE = 3000;
    int256 internal constant LIQUIDITY = 1e25;
    uint256 internal constant START = 1_760_000_000;
    uint256 internal constant MIN_CHUNK = 100e18;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    Currency internal usdg;
    Currency internal tix;
    PoolKey internal poolKey;

    BuybackBurner internal burner;
    address internal owner;
    address internal alice;

    error EventNotFound();

    function setUp() public {
        vm.warp(START);
        deployFreshManagerAndRouters();
        usdg = deployMintAndApproveCurrency();
        tix = deployMintAndApproveCurrency();

        owner = makeAddr("owner");
        alice = makeAddr("alice");

        poolKey = _key(usdg, tix);
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(poolKey, ModifyLiquidityParams(-6000, 6000, LIQUIDITY, 0), ZERO_BYTES);

        burner = _deploy();
        _setRoute(burner, poolKey, 0);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------------------------------------------

    function _key(Currency a, Currency b) internal pure returns (PoolKey memory k) {
        (Currency c0, Currency c1) = a < b ? (a, b) : (b, a);
        k = PoolKey(c0, c1, FEE, TICK_SPACING, IHooks(address(0)));
    }

    function _table() internal pure returns (BuybackBurner.Milestone[] memory t) {
        t = new BuybackBurner.Milestone[](2);
        t[0] = BuybackBurner.Milestone({holderCount: 40, amountQuote: 500e18, done: false});
        t[1] = BuybackBurner.Milestone({holderCount: 100, amountQuote: 1_000e18, done: false});
    }

    function _deploy() internal returns (BuybackBurner b) {
        b = new BuybackBurner(manager, Currency.unwrap(usdg), Currency.unwrap(tix), MIN_CHUNK, owner, _table());
    }

    function _route(PoolKey memory k, uint256 maxIn) internal pure returns (V4Swapper.Route memory) {
        return V4Swapper.Route({key: k, active: true, maxIn: maxIn});
    }

    /// @dev Propose as owner, wait out the timelock, execute as anyone.
    function _setRoute(BuybackBurner b, PoolKey memory k, uint256 maxIn) internal {
        bytes32 slot = b.ROUTE_QUOTE_TO_TIX();
        vm.prank(owner);
        b.proposeRoute(slot, _route(k, maxIn));
        vm.warp(block.timestamp + b.ROUTE_DELAY());
        b.executeRoute(slot);
    }

    function _fund(BuybackBurner b, uint256 amount) internal {
        MockERC20(Currency.unwrap(usdg)).mint(address(b), amount);
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return c.balanceOf(who);
    }

    /// @dev Decode the last `Buyback` event emitted by `burner` since `vm.recordLogs()`, and check that a `Burn`
    ///      event with the same amount was emitted alongside it.
    function _lastBuyback() internal returns (address caller, uint256 quoteIn, uint256 tixOut, uint256 bounty) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawBurn;
        uint256 burnAmount;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(burner)) continue;
            if (logs[i].topics[0] == BuybackBurner.Burn.selector) {
                sawBurn = true;
                burnAmount = abi.decode(logs[i].data, (uint256));
            } else if (logs[i].topics[0] == BuybackBurner.Buyback.selector) {
                caller = address(uint160(uint256(logs[i].topics[1])));
                (quoteIn, tixOut, bounty) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                assertTrue(sawBurn);
                assertEq(burnAmount, tixOut);
                return (caller, quoteIn, tixOut, bounty);
            }
        }
        revert EventNotFound();
    }

    // ------------------------------------------------------------------------------------------------------------
    // 1. execute buys and burns, cadence
    // ------------------------------------------------------------------------------------------------------------

    function test_ExecuteBuysAndBurns() public {
        _fund(burner, 10_000e18);
        assertEq(burner.nextExecutionAt(), 6 hours);

        vm.recordLogs();
        vm.prank(alice);
        burner.execute();
        (address caller, uint256 quoteIn, uint256 tixOut, uint256 bounty) = _lastBuyback();

        assertEq(caller, alice);
        assertEq(bounty, 10e18);
        assertEq(quoteIn, 1_990e18);
        assertEq(_bal(usdg, alice), 10e18);
        assertEq(_bal(usdg, address(burner)), 8_000e18);
        // 1_990 USDG into a deep 1:1 pool at 0.30% fee: a little under 1_990 TIX, and never below 99% of it.
        assertGt(tixOut, 1_970.1e18);
        assertLt(tixOut, 1_990e18);
        assertEq(_bal(tix, DEAD), tixOut);
        assertEq(burner.totalBurned(), tixOut);
        assertEq(_bal(tix, address(burner)), 0);
        assertEq(burner.lastExecution(), block.timestamp);

        uint256 nextAllowed = block.timestamp + 6 hours;
        assertEq(burner.nextExecutionAt(), nextAllowed);
        vm.expectRevert(abi.encodeWithSelector(BuybackBurner.TooSoon.selector, nextAllowed));
        vm.prank(alice);
        burner.execute();

        vm.warp(nextAllowed - 1);
        vm.expectRevert(abi.encodeWithSelector(BuybackBurner.TooSoon.selector, nextAllowed));
        vm.prank(alice);
        burner.execute();

        vm.warp(nextAllowed);
        vm.prank(alice);
        burner.execute();
        // 20% of the new 8_000e18 balance.
        assertEq(_bal(usdg, address(burner)), 6_400e18);
        assertEq(_bal(usdg, alice), 18e18);
        assertEq(burner.totalBurned(), _bal(tix, DEAD));
        assertGt(burner.totalBurned(), tixOut);
    }

    function test_ExecuteEmitsBurnAndBuyback() public {
        _fund(burner, 10_000e18);
        // Amounts from a dry run on identical state, then replayed with exact event expectations.
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        burner.execute();
        uint256 expectedOut = burner.totalBurned();
        assertTrue(vm.revertToState(snap));

        vm.expectEmit(address(burner));
        emit BuybackBurner.Burn(expectedOut);
        vm.expectEmit(address(burner));
        emit BuybackBurner.Buyback(alice, 1_990e18, expectedOut, 10e18);
        vm.prank(alice);
        burner.execute();
    }

    // ------------------------------------------------------------------------------------------------------------
    // 2. minChunk floor
    // ------------------------------------------------------------------------------------------------------------

    function test_MinChunkFloor() public {
        // Balance below 5x minChunk: 20% (60e18) is under the floor, so spend = min(300e18, 100e18) = 100e18.
        _fund(burner, 300e18);
        vm.prank(alice);
        burner.execute();
        assertEq(_bal(usdg, address(burner)), 200e18);
        assertEq(_bal(usdg, alice), 0.5e18);

        // Balance below minChunk: spend the whole balance.
        BuybackBurner small = _deploy();
        _setRoute(small, poolKey, 0);
        _fund(small, 50e18);
        vm.prank(alice);
        small.execute();
        assertEq(_bal(usdg, address(small)), 0);
        assertEq(_bal(usdg, alice), 0.5e18 + 0.25e18);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 3. route maxIn caps spend
    // ------------------------------------------------------------------------------------------------------------

    function test_MaxInCapsSpend() public {
        _setRoute(burner, poolKey, 500e18);
        _fund(burner, 10_000e18);

        vm.recordLogs();
        vm.prank(alice);
        burner.execute();
        (, uint256 quoteIn,, uint256 bounty) = _lastBuyback();

        assertEq(bounty, 2.5e18);
        assertEq(quoteIn, 497.5e18);
        assertEq(_bal(usdg, address(burner)), 9_500e18);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 4. NothingToBuy / RouteMissing
    // ------------------------------------------------------------------------------------------------------------

    function test_RevertNothingToBuy() public {
        vm.expectRevert(BuybackBurner.NothingToBuy.selector);
        burner.execute();
    }

    function test_RevertRouteMissing() public {
        BuybackBurner noRoute = _deploy();
        _fund(noRoute, 1_000e18);
        vm.expectRevert(V4Swapper.RouteMissing.selector);
        noRoute.execute();

        vm.expectRevert(V4Swapper.RouteMissing.selector);
        vm.prank(owner);
        noRoute.triggerMilestone(0);
        assertEq(_bal(usdg, address(noRoute)), 1_000e18);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 5. Milestones
    // ------------------------------------------------------------------------------------------------------------

    function test_MilestoneTable() public view {
        assertEq(burner.milestoneCount(), 2);
        BuybackBurner.Milestone memory m0 = burner.milestones(0);
        assertEq(m0.holderCount, 40);
        assertEq(m0.amountQuote, 500e18);
        assertFalse(m0.done);
        BuybackBurner.Milestone memory m1 = burner.milestones(1);
        assertEq(m1.holderCount, 100);
        assertEq(m1.amountQuote, 1_000e18);
        assertFalse(m1.done);
    }

    function test_Milestone_OnlyOwner() public {
        _fund(burner, 10_000e18);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        burner.triggerMilestone(0);
    }

    function test_Milestone_TriggerOnceExactAmount() public {
        _fund(burner, 10_000e18);

        uint256 snap = vm.snapshotState();
        vm.prank(owner);
        burner.triggerMilestone(0);
        uint256 expectedOut = burner.totalBurned();
        assertTrue(vm.revertToState(snap));
        assertGt(expectedOut, 0);

        vm.expectEmit(address(burner));
        emit BuybackBurner.Burn(expectedOut);
        vm.expectEmit(address(burner));
        emit BuybackBurner.MilestoneBurn(0, 40, 500e18, expectedOut);
        vm.prank(owner);
        burner.triggerMilestone(0);

        // Exactly amountQuote spent, no bounty, TIX at DEAD, flag set.
        assertEq(_bal(usdg, address(burner)), 9_500e18);
        assertEq(_bal(usdg, owner), 0);
        assertEq(_bal(tix, DEAD), expectedOut);
        assertEq(burner.totalBurned(), expectedOut);
        assertTrue(burner.milestones(0).done);
        assertFalse(burner.milestones(1).done);
        // Milestones do not touch the execute cadence.
        assertEq(burner.lastExecution(), 0);

        vm.expectRevert(BuybackBurner.MilestoneDone.selector);
        vm.prank(owner);
        burner.triggerMilestone(0);
    }

    function test_Milestone_InsufficientFundsChangesNothing() public {
        _fund(burner, 600e18);
        uint256 deadBefore = _bal(tix, DEAD);
        vm.expectRevert(abi.encodeWithSelector(BuybackBurner.InsufficientFunds.selector, 600e18, 1_000e18));
        vm.prank(owner);
        burner.triggerMilestone(1);
        assertEq(_bal(usdg, address(burner)), 600e18);
        assertEq(_bal(usdg, owner), 0);
        assertEq(_bal(tix, DEAD), deadBefore);
        assertEq(burner.totalBurned(), 0);
        assertFalse(burner.milestones(1).done);
    }

    function test_Milestone_ExactBalanceSucceeds() public {
        // Balance exactly equal to amountQuote: `bal < amountQuote` is false, so the milestone fires and drains it.
        _fund(burner, 500e18);
        vm.prank(owner);
        burner.triggerMilestone(0);
        assertEq(_bal(usdg, address(burner)), 0);
        assertEq(_bal(usdg, owner), 0);
        assertTrue(burner.milestones(0).done);
        assertGt(_bal(tix, DEAD), 0);
        assertEq(burner.totalBurned(), _bal(tix, DEAD));
    }

    function test_Milestone_OneWeiShortReverts() public {
        _fund(burner, 500e18 - 1);
        vm.expectRevert(abi.encodeWithSelector(BuybackBurner.InsufficientFunds.selector, 500e18 - 1, 500e18));
        vm.prank(owner);
        burner.triggerMilestone(0);
        assertEq(_bal(usdg, address(burner)), 500e18 - 1);
        assertFalse(burner.milestones(0).done);
        assertEq(burner.totalBurned(), 0);
    }

    function test_Milestone_IgnoresInterval() public {
        _fund(burner, 10_000e18);
        vm.prank(alice);
        burner.execute();
        uint256 afterExecute = _bal(usdg, address(burner));

        // Immediately after an execute, a milestone still fires; a second execute would be TooSoon.
        vm.prank(owner);
        burner.triggerMilestone(1);
        assertEq(_bal(usdg, address(burner)), afterExecute - 1_000e18);
        assertTrue(burner.milestones(1).done);

        vm.expectRevert(abi.encodeWithSelector(BuybackBurner.TooSoon.selector, block.timestamp + 6 hours));
        vm.prank(alice);
        burner.execute();
    }

    function test_Milestone_AfterRenounceReverts() public {
        _fund(burner, 10_000e18);
        vm.prank(owner);
        burner.renounceOwnership();
        assertEq(burner.owner(), address(0));

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vm.prank(owner);
        burner.triggerMilestone(0);

        // Routes are frozen too; permissionless execute keeps working.
        bytes32 slot = burner.ROUTE_QUOTE_TO_TIX();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vm.prank(owner);
        burner.proposeRoute(slot, _route(poolKey, 1e18));
        vm.prank(alice);
        burner.execute();
        assertEq(_bal(usdg, address(burner)), 8_000e18);
    }

    function test_Milestone_OutOfRange() public {
        _fund(burner, 10_000e18);
        vm.expectRevert(BuybackBurner.InvalidMilestone.selector);
        vm.prank(owner);
        burner.triggerMilestone(2);
        vm.expectRevert(BuybackBurner.InvalidMilestone.selector);
        burner.milestones(2);
    }

    function test_Milestone_ExceedsMaxInReverts() public {
        _setRoute(burner, poolKey, 400e18);
        _fund(burner, 10_000e18);
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.ExceedsMaxIn.selector, 500e18, 400e18));
        vm.prank(owner);
        burner.triggerMilestone(0);
    }

    function test_RevertConstructor() public {
        BuybackBurner.Milestone[] memory bad = _table();
        bad[1].amountQuote = 0;
        vm.expectRevert(BuybackBurner.InvalidMilestone.selector);
        new BuybackBurner(manager, Currency.unwrap(usdg), Currency.unwrap(tix), MIN_CHUNK, owner, bad);

        vm.expectRevert(V4Swapper.ZeroAddress.selector);
        new BuybackBurner(manager, address(0), Currency.unwrap(tix), MIN_CHUNK, owner, _table());
        vm.expectRevert(V4Swapper.ZeroAddress.selector);
        new BuybackBurner(manager, Currency.unwrap(usdg), address(0), MIN_CHUNK, owner, _table());

        // `done` flags in the input table are ignored.
        BuybackBurner.Milestone[] memory preDone = _table();
        preDone[0].done = true;
        BuybackBurner b = new BuybackBurner(manager, Currency.unwrap(usdg), Currency.unwrap(tix), 0, owner, preDone);
        assertFalse(b.milestones(0).done);
        assertEq(b.minChunk(), 0);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 6. Timelock
    // ------------------------------------------------------------------------------------------------------------

    function test_Timelock_EtaBoundary() public {
        bytes32 slot = burner.ROUTE_QUOTE_TO_TIX();
        V4Swapper.Route memory r = _route(poolKey, 123e18);
        uint64 eta = uint64(block.timestamp + 24 hours);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        burner.proposeRoute(slot, r);

        vm.prank(owner);
        burner.proposeRoute(slot, r);
        assertEq(burner.pending(slot).eta, eta);
        assertEq(burner.routes(slot).maxIn, 0);

        vm.warp(eta - 1);
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.TimelockNotReady.selector, eta));
        burner.executeRoute(slot);

        vm.warp(eta);
        vm.prank(alice);
        burner.executeRoute(slot);
        assertEq(burner.routes(slot).maxIn, 123e18);
        assertEq(burner.pending(slot).eta, 0);

        vm.prank(owner);
        burner.proposeRoute(slot, r);
        vm.prank(owner);
        burner.cancelRoute(slot);
        vm.warp(block.timestamp + 24 hours);
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.NoPendingRoute.selector, slot));
        burner.executeRoute(slot);
    }

    function test_Timelock_ProposalExpires() public {
        bytes32 slot = burner.ROUTE_QUOTE_TO_TIX();
        assertEq(burner.ROUTE_GRACE(), 7 days);

        // Executed on the last second of the grace window: installed.
        uint64 eta = uint64(block.timestamp + 24 hours);
        vm.prank(owner);
        burner.proposeRoute(slot, _route(poolKey, 11e18));
        assertEq(burner.pending(slot).eta, eta);
        vm.warp(eta + 7 days);
        vm.prank(alice);
        burner.executeRoute(slot);
        assertEq(burner.routes(slot).maxIn, 11e18);
        assertEq(burner.pending(slot).eta, 0);

        // One second past the window: dead. The proposal stays on record but can never be installed.
        uint64 eta2 = uint64(block.timestamp + 24 hours);
        vm.prank(owner);
        burner.proposeRoute(slot, _route(poolKey, 22e18));
        assertEq(burner.pending(slot).eta, eta2);
        vm.warp(eta2 + 7 days + 1);
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.ProposalExpired.selector, eta2));
        vm.prank(alice);
        burner.executeRoute(slot);
        assertEq(burner.routes(slot).maxIn, 11e18);
        assertEq(burner.pending(slot).eta, eta2);

        // Re-proposing restarts the clock and the fresh proposal installs normally.
        vm.prank(owner);
        burner.proposeRoute(slot, _route(poolKey, 22e18));
        vm.warp(block.timestamp + 24 hours);
        burner.executeRoute(slot);
        assertEq(burner.routes(slot).maxIn, 22e18);
    }

    function test_Timelock_InvalidRoute() public {
        Currency third = deployMintAndApproveCurrency();
        bytes32 slot = burner.ROUTE_QUOTE_TO_TIX();
        PoolKey memory wrongPair = _key(usdg, third);
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        burner.proposeRoute(slot, _route(wrongPair, 0));

        bytes32 bogus = keccak256("quote->dividend");
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.UnknownSlot.selector, bogus));
        vm.prank(owner);
        burner.proposeRoute(bogus, _route(poolKey, 0));
    }

    // ------------------------------------------------------------------------------------------------------------
    // 7. Forbidden surface
    // ------------------------------------------------------------------------------------------------------------

    function test_NoEscapeHatches() public {
        _fund(burner, 1e18);
        bytes[5] memory calls = [
            abi.encodeWithSignature("withdraw(address,uint256)", Currency.unwrap(usdg), 1e18),
            abi.encodeWithSignature("rescue(address)", Currency.unwrap(usdg)),
            abi.encodeWithSignature("sweep()"),
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("mint(address,uint256)", owner, 1e18)
        ];
        for (uint256 i = 0; i < calls.length; ++i) {
            vm.prank(owner);
            (bool ok,) = address(burner).call(calls[i]);
            assertFalse(ok);
        }
        // No receive/fallback either.
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        (bool sent,) = address(burner).call{value: 1}("");
        assertFalse(sent);
        assertEq(_bal(usdg, address(burner)), 1e18);
    }

    function test_RevertCallbackNotPoolManager() public {
        vm.expectRevert(V4Swapper.NotPoolManager.selector);
        burner.unlockCallback("");
    }

    // ------------------------------------------------------------------------------------------------------------
    // 8. Route slot constants
    // ------------------------------------------------------------------------------------------------------------

    function test_SlotConstants() public view {
        assertEq(burner.ROUTE_QUOTE_TO_TIX(), keccak256("quote->tix"));
    }
}
