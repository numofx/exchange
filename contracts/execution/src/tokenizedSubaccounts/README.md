# Tokenized SubAccounts

This directory contains the code for the Tokenized SubAccounts (TSA) feature. TSAs are a way to manage assets in an
automated way. Each TSA allows the depositing of an asset (or potentially multiple, not implemented) and logic that
allows for the trading of those assets via the matching contract system.

## Overview

Tokenized SubAccounts is a feature that allows users to manage their assets in an automated way.
Each subaccount can hold a different type of asset, and the assets in each subaccount are tokenized for easy tracking and management.

## Structure

The `tokenizedSubaccounts` directory is organized as follows:

- `BaseTSA.sol`, `BaseOnChainSigningTSA.sol`, `CollateralManagementTSA.sol`: the shared vault base: deposits, withdrawals,
  fees, signed actions and collateral management.
- `LevBasisTSA.sol`: a leveraged basis vault (spot against perps), the one concrete vault kept.
- `TSAShareHandler.sol`: batches share deposits and withdrawals; deployed on Base (`deployments/8453/matching.json`).
- `TSA.sol`: the vault's share token.

The covered-call (`CCTSA`) and principal-protected (`PPTSA`) vaults were removed with the options market's retirement
(2026-11-19); nothing deployed them. The shared tests in `test/tokenizedSubaccounts` run on `LevBasisTSA`.
