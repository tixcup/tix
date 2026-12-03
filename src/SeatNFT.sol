// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";

/// @title SeatNFT
/// @notice ERC721 seat receipt minted when a TicketTier token is redeemed.
/// @dev Single fixed minter set at construction, incrementing ids starting at 1, tokenURI = baseURI + id.
///      No owner, no admin, no URI setter.
contract SeatNFT is ERC721 {
    /// @notice The only address allowed to call `mint` (the TicketTier that deployed this contract).
    address public immutable minter;

    /// @notice Id that the next mint will receive.
    uint256 public nextId = 1;

    /// @dev Base URI prefixed to the token id by `tokenURI`.
    string private _base;

    /// @notice Emitted when a seat is minted.
    /// @param to Recipient of the seat.
    /// @param id Token id minted.
    event SeatMinted(address indexed to, uint256 indexed id);

    /// @notice Caller is not the minter.
    error NotMinter();

    /// @notice Minter address was zero.
    error ZeroMinter();

    /// @param name_ ERC721 name.
    /// @param symbol_ ERC721 symbol.
    /// @param baseURI_ URI prefix; `tokenURI(id)` returns `baseURI_ + id`.
    /// @param minter_ Address permitted to mint.
    constructor(string memory name_, string memory symbol_, string memory baseURI_, address minter_)
        ERC721(name_, symbol_)
    {
        if (minter_ == address(0)) revert ZeroMinter();
        minter = minter_;
        _base = baseURI_;
    }

    /// @notice Mint the next seat id to `to`. Only callable by `minter`.
    /// @param to Recipient of the seat.
    /// @return id Token id minted.
    function mint(address to) external returns (uint256 id) {
        if (msg.sender != minter) revert NotMinter();
        id = nextId++;
        _safeMint(to, id);
        emit SeatMinted(to, id);
    }

    /// @dev Returns the base URI stored at construction so OZ `tokenURI` yields `baseURI + id`.
    function _baseURI() internal view override returns (string memory) {
        return _base;
    }
}
