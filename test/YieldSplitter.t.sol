// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {YieldSplitter} from "../src/YieldSplitter.sol";
import {PrincipalToken} from "../src/PrincipalToken.sol";
import {YieldToken} from "../src/YieldToken.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockYieldVault} from "./mocks/MockYieldVault.sol";

contract YieldSplitterTest is Test {
    uint256 internal constant T0 = 1_000_000; // absolute base time
    uint256 internal constant ONE_YEAR = 365 days;
    uint256 internal constant WAD = 1e18;

    MockERC20 internal asset;
    MockYieldVault internal vault;
    YieldSplitter internal market;
    PrincipalToken internal PT;
    YieldToken internal YT;

    address internal owner = address(0xA11CE);
    address internal feeRecipient = address(0xFEE);
    address internal alice = address(0xA1);
    address internal bob = address(0xB0B);

    uint256 internal maturity;

    function setUp() public {
        vm.warp(T0);
        asset = new MockERC20("Asset", "AST");
        vault = new MockYieldVault(IERC20(address(asset)));
        maturity = T0 + ONE_YEAR;
        market = new YieldSplitter(IERC4626(address(vault)), maturity, feeRecipient, 100, owner); // 1% fee
        PT = market.PT();
        YT = market.YT();
    }

    // --------------------------------------------------------------------- //
    //                               Helpers                                 //
    // --------------------------------------------------------------------- //

    function _giveSY(address to, uint256 shares) internal {
        vault.mintShares(to, shares);
        vm.prank(to);
        IERC20(address(vault)).approve(address(market), type(uint256).max);
    }

    function _split(address who, uint256 shares) internal returns (uint256 principal) {
        _giveSY(who, shares);
        vm.prank(who);
        principal = market.split(shares);
    }

    function _grow(uint256 bps) internal {
        vault.growIndex(bps);
    }

    /// @dev Trigger the lazy maturity-index capture via a no-op interaction
    ///      (a zero-position claim from a non-participant).
    function _freezeAtMaturity() internal {
        vm.prank(address(0xDEAD));
        market.claimYield();
    }

    // --------------------------------------------------------------------- //
    //                                Split                                  //
    // --------------------------------------------------------------------- //

    function test_SplitMintsEqualPTYT() public {
        uint256 principal = _split(alice, 100e18);
        assertEq(principal, 100e18, "principal at index 1.0");
        assertEq(PT.balanceOf(alice), 100e18);
        assertEq(YT.balanceOf(alice), 100e18);
        assertEq(PT.totalSupply(), YT.totalSupply());
        assertEq(market.userIndex(alice), 1e18, "index snapshot");
        assertEq(IERC20(address(vault)).balanceOf(address(market)), 100e18, "SY held");
    }

    function test_SplitAtHigherIndex() public {
        _grow(2000); // index 1.2
        uint256 principal = _split(alice, 100e18);
        // principal = 100 * 1.2 = 120
        assertEq(principal, 120e18);
        assertEq(YT.balanceOf(alice), 120e18);
        assertEq(market.userIndex(alice), 1.2e18);
    }

    function test_SplitRevertsZero() public {
        _giveSY(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(YieldSplitter.ZeroAmount.selector);
        market.split(0);
    }

    function test_SplitRevertsAfterMaturity() public {
        _giveSY(alice, 1e18);
        vm.warp(maturity);
        vm.prank(alice);
        vm.expectRevert(YieldSplitter.AlreadyExpired.selector);
        market.split(1e18);
    }

    // --------------------------------------------------------------------- //
    //                          Yield accrual/claim                          //
    // --------------------------------------------------------------------- //

    function test_YieldAccruesAndClaims() public {
        _split(alice, 100e18);
        _grow(1000); // index 1.1

        // Expected gross yield in SY: freed principal-SY as index 1.0 -> 1.1.
        uint256 expectedGross = 100e18 - (100e18 * WAD) / 1.1e18; // ~9.0909e18
        uint256 pending = market.pendingYield(alice);
        assertApproxEqAbs(pending, expectedGross, 1e12, "pending gross");

        uint256 feeBps = market.feeBps();
        uint256 expFee = (pending * feeBps) / market.BPS();
        uint256 expNet = pending - expFee;

        vm.prank(alice);
        uint256 net = market.claimYield();

        assertApproxEqAbs(net, expNet, 1e12, "net to alice");
        assertApproxEqAbs(IERC20(address(vault)).balanceOf(alice), expNet, 1e12, "alice SY");
        assertApproxEqAbs(IERC20(address(vault)).balanceOf(feeRecipient), expFee, 1e12, "fee");
        // Nothing left pending right after claim.
        assertLe(market.pendingYield(alice), 1e6, "drained");
    }

    function test_ClaimZeroWhenNoYield() public {
        _split(alice, 100e18);
        vm.prank(alice);
        assertEq(market.claimYield(), 0);
    }

    function test_YieldProportionalToShare() public {
        _split(alice, 100e18);
        _split(bob, 300e18); // bob 3x alice, same entry index
        _grow(1000);

        uint256 pa = market.pendingYield(alice);
        uint256 pb = market.pendingYield(bob);
        assertApproxEqAbs(pb, pa * 3, 1e12, "bob 3x alice");
    }

    // --------------------------------------------------------------------- //
    //                          YT transfer safety                           //
    // --------------------------------------------------------------------- //

    function test_YTTransferSafety() public {
        _split(alice, 100e18);
        _grow(1000); // index 1.1 : alice earns ~9.09 SY

        uint256 aliceBefore = market.pendingYield(alice);
        assertGt(aliceBefore, 0);

        // Alice sends ALL her YT to Bob.
        vm.prank(alice);
        YT.transfer(bob, 100e18);

        // Alice keeps yield accrued before the transfer; Bob starts at ~0.
        assertApproxEqAbs(market.pendingYield(alice), aliceBefore, 1e12, "alice keeps pre-transfer yield");
        assertLe(market.pendingYield(bob), 1e6, "bob starts flat");

        // Grow more: only Bob accrues now.
        _grow(1000); // 1.1 -> 1.21
        uint256 aliceAfter = market.pendingYield(alice);
        uint256 bobAfter = market.pendingYield(bob);
        assertApproxEqAbs(aliceAfter, aliceBefore, 1e12, "alice static after giving up YT");
        assertGt(bobAfter, 0, "bob accrues post-transfer");

        // Conservation: neither can claim more than the SY yield generated.
        uint256 syHeld = IERC20(address(vault)).balanceOf(address(market));
        uint256 reserved = market.reservedForPrincipal();
        uint256 surplus = syHeld - reserved;
        assertLe(aliceAfter + bobAfter, surplus + 1e6, "no yield from nothing");

        // Both claim; totals do not exceed surplus.
        vm.prank(alice);
        uint256 an = market.claimYield();
        vm.prank(bob);
        uint256 bn = market.claimYield();
        // net (after 1% fee) sum <= surplus
        assertLe(an + bn, surplus, "claims bounded by surplus");
    }

    function test_YTTransferPartialNoDoubleClaim() public {
        _split(alice, 100e18);
        _grow(1000);
        uint256 aliceBefore = market.pendingYield(alice);

        vm.prank(alice);
        YT.transfer(bob, 40e18); // partial

        // Alice keeps her full pre-transfer accrual regardless of the send.
        assertApproxEqAbs(market.pendingYield(alice), aliceBefore, 1e12);
        assertLe(market.pendingYield(bob), 1e6);

        _grow(1000);
        // New yield splits 60/40 between alice and bob for the second step.
        uint256 aliceStep = market.pendingYield(alice) - aliceBefore;
        uint256 bobStep = market.pendingYield(bob);
        assertApproxEqAbs(aliceStep * 40, bobStep * 60, 1e14, "60/40 split of new yield");
    }

    // --------------------------------------------------------------------- //
    //                        Redeem (recombination)                         //
    // --------------------------------------------------------------------- //

    function test_RedeemPreMaturityReturnsPrincipal() public {
        _split(alice, 100e18);
        _grow(1000); // index 1.1

        // Recombine all: principal 100 underlying -> SY at 1.1 = 90.909 SY.
        uint256 expSY = (100e18 * WAD) / 1.1e18;
        vm.prank(alice);
        uint256 syOut = market.redeem(100e18);
        assertApproxEqAbs(syOut, expSY, 1e12, "principal SY back");
        assertEq(PT.balanceOf(alice), 0);
        assertEq(YT.balanceOf(alice), 0);
        // Accrued yield was banked on the YT burn and is still claimable.
        assertGt(market.pendingYield(alice), 0, "yield preserved after redeem");
    }

    function test_RedeemThenClaimConserves() public {
        _split(alice, 100e18);
        _grow(1000);
        vm.prank(alice);
        uint256 syOut = market.redeem(100e18);
        vm.prank(alice);
        uint256 net = market.claimYield();
        // Total SY out (principal + net yield) must not exceed the 100 deposited.
        assertLe(syOut + net, 100e18, "conserved");
        // And should be close to it (minus the fee skim).
        assertApproxEqAbs(syOut + net + IERC20(address(vault)).balanceOf(feeRecipient), 100e18, 1e12);
    }

    function test_RedeemRevertsZero() public {
        vm.prank(alice);
        vm.expectRevert(YieldSplitter.ZeroAmount.selector);
        market.redeem(0);
    }

    // --------------------------------------------------------------------- //
    //                       Post-maturity behaviour                         //
    // --------------------------------------------------------------------- //

    function test_RedeemPrincipalAfterMaturity() public {
        _split(alice, 100e18);
        _grow(1000); // 1.1 before maturity
        vm.warp(maturity);
        _freezeAtMaturity(); // capture index (1.1) at first touch >= maturity
        _grow(5000); // index jumps to 1.65 AFTER the freeze - must be ignored

        uint256 expSY = (100e18 * WAD) / 1.1e18; // uses frozen 1.1, not 1.65
        vm.prank(alice);
        uint256 syOut = market.redeemPrincipal(100e18);
        assertApproxEqAbs(syOut, expSY, 1e12, "principal at maturity index");
        assertEq(market.maturityIndex(), 1.1e18, "frozen index");
        assertEq(PT.balanceOf(alice), 0);
        // YT still outstanding (independent leg).
        assertEq(YT.balanceOf(alice), 100e18);
    }

    function test_RedeemPrincipalRevertsBeforeMaturity() public {
        _split(alice, 100e18);
        vm.prank(alice);
        vm.expectRevert(YieldSplitter.NotExpired.selector);
        market.redeemPrincipal(50e18);
    }

    function test_YTStopsAccruingAtMaturity() public {
        _split(alice, 100e18);
        _grow(1000); // 1.1 pre-maturity
        vm.warp(maturity);
        // First post-maturity interaction freezes the index at 1.1.
        vm.prank(alice);
        market.claimYield();

        uint256 pendingAfterClaim = market.pendingYield(alice);
        _grow(5000); // index up to 1.65 post-maturity
        // Pending must not grow after maturity.
        assertApproxEqAbs(market.pendingYield(alice), pendingAfterClaim, 1e6, "frozen after maturity");
    }

    function test_YTCanClaimUpToMaturityAfterExpiry() public {
        _split(alice, 100e18);
        _grow(1000); // 1.1
        uint256 expGross = 100e18 - (100e18 * WAD) / 1.1e18;
        vm.warp(maturity);
        _freezeAtMaturity(); // freeze at 1.1
        vm.warp(maturity + 10 days); // well past
        _grow(3000); // post-maturity growth ignored

        uint256 pending = market.pendingYield(alice);
        assertApproxEqAbs(pending, expGross, 1e12, "up-to-maturity yield claimable after expiry");
        vm.prank(alice);
        uint256 net = market.claimYield();
        assertGt(net, 0);
    }

    // --------------------------------------------------------------------- //
    //                             Fees / admin                              //
    // --------------------------------------------------------------------- //

    function test_SetFeeBpsBounded() public {
        vm.prank(owner);
        market.setFeeBps(500);
        assertEq(market.feeBps(), 500);

        vm.prank(owner);
        vm.expectRevert(YieldSplitter.FeeTooHigh.selector);
        market.setFeeBps(501);
    }

    function test_SetFeeOnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        market.setFeeBps(200);
    }

    function test_SetFeeRecipient() public {
        vm.prank(owner);
        market.setFeeRecipient(address(0x1234));
        assertEq(market.feeRecipient(), address(0x1234));

        vm.prank(owner);
        vm.expectRevert(YieldSplitter.ZeroAddress.selector);
        market.setFeeRecipient(address(0));
    }

    function test_ZeroFeePaysFullYield() public {
        vm.prank(owner);
        market.setFeeBps(0);
        _split(alice, 100e18);
        _grow(1000);
        uint256 pending = market.pendingYield(alice);
        vm.prank(alice);
        uint256 net = market.claimYield();
        assertApproxEqAbs(net, pending, 1e12);
        assertEq(IERC20(address(vault)).balanceOf(feeRecipient), 0);
    }

    // --------------------------------------------------------------------- //
    //                          Constructor guards                           //
    // --------------------------------------------------------------------- //

    function test_ConstructorRevertsPastMaturity() public {
        vm.expectRevert(YieldSplitter.AlreadyExpired.selector);
        new YieldSplitter(IERC4626(address(vault)), block.timestamp, feeRecipient, 100, owner);
    }

    function test_ConstructorRevertsFeeTooHigh() public {
        vm.expectRevert(YieldSplitter.FeeTooHigh.selector);
        new YieldSplitter(IERC4626(address(vault)), maturity, feeRecipient, 501, owner);
    }

    function test_ConstructorRevertsZeroAddress() public {
        vm.expectRevert(YieldSplitter.ZeroAddress.selector);
        new YieldSplitter(IERC4626(address(vault)), maturity, address(0), 100, owner);
    }

    // --------------------------------------------------------------------- //
    //                           Token guards                                //
    // --------------------------------------------------------------------- //

    function test_OnlyMarketMintsPT() public {
        vm.prank(alice);
        vm.expectRevert(PrincipalToken.OnlyMarket.selector);
        PT.mint(alice, 1e18);
    }

    function test_OnlyMarketMintsYT() public {
        vm.prank(alice);
        vm.expectRevert(YieldToken.OnlyMarket.selector);
        YT.mint(alice, 1e18);
    }

    function test_OnlyYTCanCheckpoint() public {
        vm.prank(alice);
        vm.expectRevert(YieldSplitter.OnlyYT.selector);
        market.checkpointYield(alice);
    }

    // --------------------------------------------------------------------- //
    //                                Views                                  //
    // --------------------------------------------------------------------- //

    function test_ImpliedYield() public {
        assertEq(market.impliedYield(), 0);
        _grow(500); // +5%
        assertApproxEqAbs(market.impliedYield(), 5e16, 1e10, "5% implied");
    }

    function test_IsExpired() public {
        assertFalse(market.isExpired());
        vm.warp(maturity);
        assertTrue(market.isExpired());
    }
}
