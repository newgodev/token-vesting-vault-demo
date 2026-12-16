# TokenVestingVault — Production ERC-20 Cliff & Linear Vesting Vault

Security-hardened Solidity `0.8.22` token vesting & claim contract built for Web3 token launches, team/advisor locks, and milestone escrow streams on any EVM L2 (**Base, Arbitrum, Optimism, Polygon, BSC**).

## Features
- Multi-schedule & single-transaction **batch vesting creation** (`createBatchSchedules`).
- **Cliff + linear per-second vesting** with exact pro-rata math.
- Optional **revocability with strict vested-amount protection** (revoking refunds ONLY unvested tokens; already-vested tokens remain 100% claimable by the beneficiary).
- Hardened safety: `nonReentrant`, USDT void-return ERC-20 wrapper, fee-on-transfer rejection, 2-step ownership transfer, and strict `totalLockedObligations` solvency protection on `recoverERC20`.
- **9/9 Foundry unit + 256-run fuzz tests PASS** proving exact wei-level conservation (`refunded + claimed == amount`).

```bash
forge build
forge test -vv
```