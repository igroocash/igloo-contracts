# Igloo Contracts

Igloo vaults on HyperEVM verify **Quantum proof** signatures using ML-DSA-44, the module-lattice signature scheme specified in NIST FIPS 204. HyperCore executes orders. The user's separate Hyperliquid trading wallet uses conventional ECDSA signatures for its balance, orders and trading settings. [NIST FIPS 204](https://doi.org/10.6028/NIST.FIPS.204)

## Vault and trading settlement

```text
Owner public key -> key publisher -> immutable public-key data
Owner creation signature + public-key data -> factory -> HyperEVM vault

Funding wallet -> native USDC deposit on HyperEVM -> vault's HyperCore Spot
Vault signature -> CoreWriter -> HyperCore order, cancellation or transfer
Vault signature -> exact Spot allocation -> separately proved trading wallet
Trading wallet signature -> HyperCore Exchange -> orders and trading settings
Vault collateral -> HyperEVM vault USDC -> signed payout to the exact recipient
```

The permissionless [key publisher](contracts/KeyBlobPublisher.sol) puts public-key data at a deterministic address using `CREATE2`. The [factory](contracts/AccountFactory.sol) requires a signature from that key to create a vault. The [vault](contracts/PostQuantumAccount.sol) checks the key data's code hash and verifies the domain, chain, vault, sequence number, expiry, action kind and hash of the exact payload. Key rotation also requires a proof from the replacement key. The owner signs each allocation and payout. A gas-only submitter can carry an already signed action, and the trading wallet's authority stops at its own account. [CoreWriter](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/interacting-with-hypercore)

Igloo creates and restores the private owner key in the browser. The encrypted `.txt` backup uses AES-256-GCM with a key derived from the backup password using PBKDF2-SHA-256. The publisher receives public-key data. The vault uses signed approvals to authorize exact actions.

The deposit path uses Circle-issued native USDC on HyperEVM. Igloo tracks the HyperEVM receipt and the attributable, spendable HyperCore credit separately. On withdrawal, a finalized native USDC transfer confirms the exact amount and recipient. [Circle native USDC deposit](https://developers.circle.com/cctp/howtos/transfer-usdc-from-hyperevm-to-hypercore)

## Mainnet contracts

HyperEVM, chain ID 999. The [deployment record](deployments/mainnet.json) contains finalized runtime bytecode for each address.

| Contract | What it does | Address |
| --- | --- | --- |
| Keccak helper | Hashing for signature verification | [`0xc9e43BcBB5E6709BF6E723a3dF9CCBDEB840b636`](https://hyperevmscan.io/address/0xc9e43BcBB5E6709BF6E723a3dF9CCBDEB840b636) |
| ML-DSA-44 verifier | Checks the signature against the published public key | [`0x8E5828914Ba607b988107842f07Cc85116411815`](https://hyperevmscan.io/address/0x8E5828914Ba607b988107842f07Cc85116411815) |
| Key publisher | Publishes public-key data on-chain | [`0x1FC5F407b7D46BE8631268dB3f4D0D1FF0C038C2`](https://hyperevmscan.io/address/0x1FC5F407b7D46BE8631268dB3f4D0D1FF0C038C2) |
| Vault factory | Creates and registers vaults | [`0xFD933D1340D4F561B21359A2907F5Da25311a4Ce`](https://hyperevmscan.io/address/0xFD933D1340D4F561B21359A2907F5Da25311a4Ce) |
| Verification vault | Enforces the owner's signature before executing an action | [`0x884CEc5E7087B7e3d95F2cCfA788cEEC4ef7F241`](https://hyperevmscan.io/address/0x884CEc5E7087B7e3d95F2cCfA788cEEC4ef7F241) |

## Verify the bytecode

With Node.js 24 and Solidity 0.8.30 installed, run:

```sh
node scripts/verify.mjs
```

The check rebuilds four contracts with Solidity 0.8.30, Cancun, via IR and 10,000 optimizer runs. It restores the immutable values recorded for the deployment and compares the resulting bytecode with the HyperEVM record. It checks the fifth runtime, the Keccak helper, against pinned upstream bytecode.

[Signature verifier source](vendor/fireblocks-evm-ml-dsa-verifier/src/MLDSA44Verifier.sol) | [Reproducible signature checks](https://github.com/igroocash/quantum-proof-perps)

## Telegram pairing and order drafts

The pairing and review flow has been tested locally. On the Igloo website, the registered vault key signs the exact pairing challenge with ML-DSA-44, and the selected trading wallet signs the same challenge using EIP-191, Ethereum's signed-message format. The grant lasts three minutes and can be used once. The challenge binds the chain, vault, trading wallet, Telegram user, Igloo app, permissions, expiry and unique challenge. Reconnect replaces the old link. Unlinking or rotating the vault key ends it. [EIP-191](https://eips.ethereum.org/EIPS/eip-191)

```text
Telegram /connect -> Igloo website -> vault proof + wallet proof -> linked session
Telegram order draft -> exact market, side and terms -> Igloo site review
Separate wallet approval on site -> signed Hyperliquid order -> HyperCore
```

The linked session can read the linked account and prepare market or limit drafts. Igloo review shows the stored market, side, order type, leverage, amount and any limit price for that account. Trading authority stays with the separate wallet signature on the site.

## Elysium infrastructure

Four reusable contracts are deployed and finalized on Elysium mainnet, chain ID 99901. The [Elysium deployment record](deployments/elysium-mainnet.json) lists the Keccak helper, ML-DSA-44 verifier, key publisher and drand verifier with their deployment transactions, block hashes and runtime hashes. The bytecode command above covers the five HyperEVM entries.

## Elysium revenue preview

Staking is closed. The token-bound staking, revenue splitter, draw and buyback contracts are prelaunch. The four Elysium deployments provide reusable primitives for this separate application.

```text
Collected Hyperliquid builder fees -> HyperEVM -> Relay -> Elysium HYPE
Collected Igloo-token creator fees on Montra -----------> Elysium HYPE
Attributed receipt -> source-specific ML-DSA proof -> revenue splitter
    50%  Igloo treasury
    20%  Igloo-token buyback and burn
    24%  regular staking rewards
     6%  one-winner staking draw
```

The [splitter preview source](contracts/elysium/IglooRevenueSplitter.sol) emits the Relay marker and credits the received HYPE in one call. The receipt authorization binds the chain, splitter, deposit, source, sender, amount, receipt ID and expiry. After the source-specific signature is checked, the receipt can fund the split once. Only attributable, confirmed receipts count toward revenue.

The staking design uses 288 snapshots per 72-hour period, one every 15 minutes. Average stake is the sum of all snapshots divided by 288, including zero balances. Regular rewards are proportional to that average. Draw weights start at 1 and add an average-stake bonus up to 0.15, a time bonus up to 0.10 scaled by the share of occupied snapshots, and a lock bonus up to 0.20. The lock bonus averages the flexible, seven-day and 15-day rates (0, 0.10 and 0.20) across the staked balances in the snapshots. Each wallet's chance is its weight divided by total eligible weight, and its weight is capped at 1.45.

At the cutoff, the stake inputs and funded pool are fixed. A prescribed future round of League of Entropy's three-second drand `evmnet` beacon supplies the draw. The Elysium verifier checks the beacon's classical BN254 BLS signature, the basis for publicly verifying the randomness. The draw maps that randomness to one wallet and awards it 20% of the staking pool. [drand evmnet](https://docs.drand.love/developer/)

© 2026 Igloo. [License](LICENSE) | [Attribution](NOTICE.md)
