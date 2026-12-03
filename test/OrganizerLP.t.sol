// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {OrganizerLP} from "../src/OrganizerLP.sol";

contract OrganizerLPTest is Test, Deployers {
    using StateLibrary for IPoolManager;

    OrganizerLP internal lp;
    address internal organizer;

    function setUp() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        (key,) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);

        organizer = makeAddr("organizer");
        lp = new OrganizerLP(manager, organizer);
        assertTrue(MockERC20(Currency.unwrap(currency0)).transfer(organizer, 1_000e18));
        assertTrue(MockERC20(Currency.unwrap(currency1)).transfer(organizer, 1_000e18));
        vm.startPrank(organizer);
        MockERC20(Currency.unwrap(currency0)).approve(address(lp), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(lp), type(uint256).max);
        vm.stopPrank();
    }

    function test_OwnerAddsAndRemoves() public {
        uint256 b0 = MockERC20(Currency.unwrap(currency0)).balanceOf(organizer);
        uint256 b1 = MockERC20(Currency.unwrap(currency1)).balanceOf(organizer);

        vm.prank(organizer);
        BalanceDelta add = lp.modifyLiquidity(key, ModifyLiquidityParams(-120, 120, 1e18, 0));
        assertLt(add.amount0(), 0);
        assertLt(add.amount1(), 0);
        (uint128 liq,,) = manager.getPositionInfo(key.toId(), address(lp), -120, 120, 0);
        assertEq(liq, 1e18);
        assertEq(MockERC20(Currency.unwrap(currency0)).balanceOf(organizer), b0 - uint128(-add.amount0()));
        assertEq(MockERC20(Currency.unwrap(currency1)).balanceOf(organizer), b1 - uint128(-add.amount1()));

        vm.prank(organizer);
        BalanceDelta rm = lp.modifyLiquidity(key, ModifyLiquidityParams(-120, 120, -1e18, 0));
        assertGt(rm.amount0(), 0);
        assertGt(rm.amount1(), 0);
        (liq,,) = manager.getPositionInfo(key.toId(), address(lp), -120, 120, 0);
        assertEq(liq, 0);
        // Rounding on remove costs at most 1 wei per side; everything else comes back to the organizer.
        assertGe(MockERC20(Currency.unwrap(currency0)).balanceOf(organizer) + 1, b0);
        assertGe(MockERC20(Currency.unwrap(currency1)).balanceOf(organizer) + 1, b1);
    }

    function test_SingleSidedAtRangeEdge() public {
        // Current tick 0 == tickLower: only currency0 is required.
        vm.prank(organizer);
        BalanceDelta add = lp.modifyLiquidity(key, ModifyLiquidityParams(0, 120, 1e18, 0));
        assertLt(add.amount0(), 0);
        assertEq(add.amount1(), 0);
    }

    function test_NonOwnerReverts() public {
        vm.expectRevert(OrganizerLP.NotOwner.selector);
        lp.modifyLiquidity(key, ModifyLiquidityParams(-120, 120, 1e18, 0));

        vm.expectRevert(OrganizerLP.NotOwner.selector);
        vm.prank(makeAddr("mallory"));
        lp.modifyLiquidity(key, ModifyLiquidityParams(-120, 120, -1e18, 0));
    }

    function test_CallbackOnlyManager() public {
        vm.expectRevert(OrganizerLP.NotManager.selector);
        lp.unlockCallback("");
    }

    function test_ZeroOwnerReverts() public {
        vm.expectRevert(OrganizerLP.ZeroOwner.selector);
        new OrganizerLP(manager, address(0));
    }
}
