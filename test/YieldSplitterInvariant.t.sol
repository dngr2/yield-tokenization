// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {YieldSplitter} from "../src/YieldSplitter.sol";
import {PrincipalToken} from "../src/PrincipalToken.sol";
import {YieldToken} from "../src/YieldToken.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockYieldVault} from "./mocks/MockYieldVault.sol";

/// @notice Handler that drives split/claim/redeem/transfer/grow-index/warp and
///         tracks ghost totals for conservation checks.
contract Handler is Test {
    uint256 internal constant WAD = 1e18;

    YieldSplitter public market;
    MockYieldVault public vault;
    PrincipalToken public PT;
    YieldToken public YT;
    uint256 public maturity;

    address[] public actors;
    address internal currentActor;

    // Ghost accounting (all in SY).
    uint256 public ghostSyIn; // SY deposited via split
    uint256 public ghostSyOut; // SY paid out (redeem + claims net + fees)

    modifier useActor(uint256 seed) {
        currentActor = actors[seed % actors.length];
        vm.startPrank(currentActor);
        _;
        vm.stopPrank();
    }

    constructor(YieldSplitter _market, MockYieldVault _vault, uint256 _maturity) {
        market = _market;
        vault = _vault;
        PT = _market.PT();
        YT = _market.YT();
        maturity = _maturity;

        for (uint256 i = 0; i < 4; i++) {
            address a = address(uint160(0x1000 + i));
            actors.push(a);
            vault.mintShares(a, 1_000_000e18);
            vm.prank(a);
            IERC20(address(vault)).approve(address(market), type(uint256).max);
        }
    }

    function split(uint256 seed, uint256 amount) external useActor(seed) {
        if (block.timestamp >= maturity) return;
        amount = bound(amount, 1e12, 100_000e18);
        if (IERC20(address(vault)).balanceOf(currentActor) < amount) return;
        market.split(amount);
        ghostSyIn += amount;
    }

    function claim(uint256 seed) external useActor(seed) {
        uint256 before = IERC20(address(vault)).balanceOf(currentActor);
        uint256 feeBefore = IERC20(address(vault)).balanceOf(market.feeRecipient());
        market.claimYield();
        uint256 got = IERC20(address(vault)).balanceOf(currentActor) - before;
        uint256 feeGot = IERC20(address(vault)).balanceOf(market.feeRecipient()) - feeBefore;
        ghostSyOut += got + feeGot;
    }

    function redeem(uint256 seed, uint256 amount) external useActor(seed) {
        uint256 maxAmt = _min(PT.balanceOf(currentActor), YT.balanceOf(currentActor));
        if (maxAmt == 0) return;
        amount = bound(amount, 1, maxAmt);
        uint256 before = IERC20(address(vault)).balanceOf(currentActor);
        market.redeem(amount);
        ghostSyOut += IERC20(address(vault)).balanceOf(currentActor) - before;
    }

    function redeemPrincipal(uint256 seed, uint256 amount) external useActor(seed) {
        if (block.timestamp < maturity) return;
        uint256 bal = PT.balanceOf(currentActor);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        uint256 before = IERC20(address(vault)).balanceOf(currentActor);
        market.redeemPrincipal(amount);
        ghostSyOut += IERC20(address(vault)).balanceOf(currentActor) - before;
    }

    function transferYT(uint256 seed, uint256 toSeed, uint256 amount) external useActor(seed) {
        address to = actors[toSeed % actors.length];
        uint256 bal = YT.balanceOf(currentActor);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        YT.transfer(to, amount);
    }

    function growIndex(uint256 bps) external {
        // Keep the index in a realistic band (<= ~100x). A monotonic accruing
        // vault never balloons to astronomical multiples.
        if (vault.index() >= 100e18) return;
        bps = bound(bps, 0, 2000); // up to +20% per step
        vault.growIndex(bps);
    }

    function warp(uint256 dt) external {
        dt = bound(dt, 0, 30 days);
        vm.warp(block.timestamp + dt);
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function actorsLength() external view returns (uint256) {
        return actors.length;
    }
}

contract YieldSplitterInvariantTest is StdInvariant, Test {
    uint256 internal constant T0 = 1_000_000;
    uint256 internal constant WAD = 1e18;

    MockERC20 internal asset;
    MockYieldVault internal vault;
    YieldSplitter internal market;
    Handler internal handler;
    uint256 internal maturity;

    function setUp() public {
        vm.warp(T0);
        asset = new MockERC20("Asset", "AST");
        vault = new MockYieldVault(IERC20(address(asset)));
        maturity = T0 + 180 days;
        market = new YieldSplitter(IERC4626(address(vault)), maturity, address(0xFEE), 300, address(this));

        handler = new Handler(market, vault, maturity);

        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = Handler.split.selector;
        selectors[1] = Handler.claim.selector;
        selectors[2] = Handler.redeem.selector;
        selectors[3] = Handler.redeemPrincipal.selector;
        selectors[4] = Handler.transferYT.selector;
        selectors[5] = Handler.growIndex.selector;
        selectors[6] = Handler.warp.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @notice The market always holds enough SY to cover outstanding PT.
    function invariant_principalCovered() public view {
        uint256 syHeld = IERC20(address(vault)).balanceOf(address(market));
        assertGe(syHeld, market.reservedForPrincipal(), "principal under-collateralised");
    }

    /// @notice SY is conserved: what came in equals what is held plus what left.
    ///         (No SY minted from nothing.)
    function invariant_syConserved() public view {
        uint256 syHeld = IERC20(address(vault)).balanceOf(address(market));
        // held + paid-out == deposited (exact ERC20 accounting)
        assertEq(syHeld + handler.ghostSyOut(), handler.ghostSyIn(), "SY not conserved");
    }

    /// @notice Total SY paid out as yield (claims + fees) never exceeds the yield
    ///         the SY actually generated, i.e. deposits minus principal still owed.
    function invariant_noYieldFromNothing() public view {
        uint256 syHeld = IERC20(address(vault)).balanceOf(address(market));
        uint256 reserved = market.reservedForPrincipal();
        uint256 surplus = syHeld > reserved ? syHeld - reserved : 0;
        // Everything currently pending must be payable from the surplus.
        uint256 pendingSum;
        uint256 n = handler.actorsLength();
        for (uint256 i = 0; i < n; i++) {
            pendingSum += market.pendingYield(handler.actors(i));
        }
        assertLe(pendingSum, surplus + 1e6, "pending exceeds surplus");
    }

    /// @notice PT and YT supplies are equal until independent post-maturity PT
    ///         redemption begins. Pre-maturity they must match exactly.
    function invariant_ptEqualsYtPreMaturity() public view {
        if (block.timestamp < maturity) {
            assertEq(market.PT().totalSupply(), market.YT().totalSupply(), "PT != YT pre-maturity");
        } else {
            // Post-maturity, PT can only fall below YT (redeemPrincipal burns PT).
            assertLe(market.PT().totalSupply(), market.YT().totalSupply(), "PT > YT post-maturity");
        }
    }
}
