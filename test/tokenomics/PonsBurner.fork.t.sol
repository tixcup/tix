// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PonsBurner, IPonsFactory, IPonsEscrow} from "../../src/tokenomics/PonsBurner.sol";
import {IPonsLaunchFactory, IPonsMemeHook} from "../../src/tokenomics/IPonsLaunch.sol";

/// @notice Runs against live Pons v3 on a Robinhood Chain fork. Skipped unless FORK_RPC is set:
///         FORK_RPC=https://rpc.mainnet.chain.robinhood.com forge test --match-contract PonsBurnerFork
contract PonsBurnerForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPonsLaunchFactory internal constant FACTORY = IPonsLaunchFactory(0x134216dE473810945cD63d6c874e7a5c42E64ced);
    IPoolManager internal constant PM = IPoolManager(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    bool internal forked;
    address internal creator = makeAddr("creator");
    address internal trader = makeAddr("trader");
    address internal keeper = makeAddr("keeper");

    IERC20 internal tix;
    PoolKey internal key;
    PoolId internal id;
    IPonsMemeHook internal hook;
    PonsBurner internal burner;
    PoolSwapTest internal swapper;

    function setUp() public {
        string memory rpc = vm.envOr("FORK_RPC", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forked = true;

        // 1. Launch a USDG-quoted token through the real factory, exactly as the launch script does.
        uint256 fee = FACTORY.launchFee();
        vm.deal(creator, 1 ether);
        IPonsLaunchFactory.TokenParams memory p;
        p.name = "Fork Test Ticket";
        p.symbol = "FTIX";
        p.logo = "https://example.org/logo.png";
        p.description = "fork test";
        p.creatorFeeRecipient = creator;
        p.expectedEconomics = FACTORY.previewLaunchEconomics(0, USDG);
        p.salt = keccak256("fork-test-salt");
        vm.prank(creator);
        (address token,) = FACTORY.launchTokenInstant{value: fee}(p, 0, USDG, 0, 0);
        tix = IERC20(token);

        // 2. Rebuild the pool key from the launch record, as the deploy script does.
        key = _keyFor(token);
        id = key.toId();
        hook = IPonsMemeHook(address(key.hooks));

        // 3. Deploy the burner and hand it the creator fees.
        burner = new PonsBurner(PM, IPonsFactory(address(FACTORY)), token, USDG, key, 1e6);
        vm.prank(creator);
        FACTORY.transferCreatorFeeRecipient(token, address(burner));

        swapper = new PoolSwapTest(PM);
        deal(USDG, trader, 1_000_000e6);
        vm.prank(trader);
        IERC20(USDG).approve(address(swapper), type(uint256).max);
        vm.prank(trader);
        tix.approve(address(swapper), type(uint256).max);

        // Leave the three-second snipe-tax window.
        vm.warp(block.timestamp + 60);
    }

    modifier onlyFork() {
        if (!forked) {
            vm.skip(true);
        }
        _;
    }

    function _keyFor(address token) internal view returns (PoolKey memory k) {
        IPonsLaunchFactory.LaunchedToken memory lt = FACTORY.getLaunchedToken(token);
        require(lt.exists && lt.pairToken == USDG, "launch record");
        (address c0, address c1) = token < USDG ? (token, USDG) : (USDG, token);
        k = PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: lt.poolFee,
            tickSpacing: lt.tickSpacing,
            hooks: IHooks(FACTORY.hookOf(token))
        });
    }

    function _buy(uint256 usdgIn) internal {
        bool zeroForOne = burner.quoteIsCurrency0();
        vm.prank(trader);
        swapper.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                // Test amounts are far below int256 max.
                // forge-lint: disable-next-line(unsafe-typecast)
                amountSpecified: -int256(usdgIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _sell(uint256 tixIn) internal {
        bool zeroForOne = !burner.quoteIsCurrency0();
        vm.prank(trader);
        swapper.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                // Test amounts are far below int256 max.
                // forge-lint: disable-next-line(unsafe-typecast)
                amountSpecified: -int256(tixIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _sweep() internal {
        address op = hook.feeSweepOperator();
        vm.roll(block.number + 1);
        vm.prank(op);
        hook.sweepPoolFees(PoolId.unwrap(id), 0);
    }

    function test_Fork_LaunchRecordAndRecipient() public onlyFork {
        (bool registered,, address memecoin, address quoteToken, address recipient) = hook.launches(PoolId.unwrap(id));
        assertTrue(registered);
        assertEq(memecoin, address(tix));
        assertEq(quoteToken, USDG);
        assertEq(recipient, address(burner), "burner is the creator fee recipient");
        assertEq(tix.totalSupply(), 1_000_000_000e18);
        assertEq(tix.balanceOf(creator), 0, "no dev tokens");
        assertEq(key.fee, 0);
        assertEq(key.tickSpacing, 200);
    }

    function test_Fork_FeesFlowToBurnerAndBurn() public onlyFork {
        // Trading generates hook fees in USDG.
        _buy(2_000e6);
        _buy(3_000e6);
        _sell(tix.balanceOf(trader) / 4);
        uint256 pending = hook.pendingFees(PoolId.unwrap(id), USDG);
        assertGt(pending, 0, "hook accrued fees");

        // Pons sweeps on its own schedule; here its operator is impersonated.
        _sweep();
        uint256 credited = IPonsEscrow(FACTORY.feeEscrow()).balanceOfToken(address(burner), USDG);
        assertGt(credited, 0, "escrow credited the burner");
        assertEq(burner.pendingQuote(), credited);
        emit log_named_decimal_uint("hook fees pending (USDG)", pending, 6);
        emit log_named_decimal_uint("credited to burner (USDG)", credited, 6);

        uint256 deadBefore = tix.balanceOf(DEAD);
        (uint160 sqrtBefore,,,) = PM.getSlot0(id);
        uint256 cap = burner.spendCap(credited);

        vm.prank(keeper);
        uint256 burned = burner.execute();

        assertGt(burned, 0);
        assertEq(tix.balanceOf(DEAD) - deadBefore, burned, "tokens reached the dead address");
        assertEq(burner.totalBurned(), burned);
        assertEq(burner.burnCount(), 1);
        assertEq(IERC20(USDG).balanceOf(keeper), cap * 50 / 10_000, "bounty");
        assertEq(IERC20(USDG).balanceOf(address(burner)), credited - cap, "only the capped chunk was spent");
        assertEq(tix.balanceOf(address(burner)), 0);

        // The buy moved the price by no more than MAX_IMPACT_BPS (1% in price is about 0.5% in sqrt price).
        (uint160 sqrtAfter,,,) = PM.getSlot0(id);
        uint256 moved = sqrtAfter > sqrtBefore ? sqrtAfter - sqrtBefore : sqrtBefore - sqrtAfter;
        assertLe(moved * 10_000 / sqrtBefore, 51, "sqrt price moved at most ~0.5%");
        emit log_named_decimal_uint("spent this burn (USDG)", cap, 6);
        emit log_named_decimal_uint("TIX burned", burned, 18);
    }

    function test_Fork_CadenceAndDrain() public onlyFork {
        _buy(5_000e6);
        _sweep();
        // Top the burner up well past one chunk so the cadence has something to pace.
        deal(USDG, address(burner), 1_500e6);
        vm.prank(keeper);
        burner.execute();
        assertGt(IERC20(USDG).balanceOf(address(burner)), 0, "one call must not spend everything");

        vm.expectRevert(abi.encodeWithSelector(PonsBurner.TooSoon.selector, burner.nextExecutionAt()));
        burner.execute();

        // Keeps burning one capped chunk per interval until the balance is gone.
        uint256 rounds;
        while (IERC20(USDG).balanceOf(address(burner)) != 0 && rounds < 200) {
            vm.warp(block.timestamp + 30 minutes);
            burner.execute();
            rounds++;
        }
        assertEq(IERC20(USDG).balanceOf(address(burner)), 0, "drained");
        assertGt(rounds, 0);
        emit log_named_uint("extra rounds to drain", rounds);

        vm.warp(block.timestamp + 30 minutes);
        vm.expectRevert(PonsBurner.NothingToBuy.selector);
        burner.execute();
    }

    function test_Fork_BurnsItsOwnFeeRebateAndHeldTokens() public onlyFork {
        _buy(2_000e6);
        _sweep();
        // Tokens sent straight to the burner are burned on the next execute.
        vm.prank(trader);
        assertTrue(tix.transfer(address(burner), 1_000e18));
        uint256 deadBefore = tix.balanceOf(DEAD);
        uint256 burned = burner.execute();
        assertEq(tix.balanceOf(DEAD) - deadBefore, burned);
        assertGe(burned, 1_000e18);
        assertEq(tix.balanceOf(address(burner)), 0);
    }

    function test_Fork_ClaimIsPermissionless() public onlyFork {
        _buy(2_000e6);
        _sweep();
        uint256 credited = IPonsEscrow(FACTORY.feeEscrow()).balanceOfToken(address(burner), USDG);
        vm.prank(trader);
        uint256 claimed = burner.claim();
        assertEq(claimed, credited);
        assertEq(IERC20(USDG).balanceOf(address(burner)), credited);
        assertEq(burner.claim(), 0, "second claim is a no-op");
    }

    function test_Fork_ConstructorRejectsWrongPools() public onlyFork {
        IPonsFactory f = IPonsFactory(address(FACTORY));
        PoolKey memory bad = key;
        bad.hooks = IHooks(address(0));
        vm.expectRevert(PonsBurner.InvalidPool.selector);
        new PonsBurner(PM, f, address(tix), USDG, bad, 1e6);

        bad = key;
        bad.tickSpacing = 60;
        vm.expectRevert(PonsBurner.InvalidPool.selector);
        new PonsBurner(PM, f, address(tix), USDG, bad, 1e6);

        vm.expectRevert(PonsBurner.InvalidPool.selector);
        new PonsBurner(PM, f, address(tix), address(this), key, 1e6);

        vm.expectRevert(PonsBurner.InvalidPool.selector);
        new PonsBurner(PM, f, DEAD, USDG, key, 1e6);
    }

    function test_Fork_CallbackOnlyFromPoolManager() public onlyFork {
        vm.expectRevert(PonsBurner.NotPoolManager.selector);
        burner.unlockCallback(abi.encode(uint256(1)));
    }

    function test_Fork_NothingToBuyBeforeAnyFees() public onlyFork {
        vm.expectRevert(PonsBurner.NothingToBuy.selector);
        burner.execute();
    }
}
