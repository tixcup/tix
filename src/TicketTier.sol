// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SeatNFT} from "./SeatNFT.sol";

/// @title TicketTier
/// @notice ERC20 (18 decimals) representing one ticket tier of an event. One whole token (1e18) is one ticket.
/// @dev Total supply is fixed at construction and minted to the organizer; there is no mint function.
///      Deploys its own SeatNFT and is that collection's sole minter. No owner, no admin.
contract TicketTier is ERC20 {
    /// @notice Smallest unit that redeems for one seat.
    uint256 public constant TICKET = 1e18;

    /// @notice Seat collection minted on redemption.
    SeatNFT public immutable seat;

    /// @notice Address that received the full fixed supply.
    address public immutable organizer;

    /// @notice Emitted when a ticket is burned and a seat is minted.
    /// @param holder Redeemer.
    /// @param tokenId Seat id minted to the redeemer.
    event Redeemed(address indexed holder, uint256 indexed tokenId);

    /// @notice Organizer address was zero.
    error ZeroOrganizer();

    /// @notice Ticket supply was zero.
    error ZeroSupply();

    /// @param name_ ERC20 name.
    /// @param symbol_ ERC20 symbol.
    /// @param organizer_ Receives `supplyTickets * TICKET`.
    /// @param supplyTickets Number of whole tickets to mint.
    /// @param seatName SeatNFT name.
    /// @param seatSymbol SeatNFT symbol.
    /// @param seatBaseURI SeatNFT base URI.
    constructor(
        string memory name_,
        string memory symbol_,
        address organizer_,
        uint256 supplyTickets,
        string memory seatName,
        string memory seatSymbol,
        string memory seatBaseURI
    ) ERC20(name_, symbol_) {
        if (organizer_ == address(0)) revert ZeroOrganizer();
        if (supplyTickets == 0) revert ZeroSupply();
        seat = new SeatNFT(seatName, seatSymbol, seatBaseURI, address(this));
        organizer = organizer_;
        _mint(organizer_, supplyTickets * TICKET);
    }

    /// @notice Burn one ticket (1e18) from the caller and mint them a seat.
    /// @dev Burns before the external mint; `_safeMint` may call `onERC721Received` on a contract caller.
    /// @return tokenId Seat id minted.
    function redeem() external returns (uint256 tokenId) {
        _burn(msg.sender, TICKET);
        tokenId = seat.mint(msg.sender);
        emit Redeemed(msg.sender, tokenId);
    }
}
