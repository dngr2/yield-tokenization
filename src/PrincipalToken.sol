// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title PrincipalToken (PT)
/// @notice The principal leg of a split position. Redeemable for the deposited
///         principal (in SY terms) at/after maturity, or by recombining with an
///         equal amount of YT before maturity.
/// @dev Mint/burn is restricted to the market (the YieldSplitter) that deploys it.
contract PrincipalToken is ERC20 {
    /// @notice The market authorised to mint and burn this token.
    address public immutable market;

    error OnlyMarket();

    modifier onlyMarket() {
        if (msg.sender != market) revert OnlyMarket();
        _;
    }

    constructor(string memory name_, string memory symbol_, address market_) ERC20(name_, symbol_) {
        market = market_;
    }

    /// @notice Mint PT. Market only.
    function mint(address to, uint256 amount) external onlyMarket {
        _mint(to, amount);
    }

    /// @notice Burn PT. Market only.
    function burn(address from, uint256 amount) external onlyMarket {
        _burn(from, amount);
    }
}
