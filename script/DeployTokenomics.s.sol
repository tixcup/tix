// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {V4Swapper} from "../src/tokenomics/V4Swapper.sol";
import {BuybackBurner} from "../src/tokenomics/BuybackBurner.sol";
import {Splitter} from "../src/tokenomics/Splitter.sol";

/// @title DeployTokenomics
/// @notice Deploys the $TIX fee pipeline: a BuybackBurner that market-buys TIX with USDG and burns it, and a
///         Splitter that converts Pons creator fees to USDG and forwards them. By default every Splitter leg
///         (50/40/10) pays the burner, so 100% of converted fees are bought back and burned. The script then
///         PROPOSES the swap routes (burner USDG -> TIX, optionally Splitter native -> USDG and extra token -> USDG)
///         behind the contracts' 24-hour timelock. It does not execute routes and does not renounce ownership.
/// @dev Env: PRIVATE_KEY, POOL_MANAGER, USDG, TIX.
///      Optional: DEV_WALLET (when set, the Splitter's 10% jackpot leg pays this wallet instead of the burner: a
///      90/10 split; nothing else about the split is configurable), MIN_CHUNK_USDG (whole USDG, default 25; the
///      quote's decimals() are read on-chain), MILESTONES (comma list of "holders:usdg" pairs in whole USDG, no
///      spaces, default empty), TIX_POOL_FEE (default 3000) and TIX_POOL_TICK_SPACING (default 60) for the hookless
///      USDG/TIX pool the burner buys through, ROUTE_MAX_IN_USDG (whole USDG per burner swap, default 0 = no cap),
///      SPLITTER_INPUT_TOKENS (comma list of extra ERC20 addresses the Splitter should convert; a token -> USDG
///      route is proposed for each), SPLITTER_POOL_FEE (default 3000) and SPLITTER_POOL_TICK_SPACING (default 60)
///      shared by every Splitter route, NATIVE_POOL (true/false, default false: also propose the native -> USDG
///      route). Optional variables must be absent or blank. Splitter routes are proposed with maxIn = 0 (uncapped)
///      because their input units differ per token; re-propose with a cap once volumes are known.
///      Pool keys are only checked for shape (sorted currencies, no hook, static fee <= 3%, valid tick spacing),
///      exactly as the contracts' `_validateRoute` does. Whether the pool exists and has liquidity is not checked:
///      create and seed the pool before executing the route, or the first `execute` / `distribute` reverts.
///      The deployer is the owner of both contracts (routes and milestone attestation). Routes freeze on renounce.
///      Run:    source .env && forge script script/DeployTokenomics.s.sol:DeployTokenomics --rpc-url $RPC_URL --broadcast
///      Resume: add --resume to the same command if a broadcast fails part-way. Nothing here depends on CREATE2
///      or a mined salt, so resuming simply replays the unsent transactions against the already-deployed contracts.
contract DeployTokenomics is Script {
    /// @notice Mirror of `V4Swapper.MAX_ROUTE_FEE`, used for a readable error before `proposeRoute` would revert.
    uint24 public constant MAX_ROUTE_FEE = 30_000;

    struct Config {
        uint256 pk;
        address deployer;
        IPoolManager manager;
        address usdg;
        uint8 quoteDecimals;
        address tix;
        address devWallet;
        uint256 minChunk;
        BuybackBurner.Milestone[] milestones;
        uint24 tixPoolFee;
        int24 tixPoolTickSpacing;
        uint256 routeMaxIn;
        address[] inputTokens;
        uint24 splitterPoolFee;
        int24 splitterPoolTickSpacing;
        bool nativePool;
    }

    /// @dev One route proposal, kept for the summary.
    struct Proposed {
        string label;
        address target;
        bytes32 slot;
        V4Swapper.Route route;
        uint64 eta;
    }

    struct Result {
        BuybackBurner burner;
        Splitter splitter;
        Proposed[] proposed;
    }

    function run() external {
        Config memory c = _loadConfig();
        Result memory r;
        r.proposed = new Proposed[](1 + (c.nativePool ? 1 : 0) + c.inputTokens.length);

        vm.startBroadcast(c.pk);

        // 1. Burner: holds USDG, buys TIX, delivers it to DEAD.
        r.burner = new BuybackBurner(c.manager, c.usdg, c.tix, c.minChunk, c.deployer, c.milestones);

        // 2. Splitter: dividend asset = quote, so every leg is paid in USDG; all legs land in the burner unless
        //    DEV_WALLET takes the 10% jackpot leg.
        address jackpot = c.devWallet == address(0) ? address(r.burner) : c.devWallet;
        r.splitter = new Splitter(c.manager, c.usdg, c.usdg, address(r.burner), address(r.burner), jackpot, c.deployer);

        // 3. Route proposals (24h timelock; executed later by anyone).
        uint256 n;
        r.proposed[n++] = _propose(
            r.burner,
            "burner USDG -> TIX",
            r.burner.ROUTE_QUOTE_TO_TIX(),
            _key(c.usdg, c.tix, c.tixPoolFee, c.tixPoolTickSpacing),
            c.routeMaxIn
        );
        if (c.nativePool) {
            r.proposed[n++] = _propose(
                r.splitter,
                "splitter native -> USDG",
                r.splitter.ROUTE_NATIVE_TO_QUOTE(),
                _key(address(0), c.usdg, c.splitterPoolFee, c.splitterPoolTickSpacing),
                0
            );
        }
        for (uint256 i = 0; i < c.inputTokens.length; ++i) {
            address token = c.inputTokens[i];
            r.proposed[n++] = _propose(
                r.splitter,
                string.concat("splitter ", vm.toString(token), " -> USDG"),
                r.splitter.tokenRouteSlot(token),
                _key(token, c.usdg, c.splitterPoolFee, c.splitterPoolTickSpacing),
                0
            );
        }

        vm.stopBroadcast();

        _print(c, r);
    }

    /// @dev Propose `key` for `slot` on `target` and record the eta the contract assigned. Reverts (and so aborts
    ///      the run before anything is broadcast) if the key fails the contract's `_validateRoute`.
    function _propose(V4Swapper target, string memory label, bytes32 slot, PoolKey memory key, uint256 maxIn)
        internal
        returns (Proposed memory p)
    {
        p.label = label;
        p.target = address(target);
        p.slot = slot;
        p.route = V4Swapper.Route({key: key, active: true, maxIn: maxIn});
        target.proposeRoute(slot, p.route);
        p.eta = target.pending(slot).eta;
    }

    /// @dev Hookless pool key for the pair (a, b) with sorted currencies.
    function _key(address a, address b, uint24 fee, int24 tickSpacing) internal pure returns (PoolKey memory) {
        require(a != b, "pool key pairs a token with itself");
        (address lo, address hi) = a < b ? (a, b) : (b, a);
        return PoolKey(Currency.wrap(lo), Currency.wrap(hi), fee, tickSpacing, IHooks(address(0)));
    }

    function _loadConfig() internal view returns (Config memory c) {
        c.pk = vm.envUint("PRIVATE_KEY");
        c.deployer = vm.addr(c.pk);
        c.manager = IPoolManager(vm.envAddress("POOL_MANAGER"));
        c.usdg = vm.envAddress("USDG");
        c.tix = vm.envAddress("TIX");
        require(address(c.manager).code.length > 0, "POOL_MANAGER has no code");
        require(c.usdg.code.length > 0, "USDG has no code");
        require(c.tix.code.length > 0, "TIX has no code");
        require(c.usdg != c.tix, "USDG and TIX must differ");

        c.quoteDecimals = IERC20Metadata(c.usdg).decimals();
        c.devWallet = _optionalAddress("DEV_WALLET", address(0));

        c.minChunk = _optionalUint("MIN_CHUNK_USDG", 25) * 10 ** c.quoteDecimals;
        c.milestones = _milestones(c.quoteDecimals);
        c.routeMaxIn = _optionalUint("ROUTE_MAX_IN_USDG", 0) * 10 ** c.quoteDecimals;

        c.tixPoolFee = _poolFee("TIX_POOL_FEE", 3000);
        c.tixPoolTickSpacing = _tickSpacing("TIX_POOL_TICK_SPACING", 60);
        c.splitterPoolFee = _poolFee("SPLITTER_POOL_FEE", 3000);
        c.splitterPoolTickSpacing = _tickSpacing("SPLITTER_POOL_TICK_SPACING", 60);

        c.inputTokens = _inputTokens(c.usdg);
        c.nativePool = _optionalBool("NATIVE_POOL", false);
    }

    /// @dev MILESTONES="holders:usdg,holders:usdg" in whole USDG; empty = no milestone table.
    function _milestones(uint8 quoteDecimals) internal view returns (BuybackBurner.Milestone[] memory table) {
        string memory raw = vm.trim(vm.envOr("MILESTONES", string("")));
        if (bytes(raw).length == 0) return table;
        string[] memory items = vm.split(raw, ",");
        table = new BuybackBurner.Milestone[](items.length);
        for (uint256 i = 0; i < items.length; ++i) {
            string[] memory parts = vm.split(vm.trim(items[i]), ":");
            require(parts.length == 2, "MILESTONES entries must be holders:usdg");
            uint256 holders = vm.parseUint(vm.trim(parts[0]));
            uint256 usdgWhole = vm.parseUint(vm.trim(parts[1]));
            require(holders != 0 && usdgWhole != 0, "MILESTONES entries must be nonzero");
            require(i == 0 || holders > table[i - 1].holderCount, "MILESTONES holder counts must increase");
            table[i] = BuybackBurner.Milestone({
                holderCount: holders, amountQuote: usdgWhole * 10 ** quoteDecimals, done: false
            });
        }
    }

    /// @dev SPLITTER_INPUT_TOKENS="0x..,0x.." of extra ERC20s the Splitter converts. Native uses NATIVE_POOL.
    function _inputTokens(address usdg) internal view returns (address[] memory tokens) {
        string memory raw = vm.trim(vm.envOr("SPLITTER_INPUT_TOKENS", string("")));
        if (bytes(raw).length == 0) return tokens;
        string[] memory items = vm.split(raw, ",");
        tokens = new address[](items.length);
        for (uint256 i = 0; i < items.length; ++i) {
            address token = vm.parseAddress(vm.trim(items[i]));
            require(token != address(0), "SPLITTER_INPUT_TOKENS: use NATIVE_POOL=true for native ETH");
            require(token != usdg, "SPLITTER_INPUT_TOKENS must not include USDG (never swapped)");
            require(token.code.length > 0, "SPLITTER_INPUT_TOKENS entry has no code");
            for (uint256 j = 0; j < i; ++j) {
                require(tokens[j] != token, "SPLITTER_INPUT_TOKENS has a duplicate");
            }
            tokens[i] = token;
        }
    }

    /// @dev Static LP fee in hundredths of a bip; the contracts reject anything above MAX_ROUTE_FEE (3%).
    function _poolFee(string memory name, uint256 dflt) internal view returns (uint24) {
        uint256 fee = _optionalUint(name, dflt);
        require(fee <= MAX_ROUTE_FEE, string.concat(name, " must be at most 30000 (3%)"));
        // Bounded by MAX_ROUTE_FEE (a uint24) above, so the cast cannot truncate.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint24(fee);
    }

    /// @dev Tick spacing within TickMath's [MIN_TICK_SPACING, MAX_TICK_SPACING].
    function _tickSpacing(string memory name, uint256 dflt) internal view returns (int24) {
        uint256 spacing = _optionalUint(name, dflt);
        // Both TickMath bounds are small positive constants, and `spacing` is checked against them before the
        // narrowing cast, so none of these casts can change a value.
        // forge-lint: disable-start(unsafe-typecast)
        require(
            spacing >= uint256(int256(TickMath.MIN_TICK_SPACING))
                && spacing <= uint256(int256(TickMath.MAX_TICK_SPACING)),
            string.concat(name, " must be in [1, 32767]")
        );
        return int24(int256(spacing));
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @dev Optional env var read as a string so a blank assignment counts as unset; malformed values still revert.
    function _optionalAddress(string memory name, address dflt) internal view returns (address) {
        string memory raw = vm.envOr(name, string(""));
        return bytes(raw).length == 0 ? dflt : vm.parseAddress(raw);
    }

    function _optionalUint(string memory name, uint256 dflt) internal view returns (uint256) {
        string memory raw = vm.envOr(name, string(""));
        return bytes(raw).length == 0 ? dflt : vm.parseUint(raw);
    }

    function _optionalBool(string memory name, bool dflt) internal view returns (bool) {
        string memory raw = vm.envOr(name, string(""));
        return bytes(raw).length == 0 ? dflt : vm.parseBool(raw);
    }

    function _print(Config memory c, Result memory r) internal view {
        console2.log("== Tokenomics deployment ==");
        console2.log("deployer / owner of both     :", c.deployer);
        console2.log("PoolManager                  :", address(c.manager));
        console2.log("USDG (quote + dividend asset):", c.usdg);
        console2.log("  decimals                   :", c.quoteDecimals);
        console2.log("TIX                          :", c.tix);
        console2.log("BuybackBurner                :", address(r.burner));
        console2.log("  minChunk (raw quote)       :", c.minChunk);
        console2.log("  milestones                 :", c.milestones.length);
        for (uint256 i = 0; i < c.milestones.length; ++i) {
            console2.log("    holders / raw quote      :", c.milestones[i].holderCount, c.milestones[i].amountQuote);
        }
        console2.log("Splitter                     :", address(r.splitter));
        console2.log("  buybackBurner (50% leg)    :", r.splitter.buybackBurner());
        console2.log("  dividendVault (40% leg)    :", r.splitter.dividendVault());
        console2.log("  jackpot       (10% leg)    :", r.splitter.jackpot());
        console2.log("");
        if (c.devWallet == address(0)) {
            console2.log("!!! SPLIT DEPLOYED: 100% BUYBACK-AND-BURN.");
            console2.log("!!! All three Splitter legs (50/40/10) pay the BuybackBurner in USDG. No dev wallet.");
        } else {
            console2.log("!!! SPLIT DEPLOYED: 90% BUYBACK-AND-BURN / 10% DEV WALLET.");
            console2.log(
                "!!! The 50% and 40% legs pay the BuybackBurner; the 10% jackpot leg pays DEV_WALLET:", c.devWallet
            );
        }
        console2.log("");
        console2.log("== Proposed routes (24h timelock, 7-day grace; NOT executed by this script) ==");
        for (uint256 i = 0; i < r.proposed.length; ++i) {
            Proposed memory p = r.proposed[i];
            console2.log(p.label);
            console2.log("  contract                   :", p.target);
            console2.log("  slot                       :", vm.toString(p.slot));
            console2.log(
                "  currency0 / currency1      :",
                Currency.unwrap(p.route.key.currency0),
                Currency.unwrap(p.route.key.currency1)
            );
            console2.log("  fee                        :", p.route.key.fee);
            console2.log("  tickSpacing                :", p.route.key.tickSpacing);
            console2.log("  maxIn (raw input, 0=none)  :", p.route.maxIn);
            console2.log("  eta (unix, from simulation):", p.eta);
            console2.log("  execute after eta with     :");
            console2.log(
                string.concat(
                    "    cast send ",
                    vm.toString(p.target),
                    ' "executeRoute(bytes32)" ',
                    vm.toString(p.slot),
                    " --rpc-url $RPC_URL --private-key $PRIVATE_KEY"
                )
            );
        }
        console2.log("");
        console2.log("== Follow-up ==");
        console2.log("1. Set the Pons creator-fee recipient to the Splitter address:", address(r.splitter));
        console2.log(
            "2. The printed eta comes from the simulation; the on-chain eta is the RouteProposed event's `eta`"
        );
        console2.log(
            "   (proposing block timestamp + 24h). Run each cast send above after its eta and within 7 days of it;"
        );
        console2.log("   executeRoute is permissionless, so any funded key may send it.");
        console2.log(
            "3. Each route's pool must exist with liquidity before it is used, or execute()/distribute() revert."
        );
        console2.log(
            "4. Routes freeze on renounce: after renounceOwnership no route can be proposed, cancelled or changed"
        );
        console2.log("   again, and milestones can no longer be triggered. Execute and verify every route first.");
    }
}
