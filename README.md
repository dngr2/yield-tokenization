# Yield Tokenization (Pendle-lite)

A minimal, clean-room yield-tokenization protocol in Solidity. It wraps a
yield-bearing ERC-4626 vault ("SY") and splits it into a **Principal Token (PT)**
and a **Yield Token (YT)** that expire at a fixed maturity — the well-known
Pendle / Element yield-splitting model, reduced to its essentials.

- **Fixed-rate via PT.** Holding PT to maturity redeems the deposited principal
  regardless of how much yield the vault produced afterward — a fixed payoff.
- **Yield trading via YT.** YT collects the yield the SY generates from deposit
  until maturity. Buy YT to go long the yield rate; sell it to lock a fixed rate.
- **Bounded protocol fee** skimmed from claimed yield (`feeBps <= 500`, i.e. 5%).

Unaudited reference code. Not for production use.

## Model

The SY is an ERC-4626 vault share whose index — `convertToAssets(1e18)`, the
underlying-asset value of one share (scaled by 1e18) — rises monotonically as
yield accrues.

Depositing `syAmount` SY at index `I0` mints an **equal** amount of PT and YT,
denominated in the underlying principal `P = syAmount * I0 / 1e18`:

| Token | Represents | Redemption |
|-------|------------|------------|
| PT | principal `P` | `redeemPrincipal(pt)` after maturity → principal SY at the maturity index; or recombine with equal YT any time |
| YT | yield until maturity | `claimYield()` → accrued yield in SY, net of fee |

`totalSupply(PT) == totalSupply(YT)` at all times until PT is independently
redeemed after maturity. Before maturity the only way to reduce supply is
`redeem(amount)`, which burns an **equal** amount of PT + YT and returns the
principal SY.

## The yield accumulator (the crux)

The SY-denominated yield accruing to **one unit of YT** as the index moves from
`a` to `b (>= a)` is:

```
yield_SY(per YT) = 1e18 * (1/a - 1/b)
```

**Why:** one unit of YT (principal `1` underlying) is backed, at index `x`, by
`1e18 / x` SY (that is what redeems for `1` underlying). As the index rises from
`a` to `b`, the SY needed to cover the principal shrinks from `1e18/a` to
`1e18/b`; the freed `1e18*(1/a - 1/b)` SY is exactly the yield. Because
`convertToAssets(...)` at index `x` gives `x/1e18` underlying per SY, this freed
SY is worth precisely the extra underlying the position gained. No value is
invented.

This expression **telescopes**: `(1/a - 1/m) + (1/m - 1/b) = 1/a - 1/b`, so a
holder only needs the index at their **last checkpoint**, not the full history.

Per user we store:

- `userIndex[u]` — the index at their last checkpoint (0 = never held YT),
- `accrued[u]` — banked, not-yet-claimed gross yield (in SY).

**`_checkpoint(u)`** banks `balanceOf(u) * (recip(userIndex[u]) - recip(now))`
and advances `userIndex[u]` to the current index, where `recip(x) = 1e45 / x`
(1e45 for precision; the paired divisor is `1e27`).

### Why YT transfers are safe

`YieldToken._update` calls `market.checkpointYield` for **both** parties **before**
any mint / burn / transfer moves balances. Because the checkpoint reads the
*pre-change* balance:

- the **sender** banks all yield accrued on the tokens up to the transfer, then
  their `userIndex` resets — they cannot claim it twice and do not keep accruing
  on tokens they no longer hold;
- the **receiver** is checkpointed at their old balance and their `userIndex`
  resets to now, so they accrue **only from the transfer onward** — they cannot
  steal yield that accrued before they received the tokens.

A freshly minted holder starts at the current index; a burn banks the holder's
accrued yield before the tokens vanish (still claimable via `claimYield`).

## Conservation (no yield from nothing)

Yield is paid strictly out of the **pool surplus**. The SY that must be retained
to cover all outstanding PT is `ceil(totalPT * 1e18 / index)`; every claim is
clamped to `syBalance - reserved`. Recombination (`redeem`) and post-maturity
`redeemPrincipal` both draw exactly the principal SY. Therefore:

- the market always holds enough SY to cover outstanding PT, and
- total SY paid as yield + fees never exceeds the yield the SY actually produced.

These are enforced as fuzz **invariants** (`test/YieldSplitterInvariant.t.sol`):
`principalCovered`, `syConserved`, `noYieldFromNothing`, and the `PT == YT`
supply relation.

## Maturity

At maturity YT **stops accruing**. The index used for accrual is frozen at the
first state-changing interaction at/after `maturity` (`maturityIndex`); yield up
to that point remains claimable afterward. PT then redeems independently via
`redeemPrincipal` at the frozen index.

> Note: the freeze is captured lazily on first touch ≥ `maturity` (no historical
> index oracle exists on-chain). Conservation holds for any frozen value because
> both PT redemption and YT accrual use the same `maturityIndex`.

## Interface

```solidity
function split(uint256 syAmount) external returns (uint256 principal);
function claimYield() external returns (uint256 net);
function redeem(uint256 amount) external returns (uint256 syOut);            // equal PT+YT
function redeemPrincipal(uint256 ptAmount) external returns (uint256 syOut); // post-maturity, PT only

// views
function indexNow() external view returns (uint256);
function isExpired() external view returns (bool);
function pendingYield(address user) external view returns (uint256);   // gross, in SY
function impliedYield() external view returns (uint256);               // fractional yield since deploy (WAD)
function reservedForPrincipal() external view returns (uint256);
```

## Assumptions & scope

- The SY index is assumed **monotonically non-decreasing** (an accruing vault).
  A decreasing index (vault loss) is out of scope; accrual clamps to a
  non-negative delta but principal-coverage guarantees assume no loss.
- The underlying asset and SY are assumed to use **18 decimals**.
- Yield is paid in **SY** shares (not unwrapped underlying).
- **Unaudited.** Reference / educational code.

## Build & test

```bash
forge build --sizes
forge test
forge fmt --check
```

Largest runtime contract: `YieldSplitter`, ~6.2 KB — well under the EIP-170
24,576-byte limit.

## License

MIT.
