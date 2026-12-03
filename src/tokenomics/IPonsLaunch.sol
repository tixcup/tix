// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Launch-side interface of the Pons v3 launch factory, as published in the Pons developer docs and
///         checked against the deployed factory's selectors. Used by the launch script and the fork test.
interface IPonsLaunchFactory {
    struct Socials {
        string twitter;
        string telegram;
        string discord;
        string website;
        string farcaster;
    }

    struct TokenParams {
        string name;
        string symbol;
        string logo;
        string description;
        Socials socials;
        address creatorFeeRecipient;
        uint16 creatorTaxBps;
        bool buybackEnabled;
        bytes32 expectedEconomics;
        bytes32 salt;
    }

    /// @dev The factory still returns the v2-shaped record; curve and graduation fields are unused on v3.
    struct LaunchedToken {
        address token;
        address curve;
        address deployer;
        address creatorFeeRecipient;
        address pairToken;
        uint256 graduationThreshold;
        uint24 poolFee;
        int24 tickSpacing;
        uint16 creatorTaxBps;
        bool buybackEnabled;
        uint8 phase;
        uint256 sweptQuote;
        uint256 sweptTokens;
        uint256 sweptAt;
        bool exists;
    }

    function launchTokenInstant(
        TokenParams calldata params,
        uint256 launchConfigId,
        address pairToken,
        uint256 devBuyQuote,
        uint256 minDevBuyOut
    ) external payable returns (address token, uint256 positionId);

    function previewLaunchEconomics(uint256 launchConfigId, address pairToken) external view returns (bytes32);
    function launchFee() external view returns (uint256);
    function canLaunch(address launcher) external view returns (bool);
    function approvedPairTokens(address pairToken) external view returns (bool);
    function getLaunchedToken(address token) external view returns (LaunchedToken memory);
    function hookOf(address token) external view returns (address);
    function feeEscrow() external view returns (address);
    function poolManager() external view returns (address);
    function transferCreatorFeeRecipient(address token, address newRecipient) external;
}

/// @notice Views and the operator-only sweep of the Pons v3 meme hook, used by the fork test.
interface IPonsMemeHook {
    function feeSweepOperator() external view returns (address);
    function pendingFees(bytes32 poolId, address currency) external view returns (uint256);
    function sweepPoolFees(bytes32 poolId, uint256 minBuybackTokensOut) external;
    function launches(bytes32 poolId)
        external
        view
        returns (bool registered, bool memecoinIsCurrency0, address memecoin, address quoteToken, address creator);
}
