# Pitch — Yield Tokenization

## The idea

Yield-bearing tokens bundle two very different things into one asset: a
**principal** you want back, and a **variable yield** whose rate you may want to
lock, sell, or speculate on. This protocol separates them.

Deposit a yield-bearing ERC-4626 vault share and receive two tradable tokens
that expire at a fixed maturity:

- **PT (Principal Token)** — redeems 1:1 for your principal at maturity,
  independent of future yield. Buying PT at a discount and holding to maturity is
  a **fixed-rate** position.
- **YT (Yield Token)** — collects all the yield the deposit earns until maturity.
  It is a pure, leveraged claim on the yield rate.

Selling YT locks in a fixed rate today; buying YT goes long the rate. That is the
core primitive behind fixed-income and rate markets in DeFi (Pendle, Element).

## Why this implementation

- **Correct yield accounting.** A telescoping reciprocal-index accumulator pays
  each YT holder exactly the SY freed as the index rises, with a per-holder
  checkpoint on every mint / burn / transfer. Transferring YT can neither
  double-claim nor steal already-accrued yield — proven by an adversarial test.
- **Conservation, enforced.** Yield is paid only from the pool surplus over the
  SY reserved for principal. Fuzz invariants assert the market always covers
  outstanding PT and never pays out more yield than the SY generated.
- **Bounded, non-custodial.** The owner can only tune a capped fee (≤ 5%) and its
  recipient. There is no admin path to user principal.
- **Small and legible.** ~6 KB core contract, custom errors, ReentrancyGuard,
  SafeERC20, full Foundry unit + invariant coverage, gas snapshot, CI.

## Status

Clean-room reference implementation. Fully tested, **unaudited**. Assumes a
monotonic 18-decimal SY. A natural next step is an AMM to price PT/YT and realize
the implied fixed rate on-chain.
