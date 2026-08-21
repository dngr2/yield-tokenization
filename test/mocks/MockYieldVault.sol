// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Minimal ERC-4626-shaped yield vault with an explicit, monotonically
///         non-decreasing index (`convertToAssets(1e18)`). Tests grow the index
///         via {growIndex}/{setIndex} to simulate yield accrual.
/// @dev Only the surface the YieldSplitter uses is implemented; cast to
///      IERC4626 at the call site. 18-decimal asset and shares.
contract MockYieldVault is ERC20 {
    uint256 private constant WAD = 1e18;

    IERC20 private immutable _asset;
    /// @notice Underlying-asset value of 1e18 shares (WAD). Non-decreasing.
    uint256 public index;

    constructor(IERC20 asset_) ERC20("Mock SY Vault", "mSY") {
        _asset = asset_;
        index = WAD; // start at 1.0
    }

    function asset() external view returns (address) {
        return address(_asset);
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return (shares * index) / WAD;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        return (assets * WAD) / index;
    }

    /// @notice Deposit `assets` underlying, mint shares at the current index.
    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = convertToShares(assets);
        _asset.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    /// @notice Mint `shares` directly (test convenience) at the current index.
    function mintShares(address to, uint256 shares) external {
        _mint(to, shares);
    }

    /// @notice Multiply the index by (1 + bps/10000). Simulates yield.
    function growIndex(uint256 bps) external {
        index = index + (index * bps) / 10_000;
    }

    /// @notice Set the index directly. Reverts on a decrease (monotonicity).
    function setIndex(uint256 newIndex) external {
        require(newIndex >= index, "index must not decrease");
        index = newIndex;
    }

    /// @notice Force the index to any value, including a decrease. Test-only:
    ///         simulates a vault loss to exercise the accumulator's fail-safe.
    function forceIndex(uint256 newIndex) external {
        index = newIndex;
    }
}
