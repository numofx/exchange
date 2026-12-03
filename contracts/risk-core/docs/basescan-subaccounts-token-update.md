# Basescan token update: SubAccounts shows as Numo

Draft, 2026-12-03. Not submitted.

## What this changes, and what it can't

The SubAccounts NFT at `0x7019244E25FA416e6Ca2ed2F3cA25277aef72843` returns
`name() = "Lyra Margin Accounts"` and `symbol() = "LyraMarginNFTs"`. Both are immutable, so no
submission changes what a wallet reads from the contract.

A Basescan token update adds a Numo logo, project name, description and links to the token page
and its search results. Wallets that read `name()` directly (MetaMask, Rabby) will still say Lyra.
The contract name changes only in a full venue rebuild; see the note at the end.

## Step 1: prove ownership (creator signature)

SubAccounts has no `owner()`, so Basescan accepts only the **contract creator**:

- Creator: `0x2D724867d3AeD4A9F09c096B87F939285DD3AE2D` (keystore `numo-deployer`)
- Creation tx: `0xfb333c55b1e323af2678d7dbb95bbb9daded1833c663c920937e9933778c5027`

1. Sign in to basescan.org and open
   `https://basescan.org/verifyAddress/0x7019244E25FA416e6Ca2ed2F3cA25277aef72843`.
2. Choose **Sign Message Manually**. Basescan shows a message with a nonce.
3. Sign it locally. The key never leaves the machine and nothing is broadcast:

   ```sh
   cast wallet sign --account numo-deployer "<message exactly as Basescan shows it>"
   ```

4. Paste the signature back. The deployer holds about 0 ETH, and none is needed.

## Step 2: token update application

`https://basescan.org/tokenupdate/0x7019244E25FA416e6Ca2ed2F3cA25277aef72843`

| Field | Value |
|-------|-------|
| Request type | New/first-time token information |
| Token contract | `0x7019244E25FA416e6Ca2ed2F3cA25277aef72843` |
| Token standard | ERC-721 |
| Project name | Numo |
| Project display name for the token | Numo Margin Accounts |
| Official website | https://numofx.com |
| Official email | security@numofx.com |
| Logo | `numo-mark-256.png`, see below |
| Project sector | DeFi / Derivatives |

**Description** (Basescan's limit is about 300 characters):

> Numo is an onchain FX futures venue on Base. Each NFT in this collection is a Numo margin
> account: it holds a trader's collateral and futures positions. The on-chain name reads "Lyra
> Margin Accounts" because Numo's risk engine is built on Lyra v2's open-source contracts.

**Links:**

| Field | Value |
|-------|-------|
| Docs | https://docs.numofx.com |
| X (Twitter) | https://x.com/numoforex |

## Logo

- Basescan: `docs/imgs/overall/numo-mark-256.png` (256×256, transparent).
- Blockscout and OpenSea: `docs/imgs/overall/numo-mark-512.png`.

Both are the cube mark, cropped to it with an 8% margin; the source background was made transparent.

## Other places that show the name

- **Blockscout** (base.blockscout.com): a separate "token info" request at
  `https://base.blockscout.com/token-info` takes the same fields and the same creator signature.
- **OpenSea / NFT marketplaces:** the collection page can be claimed with the creator address and
  renamed there. This is optional; positions aren't traded as NFTs.

## For the next full rebuild

Set `name`/`symbol` to Numo in SubAccounts' constructor, and rename the Lyra EIP-712 domain in
the same pass. Doing it at any other time means redeploying the whole venue (assets, engines,
modules, books, custodians), and every user closing out and moving across.
