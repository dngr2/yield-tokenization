# Deployment

`script/Deploy.s.sol` deploys a `YieldSplitter` over an existing ERC-4626 SY
vault. The market deploys its own `PrincipalToken` and `YieldToken` in its
constructor.

## Prerequisites

- An ERC-4626 vault address (the SY) whose `convertToAssets` is monotonically
  non-decreasing and whose asset and shares use 18 decimals.
- A maturity timestamp strictly in the future.
- A fee recipient and a fee in basis points (`<= 500`).

## Environment

```bash
export PRIVATE_KEY=0x...           # deployer key
export SY_VAULT=0x...              # ERC-4626 vault (the SY)
export MATURITY=1767225600         # absolute expiry timestamp (seconds)
export FEE_RECIPIENT=0x...         # protocol fee recipient
export FEE_BPS=100                 # 1% (max 500)
export OWNER=0x...                 # owner (bounded fee/recipient control only)
export RPC_URL=https://...
```

## Simulate

```bash
forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL"
```

## Broadcast

```bash
forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL" --broadcast --verify
```

The script logs the `YieldSplitter`, `PT`, and `YT` addresses.

## After deploy

1. Approve the market to spend your SY, then `split(syAmount)` to mint PT + YT.
2. YT holders call `claimYield()` to collect accrued yield (net of fee).
3. Before maturity, `redeem(amount)` burns equal PT + YT for the principal SY.
4. After maturity, PT holders call `redeemPrincipal(ptAmount)`; YT holders can
   still `claimYield()` up to the maturity index.

The owner can only call `setFeeBps` (≤ 500) and `setFeeRecipient`. There is no
admin access to user principal.
