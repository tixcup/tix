// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {V4Swapper} from "../../src/tokenomics/V4Swapper.sol";
import {Splitter} from "../../src/tokenomics/Splitter.sol";

/// @dev ERC20 stand-in whose `transfer` re-enters `Splitter.distribute`.
contract MaliciousToken {
    Splitter internal immutable target;
    mapping(address => uint256) public balanceOf;

    constructor(Splitter target_) {
        target = target_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        target.distribute(address(this));
        return true;
    }
}

/// @title SplitterTest
/// @notice Split math, in-kind and swapped dividend legs, native input, maxIn caps and per-token cadence, partial
///         fills, route validation, timelock, reentrancy and the absence of any owner escape hatch.
contract SplitterTest is Test, Deployers {
    struct Dist {
        uint256 processed;
        uint256 bounty;
        uint256 quoteOut;
        uint256 burnAmount;
        uint256 dividendAmount;
        address dividendAssetUsed;
        uint256 jackpotAmount;
    }

    int24 internal constant TICK_SPACING = 60;
    uint24 internal constant FEE = 3000;
    int256 internal constant LIQUIDITY = 1e25;
    uint256 internal constant START = 1_760_000_000;

    Currency internal usdg;
    Currency internal hood;
    Currency internal other;

    PoolKey internal usdgHoodKey;
    PoolKey internal nativeUsdgKey;
    PoolKey internal otherUsdgKey;

    Splitter internal splitter;
    address internal owner;
    address internal burner;
    address internal vault;
    address internal jackpot;
    address internal alice;

    error EventNotFound();

    function setUp() public {
        vm.warp(START);
        deployFreshManagerAndRouters();
        usdg = deployMintAndApproveCurrency();
        hood = deployMintAndApproveCurrency();
        other = deployMintAndApproveCurrency();

        owner = makeAddr("owner");
        burner = makeAddr("burner");
        vault = makeAddr("vault");
        jackpot = makeAddr("jackpot");
        alice = makeAddr("alice");

        splitter = new Splitter(manager, Currency.unwrap(usdg), Currency.unwrap(hood), burner, vault, jackpot, owner);

        usdgHoodKey = _makePool(usdg, hood);
        nativeUsdgKey = _makePool(CurrencyLibrary.ADDRESS_ZERO, usdg);
        otherUsdgKey = _makePool(other, usdg);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------------------------------------------

    function _sort(Currency a, Currency b) internal pure returns (Currency, Currency) {
        return a < b ? (a, b) : (b, a);
    }

    function _key(Currency a, Currency b) internal pure returns (PoolKey memory k) {
        (Currency c0, Currency c1) = _sort(a, b);
        k = PoolKey(c0, c1, FEE, TICK_SPACING, IHooks(address(0)));
    }

    /// @dev Initialize a 1:1 pool between `a` and `b` and add deep liquidity over ticks -6000..6000.
    function _makePool(Currency a, Currency b) internal returns (PoolKey memory k) {
        k = _key(a, b);
        manager.initialize(k, SQRT_PRICE_1_1);
        uint256 value;
        if (k.currency0.isAddressZero()) {
            value = 1e25;
            vm.deal(address(this), address(this).balance + value);
        }
        modifyLiquidityRouter.modifyLiquidity{value: value}(
            k, ModifyLiquidityParams(-6000, 6000, LIQUIDITY, 0), ZERO_BYTES
        );
    }

    /// @dev Initialize a 1:1 pool between `a` and `b` with only 1e6 liquidity over ticks -60..60: far too shallow
    ///      to absorb a token-scale exact-input swap.
    function _makeThinPool(Currency a, Currency b) internal returns (PoolKey memory k) {
        k = _key(a, b);
        manager.initialize(k, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(k, ModifyLiquidityParams(-60, 60, 1e6, 0), ZERO_BYTES);
    }

    function _route(PoolKey memory k, uint256 maxIn) internal pure returns (V4Swapper.Route memory) {
        return V4Swapper.Route({key: k, active: true, maxIn: maxIn});
    }

    /// @dev Propose as owner, wait out the timelock, execute as anyone.
    function _setRoute(bytes32 slot, PoolKey memory k, uint256 maxIn) internal {
        vm.prank(owner);
        splitter.proposeRoute(slot, _route(k, maxIn));
        vm.warp(block.timestamp + splitter.ROUTE_DELAY());
        splitter.executeRoute(slot);
    }

    function _mint(Currency c, address to, uint256 amount) internal {
        MockERC20(Currency.unwrap(c)).mint(to, amount);
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return c.balanceOf(who);
    }

    /// @dev Decode the last `Distributed` event emitted by the splitter since `vm.recordLogs()`.
    function _lastDistributed() internal returns (Dist memory d) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory log = logs[i - 1];
            if (log.emitter == address(splitter) && log.topics[0] == Splitter.Distributed.selector) {
                // Field order matches the event's non-indexed arguments.
                return abi.decode(log.data, (Dist));
            }
        }
        revert EventNotFound();
    }

    // ------------------------------------------------------------------------------------------------------------
    // 1. Split math on quote
    // ------------------------------------------------------------------------------------------------------------

    function test_SplitMathOnQuote() public {
        _mint(usdg, address(splitter), 10_000e18);
        assertEq(splitter.pendingBalance(Currency.unwrap(usdg)), 10_000e18);

        vm.expectEmit(address(splitter));
        emit Splitter.Distributed(
            Currency.unwrap(usdg), 10_000e18, 50e18, 9_950e18, 4_975e18, 3_980e18, Currency.unwrap(usdg), 995e18, alice
        );
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(usdg));

        assertEq(_bal(usdg, alice), 50e18);
        assertEq(_bal(usdg, burner), 4_975e18);
        assertEq(_bal(usdg, vault), 3_980e18);
        assertEq(_bal(usdg, jackpot), 995e18);
        assertEq(_bal(hood, vault), 0);
        assertEq(_bal(usdg, address(splitter)), 0);
        assertEq(splitter.pendingBalance(Currency.unwrap(usdg)), 0);
    }

    function test_SplitMathOnQuote_JackpotAbsorbsDust() public {
        // 10_001 wei: bounty 50, remaining 9_951, burn 4_975, dividend 3_980, jackpot 996 (dust of 1).
        _mint(usdg, address(splitter), 10_001);
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(usdg));
        assertEq(_bal(usdg, alice), 50);
        assertEq(_bal(usdg, burner), 4_975);
        assertEq(_bal(usdg, vault), 3_980);
        assertEq(_bal(usdg, jackpot), 996);
        assertEq(_bal(usdg, address(splitter)), 0);
    }

    function test_FallbackDividendAssetIsQuote() public {
        address u = Currency.unwrap(usdg);
        Splitter fb = new Splitter(manager, u, u, burner, vault, jackpot, owner);
        assertEq(Currency.unwrap(fb.dividendAsset()), u);

        // With quote == dividend asset the quote resolves to its generic slot, not a named dividend slot, and
        // `ROUTE_QUOTE_TO_DIVIDEND` can never be proposed: a quote/quote key is unsortable.
        bytes32 quoteToDividend = fb.ROUTE_QUOTE_TO_DIVIDEND();
        assertEq(fb.routeSlot(u), fb.tokenRouteSlot(u));
        assertTrue(fb.routeSlot(u) != fb.ROUTE_DIVIDEND_TO_QUOTE());
        assertFalse(fb.routes(quoteToDividend).active);
        assertFalse(fb.routes(fb.routeSlot(u)).active);
        PoolKey memory same = PoolKey(usdg, usdg, FEE, TICK_SPACING, IHooks(address(0)));
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        fb.proposeRoute(quoteToDividend, _route(same, 0));

        _mint(usdg, address(fb), 10_000e18);
        vm.expectEmit(address(fb));
        emit Splitter.Distributed(u, 10_000e18, 50e18, 9_950e18, 4_975e18, 3_980e18, u, 995e18, alice);
        vm.prank(alice);
        fb.distribute(u);

        assertEq(_bal(usdg, vault), 3_980e18);
        assertEq(_bal(hood, vault), 0);
        assertEq(_bal(usdg, burner), 4_975e18);
        assertEq(_bal(usdg, jackpot), 995e18);
        assertEq(_bal(usdg, alice), 50e18);
        assertEq(_bal(usdg, address(fb)), 0);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 2. Dividend route active: vault receives HOOD
    // ------------------------------------------------------------------------------------------------------------

    function test_DividendRouteSwapsToHood() public {
        _setRoute(splitter.ROUTE_QUOTE_TO_DIVIDEND(), usdgHoodKey, 0);
        _mint(usdg, address(splitter), 10_000e18);

        vm.recordLogs();
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(usdg));
        Dist memory d = _lastDistributed();

        assertEq(d.processed, 10_000e18);
        assertEq(d.bounty, 50e18);
        assertEq(d.quoteOut, 9_950e18);
        assertEq(d.burnAmount, 4_975e18);
        assertEq(d.jackpotAmount, 995e18);
        assertEq(d.dividendAssetUsed, Currency.unwrap(hood));
        assertGt(d.dividendAmount, 0);

        assertEq(_bal(usdg, alice), 50e18);
        assertEq(_bal(usdg, burner), 4_975e18);
        assertEq(_bal(usdg, jackpot), 995e18);
        assertEq(_bal(usdg, vault), 0);
        assertEq(_bal(hood, vault), d.dividendAmount);
        // 3_980 USDG into a deep 1:1 pool at 0.3% fee: a little under 3_980 HOOD.
        assertLt(d.dividendAmount, 3_980e18);
        assertGt(d.dividendAmount, 3_900e18);
        assertEq(_bal(usdg, address(splitter)), 0);
        assertEq(_bal(hood, address(splitter)), 0);
    }

    function test_DividendRouteSkippedWhenLegExceedsMaxIn() public {
        _setRoute(splitter.ROUTE_QUOTE_TO_DIVIDEND(), usdgHoodKey, 1_000e18);
        _mint(usdg, address(splitter), 10_000e18);
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(usdg));
        // The 3_980e18 leg does not fit maxIn, so the vault is paid in quote instead.
        assertEq(_bal(usdg, vault), 3_980e18);
        assertEq(_bal(hood, vault), 0);
    }

    function test_DividendRouteUsedWhenLegEqualsMaxIn() public {
        // maxIn exactly equal to the 3_980e18 leg: `dividend <= maxIn` holds, so the leg is swapped to HOOD.
        _setRoute(splitter.ROUTE_QUOTE_TO_DIVIDEND(), usdgHoodKey, 3_980e18);
        _mint(usdg, address(splitter), 10_000e18);
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(usdg));
        assertEq(_bal(usdg, vault), 0);
        assertGt(_bal(hood, vault), 0);
        assertEq(_bal(usdg, burner), 4_975e18);
        assertEq(_bal(usdg, jackpot), 995e18);
        assertEq(_bal(usdg, address(splitter)), 0);
    }

    function test_DividendRouteSkippedWhenLegOneAboveMaxIn() public {
        // maxIn one wei below the 3_980e18 leg: the leg no longer fits, so the vault is paid in quote.
        _setRoute(splitter.ROUTE_QUOTE_TO_DIVIDEND(), usdgHoodKey, 3_980e18 - 1);
        _mint(usdg, address(splitter), 10_000e18);
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(usdg));
        assertEq(_bal(usdg, vault), 3_980e18);
        assertEq(_bal(hood, vault), 0);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 3. Native ETH input
    // ------------------------------------------------------------------------------------------------------------

    function test_NativeInput() public {
        _setRoute(splitter.ROUTE_NATIVE_TO_QUOTE(), nativeUsdgKey, 0);
        vm.deal(address(this), 5 ether);
        (bool ok,) = address(splitter).call{value: 5 ether}("");
        assertTrue(ok);
        assertEq(splitter.pendingBalance(address(0)), 5 ether);

        uint256 aliceEthBefore = alice.balance;
        uint256 managerEthBefore = address(manager).balance;
        vm.recordLogs();
        vm.prank(alice);
        splitter.distribute(address(0));
        Dist memory d = _lastDistributed();

        assertEq(d.processed, 5 ether);
        assertEq(d.bounty, 0.025 ether);
        assertEq(alice.balance - aliceEthBefore, 0.025 ether);
        // The swap input was exactly 5 ether minus the 0.5% bounty: it all went into the pool.
        assertEq(address(manager).balance - managerEthBefore, 4.975 ether);
        assertEq(address(splitter).balance, 0);
        assertEq(burner.balance, 0);
        assertEq(vault.balance, 0);
        assertEq(jackpot.balance, 0);

        // 4.975 ETH into a deep 1:1 pool at 0.30% fee: a little under 4.975 USDG, and never below 4.9.
        uint256 q = d.quoteOut;
        assertGt(q, 4.9e18);
        assertLt(q, 4.975e18);
        assertEq(d.burnAmount + d.dividendAmount + d.jackpotAmount, q);
        assertEq(d.burnAmount, q * 5000 / 10_000);
        assertEq(d.dividendAmount, q * 4000 / 10_000);
        assertEq(d.dividendAssetUsed, Currency.unwrap(usdg));
        assertEq(d.jackpotAmount, q - d.burnAmount - d.dividendAmount);
        assertEq(_bal(usdg, burner), d.burnAmount);
        assertEq(_bal(usdg, vault), d.dividendAmount);
        assertEq(_bal(usdg, jackpot), d.jackpotAmount);
        assertEq(_bal(usdg, address(splitter)), 0);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 4. Incoming HOOD: 40% in kind, 60% swapped and split 5:1
    // ------------------------------------------------------------------------------------------------------------

    function test_IncomingDividendAssetPaidInKind() public {
        _setRoute(splitter.ROUTE_DIVIDEND_TO_QUOTE(), usdgHoodKey, 0);
        _mint(hood, address(splitter), 10_000e18);

        uint256 managerHoodBefore = _bal(hood, address(manager));
        vm.recordLogs();
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(hood));
        Dist memory d = _lastDistributed();

        assertEq(d.processed, 10_000e18);
        assertEq(d.bounty, 50e18);
        assertEq(_bal(hood, alice), 50e18);
        // 40% of the 9_950e18 remaining, in kind; exactly 40% of (processed - bounty) lands in the vault.
        assertEq(d.dividendAmount, 3_980e18);
        assertEq(d.dividendAssetUsed, Currency.unwrap(hood));
        assertEq(_bal(hood, vault), 3_980e18);
        assertEq(_bal(hood, vault), (d.processed - d.bounty) * 4000 / 10_000);
        assertEq(_bal(usdg, vault), 0);
        // The full 60% (5_970e18) was swapped: nothing stays behind and no HOOD reaches burner or jackpot.
        assertEq(_bal(hood, address(manager)) - managerHoodBefore, 5_970e18);
        assertEq(_bal(hood, address(splitter)), 0);
        assertEq(_bal(hood, burner), 0);
        assertEq(_bal(hood, jackpot), 0);

        uint256 q = d.quoteOut;
        assertGt(q, 0);
        assertLt(q, 5_970e18);
        assertEq(d.burnAmount, q * 5000 / 6000);
        assertEq(d.jackpotAmount, q - d.burnAmount);
        assertEq(_bal(usdg, burner), d.burnAmount);
        assertEq(_bal(usdg, jackpot), d.jackpotAmount);
        assertEq(_bal(hood, address(splitter)), 0);
        assertEq(_bal(usdg, address(splitter)), 0);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 5. maxIn cap and per-token cadence
    // ------------------------------------------------------------------------------------------------------------

    function test_MaxInCapsProcessedAmount() public {
        bytes32 slot = splitter.tokenRouteSlot(Currency.unwrap(other));
        assertEq(splitter.routeSlot(Currency.unwrap(other)), slot);
        _setRoute(slot, otherUsdgKey, 1_000e18);
        _mint(other, address(splitter), 5_000e18);

        uint256 splitterBefore = _bal(other, address(splitter));
        uint256 managerBefore = _bal(other, address(manager));
        vm.recordLogs();
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(other));
        Dist memory d = _lastDistributed();

        // processed = min(balance, maxIn); bounty = 0.5% of processed; swap input = processed - bounty = 995e18.
        assertEq(d.processed, 1_000e18);
        assertEq(d.bounty, 5e18);
        assertEq(_bal(other, alice), 5e18);
        assertEq(splitterBefore - _bal(other, address(splitter)), 1_000e18);
        assertEq(_bal(other, address(splitter)), 4_000e18);
        assertEq(_bal(other, address(manager)) - managerBefore, 995e18);
        assertGt(d.quoteOut, 0);
        assertEq(_bal(usdg, burner), d.burnAmount);

        // Next chunk only after the cadence: the remainder shrinks by another maxIn.
        uint256 burnerBefore = _bal(usdg, burner);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(other));
        assertEq(_bal(other, alice), 10e18);
        assertEq(_bal(other, address(splitter)), 3_000e18);
        assertGt(_bal(usdg, burner), burnerBefore);
    }

    function test_Cadence_TooSoonThenAllowed() public {
        address u = Currency.unwrap(usdg);
        uint256 ts = block.timestamp;
        assertEq(splitter.lastDistribution(u), 0);
        assertEq(splitter.nextDistributionAt(u), 6 hours);

        _mint(usdg, address(splitter), 10_000e18);
        vm.prank(alice);
        splitter.distribute(u);
        assertEq(splitter.lastDistribution(u), ts);
        assertEq(splitter.nextDistributionAt(u), ts + 6 hours);

        // Funds are waiting, but the token is on cooldown.
        _mint(usdg, address(splitter), 10_000e18);
        vm.expectRevert(abi.encodeWithSelector(Splitter.TooSoon.selector, u, ts + 6 hours));
        vm.prank(alice);
        splitter.distribute(u);

        vm.warp(ts + 6 hours - 1);
        vm.expectRevert(abi.encodeWithSelector(Splitter.TooSoon.selector, u, ts + 6 hours));
        vm.prank(alice);
        splitter.distribute(u);
        assertEq(_bal(usdg, address(splitter)), 10_000e18);

        vm.warp(ts + 6 hours);
        vm.prank(alice);
        splitter.distribute(u);
        assertEq(_bal(usdg, address(splitter)), 0);
        assertEq(_bal(usdg, alice), 100e18);
        assertEq(splitter.lastDistribution(u), ts + 6 hours);
        assertEq(splitter.nextDistributionAt(u), ts + 12 hours);
    }

    function test_Cadence_PerToken() public {
        address u = Currency.unwrap(usdg);
        address o = Currency.unwrap(other);
        _setRoute(splitter.tokenRouteSlot(o), otherUsdgKey, 0);
        _mint(usdg, address(splitter), 10_000e18);
        _mint(other, address(splitter), 1_000e18);

        vm.prank(alice);
        splitter.distribute(u);
        // Quote is now on cooldown; another token is not.
        vm.prank(alice);
        splitter.distribute(o);
        assertEq(_bal(other, address(splitter)), 0);
        assertEq(_bal(other, alice), 5e18);
        assertEq(splitter.lastDistribution(u), block.timestamp);
        assertEq(splitter.lastDistribution(o), block.timestamp);
        assertEq(splitter.lastDistribution(address(0)), 0);

        _mint(other, address(splitter), 1_000e18);
        vm.expectRevert(abi.encodeWithSelector(Splitter.TooSoon.selector, o, block.timestamp + 6 hours));
        vm.prank(alice);
        splitter.distribute(o);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 6. Reverts
    // ------------------------------------------------------------------------------------------------------------

    function test_RevertRouteMissingForUnknownToken() public {
        _mint(other, address(splitter), 1e18);
        vm.expectRevert(V4Swapper.RouteMissing.selector);
        splitter.distribute(Currency.unwrap(other));
    }

    function test_RevertSwapFailedOnPartialFill() public {
        Currency thin = deployMintAndApproveCurrency();
        PoolKey memory thinKey = _makeThinPool(thin, usdg);
        _setRoute(splitter.tokenRouteSlot(Currency.unwrap(thin)), thinKey, 0);
        _mint(thin, address(splitter), 100e18);
        vm.warp(block.timestamp + 6 hours);

        // 99.5e18 in against 1e6 liquidity: the pool runs off the end of its range having consumed only a sliver
        // of the input, so the exact-input check fails and nothing leaves the contract.
        vm.expectRevert(V4Swapper.SwapFailed.selector);
        vm.prank(alice);
        splitter.distribute(Currency.unwrap(thin));
        assertEq(_bal(thin, address(splitter)), 100e18);
        assertEq(_bal(thin, alice), 0);
    }

    function test_RevertNothingToDistribute() public {
        vm.expectRevert(Splitter.NothingToDistribute.selector);
        splitter.distribute(Currency.unwrap(usdg));
        vm.expectRevert(Splitter.NothingToDistribute.selector);
        splitter.distribute(address(0));
    }

    function test_RevertCallbackNotPoolManager() public {
        vm.expectRevert(V4Swapper.NotPoolManager.selector);
        splitter.unlockCallback("");
    }

    function test_RevertConstructorZeroAddress() public {
        address u = Currency.unwrap(usdg);
        address h = Currency.unwrap(hood);
        vm.expectRevert(V4Swapper.ZeroAddress.selector);
        new Splitter(manager, address(0), h, burner, vault, jackpot, owner);
        vm.expectRevert(V4Swapper.ZeroAddress.selector);
        new Splitter(manager, u, address(0), burner, vault, jackpot, owner);
        vm.expectRevert(V4Swapper.ZeroAddress.selector);
        new Splitter(manager, u, h, address(0), vault, jackpot, owner);
        vm.expectRevert(V4Swapper.ZeroAddress.selector);
        new Splitter(manager, u, h, burner, address(0), jackpot, owner);
        vm.expectRevert(V4Swapper.ZeroAddress.selector);
        new Splitter(manager, u, h, burner, vault, address(0), owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new Splitter(manager, u, h, burner, vault, jackpot, address(0));
        // Dividend asset may equal quote (fallback mode).
        Splitter fallbackSplitter = new Splitter(manager, u, u, burner, vault, jackpot, owner);
        assertEq(Currency.unwrap(fallbackSplitter.dividendAsset()), u);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 7. Timelock
    // ------------------------------------------------------------------------------------------------------------

    function test_Timelock_ProposeOnlyOwner() public {
        bytes32 slot = splitter.ROUTE_NATIVE_TO_QUOTE();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        splitter.proposeRoute(slot, _route(nativeUsdgKey, 0));

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        splitter.cancelRoute(slot);
    }

    function test_Timelock_EtaBoundary() public {
        bytes32 slot = splitter.ROUTE_NATIVE_TO_QUOTE();
        V4Swapper.Route memory r = _route(nativeUsdgKey, 7e18);
        uint64 eta = uint64(block.timestamp + 24 hours);

        vm.expectEmit(address(splitter));
        emit V4Swapper.RouteProposed(slot, r, eta);
        vm.prank(owner);
        splitter.proposeRoute(slot, r);
        assertEq(splitter.pending(slot).eta, eta);
        assertFalse(splitter.routes(slot).active);

        vm.warp(eta - 1);
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.TimelockNotReady.selector, eta));
        splitter.executeRoute(slot);

        vm.warp(eta);
        vm.expectEmit(address(splitter));
        emit V4Swapper.RouteSet(slot, r);
        vm.prank(alice);
        splitter.executeRoute(slot);

        V4Swapper.Route memory installed = splitter.routes(slot);
        assertTrue(installed.active);
        assertEq(installed.maxIn, 7e18);
        assertEq(Currency.unwrap(installed.key.currency1), Currency.unwrap(usdg));
        assertEq(splitter.pending(slot).eta, 0);

        vm.expectRevert(abi.encodeWithSelector(V4Swapper.NoPendingRoute.selector, slot));
        splitter.executeRoute(slot);
    }

    function test_Timelock_Cancel() public {
        bytes32 slot = splitter.ROUTE_NATIVE_TO_QUOTE();
        vm.prank(owner);
        splitter.proposeRoute(slot, _route(nativeUsdgKey, 0));
        assertGt(splitter.pending(slot).eta, 0);

        vm.expectEmit(address(splitter));
        emit V4Swapper.RouteCancelled(slot);
        vm.prank(owner);
        splitter.cancelRoute(slot);
        assertEq(splitter.pending(slot).eta, 0);

        vm.warp(block.timestamp + 24 hours);
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.NoPendingRoute.selector, slot));
        splitter.executeRoute(slot);

        vm.expectRevert(abi.encodeWithSelector(V4Swapper.NoPendingRoute.selector, slot));
        vm.prank(owner);
        splitter.cancelRoute(slot);
    }

    function test_Timelock_InvalidRoute() public {
        bytes32 nativeSlot = splitter.ROUTE_NATIVE_TO_QUOTE();
        bytes32 dividendToQuote = splitter.ROUTE_DIVIDEND_TO_QUOTE();
        bytes32 quoteToDividend = splitter.ROUTE_QUOTE_TO_DIVIDEND();

        // Currencies do not match the slot.
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        splitter.proposeRoute(nativeSlot, _route(usdgHoodKey, 0));

        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        splitter.proposeRoute(dividendToQuote, _route(otherUsdgKey, 0));

        // Unsorted currencies.
        PoolKey memory unsorted =
            PoolKey(usdgHoodKey.currency1, usdgHoodKey.currency0, FEE, TICK_SPACING, IHooks(address(0)));
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        splitter.proposeRoute(quoteToDividend, _route(unsorted, 0));

        // Fee above MAX_LP_FEE that is not the dynamic flag.
        PoolKey memory badFee = usdgHoodKey;
        badFee.fee = LPFeeLibrary.MAX_LP_FEE + 1;
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        splitter.proposeRoute(quoteToDividend, _route(badFee, 0));

        // Tick spacing out of range.
        PoolKey memory badSpacing = usdgHoodKey;
        badSpacing.tickSpacing = 0;
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        splitter.proposeRoute(quoteToDividend, _route(badSpacing, 0));

        // Slot this contract does not route through.
        bytes32 bogus = keccak256("bogus");
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.UnknownSlot.selector, bogus));
        vm.prank(owner);
        splitter.proposeRoute(bogus, _route(otherUsdgKey, 0));

        // Generic slot must name the non-quote side of the key.
        bytes32 wrongToken = splitter.tokenRouteSlot(Currency.unwrap(hood));
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.UnknownSlot.selector, wrongToken));
        vm.prank(owner);
        splitter.proposeRoute(wrongToken, _route(otherUsdgKey, 0));

        // Native and the dividend asset have named slots; their generic slots are refused.
        bytes32 genericHood = splitter.tokenRouteSlot(Currency.unwrap(hood));
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.UnknownSlot.selector, genericHood));
        vm.prank(owner);
        splitter.proposeRoute(genericHood, _route(usdgHoodKey, 0));

        bytes32 genericNative = splitter.tokenRouteSlot(address(0));
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.UnknownSlot.selector, genericNative));
        vm.prank(owner);
        splitter.proposeRoute(genericNative, _route(nativeUsdgKey, 0));
    }

    function test_RouteValidation_RejectsHooksAndFeeCap() public {
        bytes32 slot = splitter.ROUTE_QUOTE_TO_DIVIDEND();
        assertEq(splitter.MAX_ROUTE_FEE(), 30_000);

        // Any hook, even on an otherwise valid key.
        PoolKey memory hooked = usdgHoodKey;
        hooked.hooks = IHooks(makeAddr("hook"));
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        splitter.proposeRoute(slot, _route(hooked, 0));

        // Static fee one hundredth of a bip above the 3% cap.
        PoolKey memory tooExpensive = usdgHoodKey;
        tooExpensive.fee = 30_001;
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        splitter.proposeRoute(slot, _route(tooExpensive, 0));

        // Dynamic-fee flag.
        PoolKey memory dyn = usdgHoodKey;
        dyn.fee = LPFeeLibrary.DYNAMIC_FEE_FLAG;
        vm.expectRevert(V4Swapper.InvalidRoute.selector);
        vm.prank(owner);
        splitter.proposeRoute(slot, _route(dyn, 0));
        assertEq(splitter.pending(slot).eta, 0);

        // Exactly the cap is accepted.
        PoolKey memory atCap = usdgHoodKey;
        atCap.fee = 30_000;
        vm.prank(owner);
        splitter.proposeRoute(slot, _route(atCap, 0));
        assertGt(splitter.pending(slot).eta, 0);
        assertEq(splitter.pending(slot).route.key.fee, 30_000);
    }

    function test_Timelock_Repropose_ResetsEta() public {
        bytes32 slot = splitter.ROUTE_NATIVE_TO_QUOTE();
        vm.prank(owner);
        splitter.proposeRoute(slot, _route(nativeUsdgKey, 1e18));
        uint64 eta1 = splitter.pending(slot).eta;

        vm.warp(block.timestamp + 1 hours);
        vm.prank(owner);
        splitter.proposeRoute(slot, _route(nativeUsdgKey, 2e18));
        uint64 eta2 = splitter.pending(slot).eta;
        assertEq(eta2, eta1 + 1 hours);
        assertEq(splitter.pending(slot).route.maxIn, 2e18);

        vm.warp(eta1);
        vm.expectRevert(abi.encodeWithSelector(V4Swapper.TimelockNotReady.selector, eta2));
        splitter.executeRoute(slot);

        vm.warp(eta2);
        splitter.executeRoute(slot);
        assertEq(splitter.routes(slot).maxIn, 2e18);
    }

    function test_Timelock_DisableRoute() public {
        bytes32 slot = splitter.ROUTE_NATIVE_TO_QUOTE();
        _setRoute(slot, nativeUsdgKey, 0);
        assertTrue(splitter.routes(slot).active);

        vm.prank(owner);
        splitter.proposeRoute(slot, V4Swapper.Route({key: nativeUsdgKey, active: false, maxIn: 0}));
        vm.warp(block.timestamp + 24 hours);
        splitter.executeRoute(slot);
        assertFalse(splitter.routes(slot).active);

        vm.deal(address(splitter), 1 ether);
        vm.expectRevert(V4Swapper.RouteMissing.selector);
        splitter.distribute(address(0));
    }

    // ------------------------------------------------------------------------------------------------------------
    // 8. Reentrancy
    // ------------------------------------------------------------------------------------------------------------

    function test_RevertReentrancy() public {
        MaliciousToken mal = new MaliciousToken(splitter);
        Currency malC = Currency.wrap(address(mal));
        _setRoute(splitter.tokenRouteSlot(address(mal)), _key(malC, usdg), 0);
        mal.mint(address(splitter), 100e18);

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(alice);
        splitter.distribute(address(mal));
    }

    // ------------------------------------------------------------------------------------------------------------
    // 9. Forbidden surface
    // ------------------------------------------------------------------------------------------------------------

    function test_NoEscapeHatches() public {
        _mint(usdg, address(splitter), 1e18);
        bytes[5] memory calls = [
            abi.encodeWithSignature("withdraw(address,uint256)", Currency.unwrap(usdg), 1e18),
            abi.encodeWithSignature("rescue(address)", Currency.unwrap(usdg)),
            abi.encodeWithSignature("sweep()"),
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("mint(address,uint256)", owner, 1e18)
        ];
        for (uint256 i = 0; i < calls.length; ++i) {
            vm.prank(owner);
            (bool ok,) = address(splitter).call(calls[i]);
            assertFalse(ok);
        }
        assertEq(_bal(usdg, address(splitter)), 1e18);
    }

    // ------------------------------------------------------------------------------------------------------------
    // 10. Route slot constants
    // ------------------------------------------------------------------------------------------------------------

    function test_SlotConstants() public view {
        address o = Currency.unwrap(other);
        assertEq(splitter.ROUTE_NATIVE_TO_QUOTE(), keccak256("native->quote"));
        assertEq(splitter.ROUTE_DIVIDEND_TO_QUOTE(), keccak256("dividend->quote"));
        assertEq(splitter.ROUTE_QUOTE_TO_DIVIDEND(), keccak256("quote->dividend"));
        assertEq(splitter.tokenRouteSlot(o), keccak256(abi.encode("token->quote", o)));
        // distribute() slot selection resolves to the same literal hashes.
        assertEq(splitter.routeSlot(address(0)), keccak256("native->quote"));
        assertEq(splitter.routeSlot(Currency.unwrap(hood)), keccak256("dividend->quote"));
        assertEq(splitter.routeSlot(o), keccak256(abi.encode("token->quote", o)));
    }
}
