# CUR Protocol

CUR Protocol is a decentralized staking protocol that combines liquid staking with a Compound-style global reward index.

Users stake $CUR and receive $sCUR as a liquid staking receipt token. The protocol is organized into modular smart contracts with clearly defined responsibilities for staking, reward distribution, time-based locking, NFT permissions, and protocol revenue.

## Core Mechanisms

- **Liquid Staking**
  - Stake $CUR and receive $sCUR.
  - $sCUR is minted based on the current exchange rate (not hardcoded 1:1) to prevent arbitrage and dilution.
  - $sCUR remains transferable as a liquid staking receipt.

- **Dynamic Exchange Rate**
  - The amount of $sCUR does not automatically increase when protocol revenue is generated (no rebase).
  - Instead, protocol revenue increases the underlying $CUR backing the system.
  - The economic value of $sCUR is reflected through the dynamic upward-only exchange rate.

- **Compound-style Reward Distribution**
  - Rewards are distributed using a global reward index.
  - User reward weight is determined by staking amount and lock bonus.
  - User weight affects reward distribution only, not the total amount of rewards released by the protocol.

- **Time-weighted Locking**
  - Longer lock periods provide higher reward weight coefficients (1.15x to 2.50x).
  - Lock durations range from 30 days to 730 days.
  - Early unlock is supported with a proportional penalty.

- **Dynamic NFT-based Lock Permissions**
  - NFTs serve as permission tickets for advanced lock tiers (TIER_MID unlocks 365 days, TIER_HIGH unlocks 730 days).
  - **Transfer-Aware Protection**: Protocol dynamically verifies the real-time `ownerOf` the NFT. If a user sells the NFT, their privilege is immediately revoked (though existing locked positions retain their historical weight snapshots).
  - **Seamless Takeover**: The new buyer of the NFT can seamlessly bind it and inherit the privileges.
  - **Anti-DoS**: NFT contract calls are wrapped in `try/catch` to prevent malicious NFTs from locking protocol functions.

- **Protocol Revenue Rebate**
  - Protocol revenue (external donations, unlock penalties, confiscated rewards, and idle emissions) is routed to the `RevenueRebatePool`.
  - The pool uses a physical balance-based injection mechanism to guarantee that all collected revenue is fully injected into `CURStaking`, directly boosting the $sCUR exchange rate.

---

## Project Structure

```
cur-protocol/
├── src/
│ ├── core/
│ │ ├── CURToken.sol 
│ │ ├── sCUR.sol
│ │ ├── EcosystemNFT.sol
│ │ └── CURStaking.sol 
│ ├── modules/
│ │ ├── IncentiveGauge.sol
│ │ ├── RevenueRebatePool.sol 
│ │ ├── veCURLock.sol 
│ │ ├── NFTChecker.sol 
│ │ └── Airdrop.sol
│ └── interfaces/
│ ├── ICURStaking.sol
│ ├── IIncentiveGauge.sol
│ └── ...
├── test/
│ ├── CURToken.t.sol
│ ├── sCUR.t.sol
│ ├── CURStaking.t.sol
│ └── ...
├── script/
│ └── Deploy.s.sol
├── foundry.toml
└── README.md
```

---

## Architecture

The protocol is organized into several modular smart contracts with clearly separated responsibilities:

```mermaid
graph TD

    CURToken --> CURStaking
    CURStaking --> sCUR
    CURStaking --> IncentiveGauge
    CURStaking --> veCURLock
    CURStaking --> RevenueRebatePool
    
    IncentiveGauge --> sCUR
    IncentiveGauge --> veCURLock
    IncentiveGauge --> RevenueRebatePool
    
    veCURLock --> IncentiveGauge
    veCURLock --> NFTChecker
    NFTChecker --> veCURLock
    
    RevenueRebatePool --> sCUR
    RevenueRebatePool --> CURStaking
```
---
                       
## Core & Module Contracts

| Contract | Description | 
|-----------|------|
| `CURToken.sol` | ERC-20 base governance and reward token (Fixed supply: 100M). | 
| `sCUR.sol` | ERC-20 liquid staking receipt token representing staked CUR. |
| `CURStaking.sol` | Core staking contract for depositing CUR and minting sCUR. | 
| `IncentiveGauge.sol` | Manages inflation emissions and distributes CUR rewards based on locked weight. |
| `veCURLock.sol` | Manages time-based lock commitments and calculates bonus multipliers. | 
| `NFTChecker.sol` | Validates dynamic NFT ownership and enforces max lock duration tiers. |
| `RevenueRebatePool.sol` | Collects protocol revenue/penalties and injects them to increase the sCUR exchange rate. |
| `EcosystemNFT.sol` | ERC-721 collections representing ecosystem achievements and permissions. |
| `Airdrop.sol` | Community airdrop distribution mechanism. |

---

## Liquid Staking Model

When a user deposits $CUR, the protocol mints $sCUR at a 1:1 ratio.

100 CUR deposited
        ↓
100 sCUR minted

The amount of $sCUR represents the user's staking position.

However, the economic value of $sCUR can increase through protocol revenue.

---
## Exchange Rate

The protocol tracks the amount of underlying $CUR and the total $sCUR supply.

$$
exchangeRate = \frac{totalUnderlying \times PRECISION}{totalSupply(sCUR)}
$$

For example:
**Initial:**

totalUnderlying = 1,000 CUR
totalSupply     = 1,000 sCUR

exchangeRate = 1.00 CUR / sCUR

**After the protocol generates 100 CUR of revenue:**
totalUnderlying = 1,100 CUR
totalSupply     = 1,000 sCUR

exchangeRate = 1.10 CUR / sCUR

**Therefore:**
1 sCUR = 1.10 CUR
100 sCUR = 110 CUR

**The important distinction is:**
sCUR quantity  → represents staking principal
exchange rate  → represents current economic value

---
### Global Reward Index

CUR Protocol uses a Compound-style global reward index to distribute staking rewards.

During each reward period, the total amount of newly released rewards is determined solely by the protocol's emission schedule:

$$ R_{total}=EmissionRate\times\Delta t $$

Where:

EmissionRate is the protocol's reward emission rate.
Δt is the elapsed time since the previous reward update.
The total emitted rewards are independent of the total weighted stake.

Each user's effective reward weight is calculated as:

$$ W_i = S_i \times B_i $$

Where:

$S_i$ is the user's effective staked amount.
$B_i$ is the user's lock-based bonus coefficient.
$W_i$ is the user's effective reward weight.

The global reward index is then updated according to:

$$ \boxed{ \Delta Index= \frac{R_{total}}{W_{total}} } $$

where:

$$ W_{total}=\sum_{i=1}^{n}W_i $$

A user's reward is calculated from their effective weight and the change in the global reward index:

$$ \boxed{ Reward_i=W_i\times\Delta Index } $$

Therefore:

$$ Reward_i = R_{total} \times \frac{W_i}{W_{total}} $$

This ensures that increasing a user's weight only changes their share of the reward pool; it does not increase the total amount of rewards emitted by the protocol.

## Installation

Install dependencies
```bash
forge install
```

Build
```bash
forge build
```

---

## Testing

Run all tests
```bash
forge test
```

Run with verbosity
```bash
forge test -vv
```

Run specific test
```bash
forge test --match-test test_Stake_Success -vv
```

Gas report
```bash
forge test --gas-report
```

Coverage
```bash
forge coverage
```
