// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {FanPoints} from "../src/FanPoints.sol";

/// @title FanPointsTest
/// @notice Coin-hour accrual from the checkpointed balance, floor rounding, reset on any decrease, third-party
///         syncs, view/checkpoint consistency, bounds and events.
contract FanPointsTest is Test {
    uint256 internal constant START = 1_760_000_000;
    uint256 internal constant POINT = 1e18 * 3600;

    MockERC20 internal tix;
    FanPoints internal points;
    address internal alice;
    address internal bob;
    address internal stranger;

    function setUp() public {
        vm.warp(START);
        tix = new MockERC20("TIX", "TIX", 18);
        points = new FanPoints(IERC20(address(tix)));
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        stranger = makeAddr("stranger");
    }

    function _sync(address who) internal {
        vm.prank(who);
        points.sync();
    }

    function _countResets(Vm.Log[] memory logs) internal view returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(points) && logs[i].topics[0] == FanPoints.Reset.selector) n++;
        }
    }

    function test_Deploy_State() public view {
        assertEq(address(points.token()), address(tix));
        // Literal: one 18-decimal coin for one hour. Deriving it from the contract would hide a constant change.
        assertEq(points.POINT(), 3600e18);
        assertEq(points.POINT(), POINT);
        FanPoints.Checkpoint memory cp = points.checkpointOf(alice);
        assertEq(cp.balance, 0);
        assertEq(cp.updatedAt, 0);
        assertEq(cp.accrued, 0);
        assertEq(points.rawOf(alice), 0);
        assertEq(points.pointsOf(alice), 0);
    }

    /// @dev F1: nothing accrues before the first sync, and the first sync is not retroactive.
    function test_NoAccrualBeforeFirstSync() public {
        tix.mint(alice, 10e18);
        vm.warp(START + 100 hours);
        assertEq(points.rawOf(alice), 0);
        assertEq(points.pointsOf(alice), 0);

        _sync(alice);
        assertEq(points.pointsOf(alice), 0);
        FanPoints.Checkpoint memory cp = points.checkpointOf(alice);
        assertEq(cp.balance, 10e18);
        assertEq(cp.updatedAt, START + 100 hours);
        assertEq(cp.accrued, 0);
    }

    /// @dev F2: 10 coins for 10 hours is exactly 100 points; partial coin-hours floor away (one coin for
    ///      59 minutes is 0, ten coins for 59 minutes is 9).
    function test_CoinHoursFloor() public {
        tix.mint(alice, 10e18);
        _sync(alice);
        tix.mint(bob, 1e18);
        _sync(bob);

        vm.warp(START + 59 minutes);
        assertEq(points.pointsOf(bob), 0);
        assertEq(points.pointsOf(alice), 9);
        vm.warp(START + 1 hours);
        assertEq(points.pointsOf(bob), 1);
        assertEq(points.pointsOf(alice), 10);
        vm.warp(START + 10 hours - 1);
        assertEq(points.pointsOf(alice), 99);
        vm.warp(START + 10 hours);
        assertEq(points.pointsOf(alice), 100);
        vm.warp(START + 10 hours + 59 minutes);
        assertEq(points.pointsOf(alice), 109);
        vm.warp(START + 11 hours);
        assertEq(points.pointsOf(alice), 110);
    }

    /// @dev F3: coins acquired after the last sync earn nothing until the next sync.
    function test_NewCoinsAccrueOnlyAfterSync() public {
        tix.mint(alice, 10e18);
        _sync(alice);
        tix.mint(alice, 90e18);
        assertEq(tix.balanceOf(alice), 100e18);

        vm.warp(START + 1 hours);
        assertEq(points.pointsOf(alice), 10);

        _sync(alice);
        assertEq(points.pointsOf(alice), 10);
        FanPoints.Checkpoint memory cp = points.checkpointOf(alice);
        assertEq(cp.balance, 100e18);
        assertEq(cp.accrued, 10e18 * 1 hours);

        vm.warp(START + 2 hours);
        assertEq(points.pointsOf(alice), 110);
    }

    /// @dev F4: one wei out zeroes the meter immediately; the next sync records the reset with exact arguments.
    function test_AnyDecreaseResets() public {
        tix.mint(alice, 10e18);
        _sync(alice);
        vm.warp(START + 10 hours);
        assertEq(points.pointsOf(alice), 100);

        vm.prank(alice);
        assertTrue(tix.transfer(bob, 1));
        assertEq(points.rawOf(alice), 0);
        assertEq(points.pointsOf(alice), 0);

        vm.expectEmit(true, false, false, true, address(points));
        emit FanPoints.Reset(alice, 10e18, 10e18 - 1);
        vm.expectEmit(true, false, false, true, address(points));
        emit FanPoints.Synced(alice, 10e18 - 1, 0);
        _sync(alice);
        FanPoints.Checkpoint memory cp = points.checkpointOf(alice);
        assertEq(cp.balance, 10e18 - 1);
        assertEq(cp.updatedAt, START + 10 hours);
        assertEq(cp.accrued, 0);
        assertEq(points.pointsOf(alice), 0);

        // Accrual restarts from the reduced balance: 9.99... coins need just over 10 hours for 100 points.
        vm.warp(START + 20 hours);
        assertEq(points.pointsOf(alice), 99);
        vm.warp(START + 20 hours + 1);
        assertEq(points.pointsOf(alice), 100);
    }

    /// @dev A burn is a decrease like any other.
    function test_BurnResets() public {
        tix.mint(alice, 10e18);
        _sync(alice);
        vm.warp(START + 10 hours);
        assertEq(points.pointsOf(alice), 100);
        tix.burn(alice, 1);
        assertEq(points.pointsOf(alice), 0);
    }

    /// @dev Pins the checkpoint model: a decrease that is fully restored before anyone syncs is invisible, because
    ///      the meter only compares the live balance against the last checkpoint.
    function test_RoundTripBetweenSyncsIsInvisible() public {
        tix.mint(alice, 10e18);
        _sync(alice);
        vm.warp(START + 10 hours);
        vm.startPrank(alice);
        assertTrue(tix.transfer(bob, 1e18));
        assertEq(points.pointsOf(alice), 0);
        vm.stopPrank();
        vm.prank(bob);
        assertTrue(tix.transfer(alice, 1e18));
        assertEq(points.pointsOf(alice), 100);
    }

    /// @dev F5: anyone may sync anyone; it only applies what the wallet already triggered.
    function test_ThirdPartySync() public {
        tix.mint(alice, 10e18);
        vm.prank(stranger);
        points.sync(alice);

        vm.warp(START + 5 hours);
        tix.mint(alice, 10e18);
        vm.prank(stranger);
        points.sync(alice);
        FanPoints.Checkpoint memory cp = points.checkpointOf(alice);
        assertEq(cp.balance, 20e18);
        assertEq(cp.updatedAt, START + 5 hours);
        assertEq(cp.accrued, 10e18 * 5 hours);
        assertEq(points.pointsOf(alice), 50);
        vm.warp(START + 6 hours);
        assertEq(points.pointsOf(alice), 70);

        // A decreased wallet already reads zero; a stranger's sync records exactly that.
        vm.prank(alice);
        assertTrue(tix.transfer(bob, 1e18));
        assertEq(points.pointsOf(alice), 0);
        vm.prank(stranger);
        points.sync(alice);
        assertEq(points.pointsOf(alice), 0);
        cp = points.checkpointOf(alice);
        assertEq(cp.balance, 19e18);
        assertEq(cp.accrued, 0);
        assertEq(cp.updatedAt, START + 6 hours);

        // Syncing an unchanged wallet is a no-op on points.
        vm.warp(START + 7 hours);
        assertEq(points.pointsOf(alice), 19);
        vm.prank(stranger);
        points.sync(alice);
        assertEq(points.pointsOf(alice), 19);
    }

    /// @dev F6: `rawOf` equals the checkpoint formula and `pointsOf` is its floor division by POINT.
    function test_RawAndCheckpointConsistency() public {
        tix.mint(alice, 7e18);
        _sync(alice);
        vm.warp(START + 3 hours + 7 seconds);

        FanPoints.Checkpoint memory cp = points.checkpointOf(alice);
        uint256 expectedRaw = cp.accrued + uint256(cp.balance) * (block.timestamp - cp.updatedAt);
        assertEq(expectedRaw, 7e18 * (3 hours + 7 seconds));
        assertEq(points.rawOf(alice), expectedRaw);
        assertEq(points.pointsOf(alice), expectedRaw / POINT);
        assertEq(points.pointsOf(alice), 21);

        _sync(alice);
        cp = points.checkpointOf(alice);
        assertEq(cp.balance, 7e18);
        assertEq(cp.updatedAt, block.timestamp);
        assertEq(cp.accrued, expectedRaw);
        assertEq(points.rawOf(alice), expectedRaw);
        assertEq(points.pointsOf(alice), 21);
    }

    /// @dev F7: a balance above uint128 max cannot be checkpointed; exactly uint128 max can.
    function test_BalanceTooLarge() public {
        tix.mint(alice, 2 ** 128);
        vm.expectRevert(FanPoints.BalanceTooLarge.selector);
        _sync(alice);

        tix.mint(bob, type(uint128).max);
        _sync(bob);
        assertEq(points.checkpointOf(bob).balance, type(uint128).max);
    }

    /// @dev F8: Synced carries the new balance and the whole points accrued so far; Reset is absent on increases.
    function test_SyncedEventArgs() public {
        tix.mint(alice, 10e18);
        vm.recordLogs();
        vm.expectEmit(true, false, false, true, address(points));
        emit FanPoints.Synced(alice, 10e18, 0);
        _sync(alice);
        assertEq(_countResets(vm.getRecordedLogs()), 0);

        vm.warp(START + 10 hours + 30 minutes);
        tix.mint(alice, 5e18);
        vm.recordLogs();
        vm.expectEmit(true, false, false, true, address(points));
        emit FanPoints.Synced(alice, 15e18, 105);
        _sync(alice);
        assertEq(_countResets(vm.getRecordedLogs()), 0);

        // Third-party sync names the synced wallet, not the caller.
        vm.warp(START + 11 hours + 30 minutes);
        vm.expectEmit(true, false, false, true, address(points));
        emit FanPoints.Synced(alice, 15e18, 120);
        vm.prank(stranger);
        points.sync(alice);
    }

    /// @dev F9.
    function test_ConstructorZeroAddress() public {
        vm.expectRevert(FanPoints.ZeroAddress.selector);
        new FanPoints(IERC20(address(0)));
    }
}
