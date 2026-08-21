// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {PrincipalToken} from "./PrincipalToken.sol";
import {YieldToken} from "./YieldToken.sol";
import {IYieldSplitter} from "./interfaces/IYieldSplitter.sol";

/// @title YieldSplitter (Pendle-lite market)
/// @notice Splits a yield-bearing ERC-4626 vault share ("SY") into a Principal
///         Token (PT) and a Yield Token (YT) that expire at a fixed maturity.
///
/// Model
/// -----
/// The SY is an ERC-4626 vault whose `convertToAssets(1e18)` ("index") rises
/// monotonically as yield accrues; it is the underlying-asset value of one SY
/// share (scaled by 1e18). Depositing `syAmount` SY at index `I0` mints an equal
/// amount of PT and YT denominated in the *underlying* principal
/// `P = syAmount * I0 / 1e18`:
///   * PT redeems for that principal (in SY, at the maturity index) — a fixed
///     payoff, independent of further yield.
///   * YT collects the yield the SY generates from deposit until maturity.
///
/// Yield accounting (the crux)
/// ---------------------------
/// The SY-denominated yield accruing to one unit of YT as the index moves from
/// `a` to `b (>= a)` is `1e18 * (1/a - 1/b)` (derivation in README). This
/// telescopes, so per user we only need the index at their last checkpoint.
/// Every YT balance change (mint/burn/transfer) checkpoints the affected holders
/// *before* balances move (via {checkpointYield}), banking `accrued` and
/// resetting their `userIndex`. Therefore a transfer leaves pre-transfer yield
/// with the sender and lets the receiver accrue only from the transfer onward —
/// no double claim, no theft.
///
/// Conservation
/// ------------
/// Yield is paid out of the pool surplus only: the SY reserved to cover PT
/// principal is `ceil(totalPT * 1e18 / index)`, and claims are clamped to
/// `syBalance - reserved`. Recombination (equal PT+YT) and post-maturity PT
/// redemption both draw exactly the principal SY, so the market can always
/// cover outstanding PT and no yield is ever created from nothing.
///
/// Assumptions
/// -----------
/// The index is assumed monotonically non-decreasing (an accruing vault). A
/// decreasing index (vault loss) is out of scope; accrual math clamps to a
/// non-negative delta but principal-coverage guarantees assume no loss. The
/// underlying asset and SY are assumed to use 18 decimals. Unaudited reference.
contract YieldSplitter is IYieldSplitter, ReentrancyGuard, Ownable {
    using SafeERC20 for IERC20;

    /// @dev Fixed-point one (index scale and underlying/SY decimals).
    uint256 private constant WAD = 1e18;
    /// @dev High-precision numerator for the reciprocal index: `_recip(x) = 1e45 / x`.
    ///      Extra precision (over 1e36) keeps accrual rounding dust negligible.
    uint256 private constant RAY = 1e45;
    /// @dev Divisor pairing with {RAY} so `bal * (recip(a) - recip(b)) / RECIP_DIV`
    ///      equals `bal * 1e18 * (1/a - 1/b)` in SY.
    uint256 private constant RECIP_DIV = 1e27;
    /// @notice Basis-points denominator.
    uint256 public constant BPS = 10_000;
    /// @notice Hard cap on the protocol fee (5%).
    uint256 public constant MAX_FEE_BPS = 500;

    /// @notice The standardized-yield source (ERC-4626 vault share).
    IERC4626 public immutable SY;
    /// @notice The underlying asset of the SY vault.
    IERC20 public immutable asset;
    /// @notice Principal token minted by this market.
    PrincipalToken public immutable PT;
    /// @notice Yield token minted by this market.
    YieldToken public immutable YT;
    /// @notice Fixed expiry timestamp (absolute).
    uint256 public immutable maturity;
    /// @notice Index snapshotted at deployment (for {impliedYield}).
    uint256 public immutable startIndex;

    /// @notice Recipient of the protocol fee skimmed from claimed yield.
    address public feeRecipient;
    /// @notice Protocol fee in basis points, bounded by {MAX_FEE_BPS}.
    uint256 public feeBps;

    /// @notice Index frozen at the first interaction at/after maturity.
    uint256 public maturityIndex;
    /// @notice Whether {maturityIndex} has been captured.
    bool public maturityCaptured;

    /// @notice Index at each holder's last checkpoint (0 = never held YT).
    mapping(address => uint256) public userIndex;
    /// @notice Banked, not-yet-claimed gross yield (in SY) per holder.
    mapping(address => uint256) public accrued;

    event Split(address indexed user, uint256 syAmount, uint256 principal, uint256 index);
    event YieldClaimed(address indexed user, uint256 netAmount, uint256 fee);
    event Redeemed(address indexed user, uint256 amount, uint256 syOut);
    event PrincipalRedeemed(address indexed user, uint256 ptAmount, uint256 syOut, uint256 index);
    event MaturityCaptured(uint256 index);
    event FeeUpdated(uint256 feeBps);
    event FeeRecipientUpdated(address feeRecipient);

    error ZeroAmount();
    error NotExpired();
    error AlreadyExpired();
    error FeeTooHigh();
    error ZeroAddress();
    error OnlyYT();
    error NothingMinted();

    /// @param sy_ The ERC-4626 SY vault.
    /// @param maturity_ Absolute expiry timestamp (must be in the future).
    /// @param feeRecipient_ Recipient of protocol fees.
    /// @param feeBps_ Protocol fee in bps (<= {MAX_FEE_BPS}).
    /// @param owner_ Owner allowed to tune the bounded fee/recipient.
    constructor(IERC4626 sy_, uint256 maturity_, address feeRecipient_, uint256 feeBps_, address owner_)
        Ownable(owner_)
    {
        if (address(sy_) == address(0) || feeRecipient_ == address(0)) revert ZeroAddress();
        if (maturity_ <= block.timestamp) revert AlreadyExpired();
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();

        SY = sy_;
        asset = IERC20(sy_.asset());
        maturity = maturity_;
        feeRecipient = feeRecipient_;
        feeBps = feeBps_;

        uint256 idx = sy_.convertToAssets(WAD);
        startIndex = idx;

        PT = new PrincipalToken("Principal Token", "PT", address(this));
        YT = new YieldToken("Yield Token", "YT", address(this));
    }

    // --------------------------------------------------------------------- //
    //                                Core                                   //
    // --------------------------------------------------------------------- //

    /// @notice Deposit SY and mint an equal amount of PT and YT.
    /// @param syAmount Amount of SY shares to split.
    /// @return principal Amount of PT and YT minted (underlying-denominated).
    function split(uint256 syAmount) external nonReentrant returns (uint256 principal) {
        if (syAmount == 0) revert ZeroAmount();
        if (block.timestamp >= maturity) revert AlreadyExpired();

        uint256 idx = _indexForAccrual(); // == indexNow() pre-maturity
        principal = Math.mulDiv(syAmount, idx, WAD);
        if (principal == 0) revert NothingMinted();

        IERC20(address(SY)).safeTransferFrom(msg.sender, address(this), syAmount);

        // YT.mint checkpoints the receiver (pre-mint balance) via the transfer hook.
        PT.mint(msg.sender, principal);
        YT.mint(msg.sender, principal);

        emit Split(msg.sender, syAmount, principal, idx);
    }

    /// @notice Claim the caller's accrued yield (in SY), net of the protocol fee.
    /// @return net SY transferred to the caller.
    function claimYield() external nonReentrant returns (uint256 net) {
        _maybeCaptureMaturity();
        _checkpoint(msg.sender);

        uint256 gross = accrued[msg.sender];
        // Clamp to the pool surplus so principal-backing SY is never paid as yield.
        uint256 avail = _availableYieldSY();
        if (gross > avail) gross = avail;
        if (gross == 0) return 0;

        accrued[msg.sender] -= gross;

        uint256 fee = (gross * feeBps) / BPS;
        net = gross - fee;

        if (fee > 0) IERC20(address(SY)).safeTransfer(feeRecipient, fee);
        IERC20(address(SY)).safeTransfer(msg.sender, net);

        emit YieldClaimed(msg.sender, net, fee);
    }

    /// @notice Recombine equal PT+YT to reclaim principal SY (any time).
    /// @param amount Amount of PT and YT to burn.
    /// @return syOut SY returned to the caller.
    function redeem(uint256 amount) external nonReentrant returns (uint256 syOut) {
        if (amount == 0) revert ZeroAmount();
        _maybeCaptureMaturity();

        uint256 idx = _indexForAccrual();
        syOut = Math.mulDiv(amount, WAD, idx);

        uint256 bal = IERC20(address(SY)).balanceOf(address(this));
        if (syOut > bal) syOut = bal;

        // Burns checkpoint the holder (banking accrued YT yield) via the hook.
        PT.burn(msg.sender, amount);
        YT.burn(msg.sender, amount);

        IERC20(address(SY)).safeTransfer(msg.sender, syOut);
        emit Redeemed(msg.sender, amount, syOut);
    }

    /// @notice After maturity, redeem PT alone for its principal SY at the
    ///         maturity index.
    /// @param ptAmount Amount of PT to burn.
    /// @return syOut SY returned to the caller.
    function redeemPrincipal(uint256 ptAmount) external nonReentrant returns (uint256 syOut) {
        if (ptAmount == 0) revert ZeroAmount();
        if (block.timestamp < maturity) revert NotExpired();
        _maybeCaptureMaturity();

        uint256 idx = maturityIndex;
        syOut = Math.mulDiv(ptAmount, WAD, idx);

        uint256 bal = IERC20(address(SY)).balanceOf(address(this));
        if (syOut > bal) syOut = bal;

        PT.burn(msg.sender, ptAmount);

        IERC20(address(SY)).safeTransfer(msg.sender, syOut);
        emit PrincipalRedeemed(msg.sender, ptAmount, syOut, idx);
    }

    // --------------------------------------------------------------------- //
    //                          Yield accounting                             //
    // --------------------------------------------------------------------- //

    /// @inheritdoc IYieldSplitter
    /// @dev Called by the YT on every balance change. Also usable to poke.
    function checkpointYield(address user) external {
        if (msg.sender != address(YT)) revert OnlyYT();
        _maybeCaptureMaturity();
        _checkpoint(user);
    }

    /// @dev Bank the yield accrued to `user` since their last checkpoint and
    ///      advance their reference index. Uses the pre-change YT balance.
    function _checkpoint(address user) internal {
        uint256 idx = _indexForAccrual();
        uint256 last = userIndex[user];
        if (last == 0) {
            userIndex[user] = idx;
            return;
        }
        // Clamp a non-increasing delta to zero (fail-safe). The index is assumed
        // monotone; on a transient decrease (vault loss) we accrue nothing and
        // keep `last` at the prior peak, so checkpoints never underflow/brick and
        // loss-recovery is not paid out as yield (it restores PT backing instead).
        if (idx <= last) return;
        // idx > last here, so _recip(last) > _recip(idx).
        uint256 bal = YT.balanceOf(user);
        if (bal > 0) {
            accrued[user] += Math.mulDiv(bal, _recip(last) - _recip(idx), RECIP_DIV);
        }
        userIndex[user] = idx;
    }

    /// @dev Capture the maturity index on the first interaction at/after maturity.
    function _maybeCaptureMaturity() internal {
        if (block.timestamp >= maturity && !maturityCaptured) {
            maturityCaptured = true;
            maturityIndex = indexNow();
            emit MaturityCaptured(maturityIndex);
        }
    }

    /// @dev The index used for accrual: live before maturity, frozen after.
    function _indexForAccrual() internal view returns (uint256) {
        if (block.timestamp >= maturity) {
            return maturityCaptured ? maturityIndex : indexNow();
        }
        return indexNow();
    }

    /// @dev 1e36 / x — the reciprocal index in WAD-of-WAD fixed point.
    function _recip(uint256 x) internal pure returns (uint256) {
        return RAY / x;
    }

    /// @dev SY currently claimable as yield (pool surplus over principal).
    function _availableYieldSY() internal view returns (uint256) {
        uint256 bal = IERC20(address(SY)).balanceOf(address(this));
        uint256 reserved = _reservedForPrincipal();
        return bal > reserved ? bal - reserved : 0;
    }

    /// @dev SY that must be retained to cover all outstanding PT (rounded up).
    function _reservedForPrincipal() internal view returns (uint256) {
        return Math.mulDiv(PT.totalSupply(), WAD, _indexForAccrual(), Math.Rounding.Ceil);
    }

    // --------------------------------------------------------------------- //
    //                               Views                                   //
    // --------------------------------------------------------------------- //

    /// @notice Current SY index: underlying-asset value of one SY share (WAD).
    function indexNow() public view returns (uint256) {
        return SY.convertToAssets(WAD);
    }

    /// @notice Whether the market has reached maturity.
    function isExpired() public view returns (bool) {
        return block.timestamp >= maturity;
    }

    /// @notice Gross yield (in SY, before fee) currently claimable by `user`.
    function pendingYield(address user) external view returns (uint256) {
        uint256 idx = _indexForAccrual();
        uint256 last = userIndex[user];
        uint256 g = accrued[user];
        if (last != 0 && idx > last) {
            uint256 bal = YT.balanceOf(user);
            if (bal > 0) g += Math.mulDiv(bal, _recip(last) - _recip(idx), RECIP_DIV);
        }
        uint256 avail = _availableYieldSY();
        return g > avail ? avail : g;
    }

    /// @notice Fractional yield the SY has produced since deployment (WAD).
    ///         e.g. 5e16 == 5%.
    function impliedYield() external view returns (uint256) {
        uint256 idx = _indexForAccrual();
        if (idx <= startIndex) return 0;
        return Math.mulDiv(idx - startIndex, WAD, startIndex);
    }

    /// @notice SY that must be retained to cover outstanding PT principal.
    function reservedForPrincipal() external view returns (uint256) {
        return _reservedForPrincipal();
    }

    // --------------------------------------------------------------------- //
    //                            Admin (bounded)                            //
    // --------------------------------------------------------------------- //

    /// @notice Set the protocol fee (owner only, bounded by {MAX_FEE_BPS}).
    function setFeeBps(uint256 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh();
        feeBps = newFeeBps;
        emit FeeUpdated(newFeeBps);
    }

    /// @notice Set the fee recipient (owner only).
    function setFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();
        feeRecipient = newRecipient;
        emit FeeRecipientUpdated(newRecipient);
    }
}
