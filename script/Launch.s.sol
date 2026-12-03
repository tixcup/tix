// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {PonsBurner, IPonsFactory} from "../src/tokenomics/PonsBurner.sol";
import {IPonsLaunchFactory, IPonsMemeHook} from "../src/tokenomics/IPonsLaunch.sol";

/// @title Launch
/// @notice Launches the token on Pons v3 against USDG with no dev buy, no creator tax and Pons's own buyback
///         off, deploys the PonsBurner for it, and hands the launch's creator fees to the burner. After the
///         third transaction the deploy wallet holds no tokens and receives no fees.
/// @dev Env: PRIVATE_KEY, POOL_MANAGER, USDG, TOKEN_NAME, TOKEN_SYMBOL, TOKEN_LOGO (ipfs:// or https:// image).
///      Optional: TOKEN_DESCRIPTION, SOCIAL_TWITTER, SOCIAL_TELEGRAM, SOCIAL_WEBSITE, PONS_FACTORY (default the
///      v3 factory), MIN_CHUNK_USDG (whole USDG, default 1), LAUNCH_SALT (bytes32, default derived from the
///      deployer and its nonce).
///      Run: forge script script/Launch.s.sol:Launch --rpc-url $RPC_URL --broadcast --slow
contract Launch is Script {
    using PoolIdLibrary for PoolKey;

    address public constant PONS_V3_FACTORY = 0x134216dE473810945cD63d6c874e7a5c42E64ced;

    function run() external returns (address token, address burner) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        IPoolManager manager = IPoolManager(vm.envAddress("POOL_MANAGER"));
        address usdg = vm.envAddress("USDG");
        IPonsLaunchFactory factory = IPonsLaunchFactory(_optAddress("PONS_FACTORY", PONS_V3_FACTORY));

        require(factory.poolManager() == address(manager), "factory uses another PoolManager");
        require(factory.approvedPairTokens(usdg), "USDG is not an approved Pons quote asset");
        require(factory.canLaunch(deployer), "Pons launches are paused for this wallet");
        uint256 fee = factory.launchFee();
        require(deployer.balance > fee, "deploy wallet cannot cover the Pons launch fee");

        IPonsLaunchFactory.TokenParams memory p = _params(factory, usdg, deployer);

        vm.startBroadcast(pk);
        (token,) = factory.launchTokenInstant{value: fee}(p, 0, usdg, 0, 0);
        burner = _deployBurner(manager, factory, token, usdg);
        factory.transferCreatorFeeRecipient(token, burner);
        vm.stopBroadcast();

        _verify(factory, token, usdg, burner, deployer);
        console2.log("== Pons launch ==");
        console2.log("  deployer                  :", deployer);
        console2.log("  token                     :", token);
        console2.log("  name / symbol             :", p.name, p.symbol);
        console2.log("  PonsBurner (fee recipient):", burner);
        console2.log("  launch fee paid (wei)     :", fee);
    }

    function _params(IPonsLaunchFactory factory, address usdg, address deployer)
        internal
        view
        returns (IPonsLaunchFactory.TokenParams memory p)
    {
        p.name = vm.envString("TOKEN_NAME");
        p.symbol = vm.envString("TOKEN_SYMBOL");
        p.logo = vm.envString("TOKEN_LOGO");
        p.description = vm.envOr("TOKEN_DESCRIPTION", string(""));
        p.socials.twitter = vm.envOr("SOCIAL_TWITTER", string(""));
        p.socials.telegram = vm.envOr("SOCIAL_TELEGRAM", string(""));
        p.socials.website = vm.envOr("SOCIAL_WEBSITE", string(""));
        // The deploy wallet is the recipient only until the burner exists, two transactions later.
        p.creatorFeeRecipient = deployer;
        p.creatorTaxBps = 0;
        p.buybackEnabled = false;
        p.expectedEconomics = factory.previewLaunchEconomics(0, usdg);
        p.salt = _salt(deployer);
    }

    function _deployBurner(IPoolManager manager, IPonsLaunchFactory factory, address token, address usdg)
        internal
        returns (address)
    {
        uint256 minChunk = _optUint("MIN_CHUNK_USDG", 1) * 10 ** IERC20Metadata(usdg).decimals();
        PoolKey memory key = _keyFor(factory, token, usdg);
        return address(new PonsBurner(manager, IPonsFactory(address(factory)), token, usdg, key, minChunk));
    }

    function _verify(IPonsLaunchFactory factory, address token, address usdg, address burner, address deployer)
        internal
        view
    {
        PoolKey memory key = _keyFor(factory, token, usdg);
        (bool registered,, address memecoin, address quoteToken, address recipient) =
            IPonsMemeHook(address(key.hooks)).launches(PoolId.unwrap(key.toId()));
        require(registered && memecoin == token && quoteToken == usdg, "launch record mismatch");
        require(recipient == burner, "burner is not the fee recipient");
        require(IERC20Metadata(token).balanceOf(deployer) == 0, "deploy wallet holds tokens");
        console2.log("  Pons hook                 :", address(key.hooks));
        console2.log("  pool id                   :");
        console2.logBytes32(PoolId.unwrap(key.toId()));
    }

    function _keyFor(IPonsLaunchFactory factory, address token, address usdg) internal view returns (PoolKey memory) {
        IPonsLaunchFactory.LaunchedToken memory lt = factory.getLaunchedToken(token);
        require(lt.exists && lt.pairToken == usdg, "launch record missing");
        (address c0, address c1) = token < usdg ? (token, usdg) : (usdg, token);
        return PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: lt.poolFee,
            tickSpacing: lt.tickSpacing,
            hooks: IHooks(factory.hookOf(token))
        });
    }

    function _salt(address deployer) internal view returns (bytes32) {
        string memory raw = vm.envOr("LAUNCH_SALT", string(""));
        if (bytes(raw).length != 0) return vm.parseBytes32(raw);
        return keccak256(abi.encode("TIX", deployer, vm.getNonce(deployer)));
    }

    function _optAddress(string memory name, address dflt) internal view returns (address) {
        string memory raw = vm.envOr(name, string(""));
        return bytes(raw).length == 0 ? dflt : vm.parseAddress(raw);
    }

    function _optUint(string memory name, uint256 dflt) internal view returns (uint256) {
        string memory raw = vm.envOr(name, string(""));
        return bytes(raw).length == 0 ? dflt : vm.parseUint(raw);
    }
}
