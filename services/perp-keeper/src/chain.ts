import {
  decodeEventLog,
  pad,
  createPublicClient,
  createWalletClient,
  defineChain,
  http,
  parseAbi,
  type Address,
  type Hex,
  type Transport,
} from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { base } from 'viem/chains';

import type { CollateralAsset, CollateralConfig } from './collateral.js';
import type { Config } from './config.js';
import type { AccountView, CollateralView } from './decide.js';
import type { StackHealth } from './health.js';
import { optionExpiry, planOptionSettlement, type OptionHolding, type OptionSweepPlan } from './options.js';
import { readAtOrAfter } from './pinned-read.js';

export const auctionAbi = parseAbi([
  'function startAuction(uint256 accountId, uint256 scenarioId)',
  'function convertToInsolventAuction(uint256 accountId)',
  'function terminateAuction(uint256 accountId)',
  'function bid(uint256 accountId, uint256 bidderId, uint256 percentOfAccount, int256 priceLimit, uint256 expectedLastTradeId) returns (uint256, uint256, uint256)',
  'function getMarginAndMarkToMarket(uint256 accountId, uint256 scenarioId) view returns (int256 mm, int256 bm, int256 mtm)',
  'function getAuction(uint256 accountId) view returns ((uint256 accountId, uint256 scenarioId, bool insolvent, bool ongoing, uint256 cachedMM, uint256 startTime, uint256 reservedCash))',
  'function getAuctionStatus(uint256 accountId) view returns (bool canTerminate, int256 markToMarket, int256 maintenanceMargin, int256 bufferMargin)',
  'function getCurrentBidPrice(uint256 accountId) view returns (int256)',
  'function getMaxProportion(uint256 accountId, uint256 scenarioId) view returns (uint256)',
  'function totalInsolventMM() view returns (uint256)',
  // Every custom error on the auction path (DutchAuction, SRM/BaseManager, CashAsset,
  // SecurityModule, feeds, perp), so a revert decodes to a name instead of a bare selector.
  'error BLF_DataExpired()',
  'error BLF_DataTooOld()',
  'error BLF_DuplicatedSigner()',
  'error BLF_InvalidRequiredSigners()',
  'error BLF_InvalidSignature()',
  'error BLF_InvalidSigner()',
  'error BLF_InvalidTimestamp()',
  'error BLF_NotEnoughSigners()',
  'error BLF_SignatureSignersLengthMismatch()',
  'error BM_AccountUnderLiquidation()',
  'error CLF_DataTooOld()',
  'error CLF_InvalidPrice()',
  'error BM_AdjustmentsPaused()',
  'error BM_AssetCapExceeded()',
  'error BM_GuardianOnly()',
  'error BM_InvalidBidPortion()',
  'error BM_InvalidLiquidation()',
  'error BM_InvalidMaxAccountSize()',
  'error BM_MinOIFeeTooHigh()',
  'error BM_NotImplemented()',
  'error BM_OnlyAccounts()',
  'error BM_OnlyLiquidationModule()',
  'error BM_UnauthorizedCall()',
  'error CA_DonateBalanceNotAuthorized()',
  'error CA_ForceWithdrawNegativeBalance()',
  'error CA_ForceWithdrawNotAuthorized()',
  'error CA_InterestAccrualStale(uint256 lastUpdatedAt, uint256 currentTimestamp)',
  'error CA_InvalidSubId()',
  'error CA_NotAccount()',
  'error CA_NotLiquidationModule()',
  'error CA_OnlyAccountOwner()',
  'error CA_SmFeeInvalid(uint256 fee)',
  'error CA_UnknownManager()',
  'error CA_WithdrawBlockedByOngoingAuction()',
  'error DA_AccountIsAboveMaintenanceMargin()',
  'error DA_AccountIsBelowMaintenanceMargin()',
  'error DA_AmountIsZero()',
  'error DA_AuctionAlreadyInInsolvencyMode()',
  'error DA_AuctionAlreadyStarted()',
  'error DA_AuctionCannotTerminate()',
  'error DA_AuctionNotStarted()',
  'error DA_AuctionShouldBeTerminated()',
  'error DA_BidderInsolvent()',
  'error DA_CannotBidWithDifferentManager()',
  'error DA_InsufficientCash()',
  'error DA_InvalidBidderPortfolio()',
  'error DA_InvalidBufferMarginParameter()',
  'error DA_InvalidLastTradeId()',
  'error DA_InvalidParameter()',
  'error DA_InvalidPercentage()',
  'error DA_InvalidWithdrawBlockThreshold()',
  'error DA_NotOngoingAuction()',
  'error DA_NotWhitelistedManager()',
  'error DA_OngoingSolventAuction()',
  'error DA_OnlyManager()',
  'error DA_PriceLimitExceeded()',
  'error DA_ReservedCashGreaterThanMtM()',
  'error DA_ScenarioIdNotWorse()',
  'error DA_SenderNotOwner()',
  'error DA_SolventAuctionEnded()',
  'error PA_InvalidConvergencePeriod()',
  'error PA_InvalidImpactPrices()',
  'error PA_InvalidRateBounds()',
  'error PA_InvalidStaticInterestRate()',
  'error PA_InvalidSubId()',
  'error PA_WrongManager()',
  'error SM_BalanceBelowPCRMStaticCashOffset(uint256 cashBalance, uint256 staticCashOffset)',
  'error SM_NotWhitelisted()',
  'error SRM_InvalidBaseDiscountFactor()',
  'error SRM_InvalidDepegParams()',
  'error SRM_InvalidOptionMarginParams()',
  'error SRM_InvalidOracleContingencyParams()',
  'error SRM_InvalidPerpMarginParams()',
  'error SRM_MarketNotCreated()',
  'error SRM_NoForwardPrice()',
  'error SRM_NoNegativeCash()',
  'error SRM_NotAccounts()',
  'error SRM_NotWhitelistManager()',
  'error SRM_PortfolioBelowMargin()',
  'error SRM_TooManyAssets()',
  'error SRM_UnsupportedAsset()',
]);

/** Gas sent as a percentage of the estimate. */
const GAS_HEADROOM_PCT = 150n;
/**
 * And never less than this much over it: the perp cash's interest accrual costs a roughly fixed ~59k
 * gas when the estimate's block skipped it (CngnPerpStackFork
 * .testDepositGasDependsOnWhetherTheCashWasTouchedThisBlock), so a percentage is thinnest on the
 * smallest calls -- the funding transfer into a bid account among them.
 */
const GAS_HEADROOM_MIN = 100_000n;

export function withGasHeadroom(estimate: bigint): bigint {
  const scaled = (estimate * GAS_HEADROOM_PCT) / 100n;
  return scaled > estimate + GAS_HEADROOM_MIN ? scaled : estimate + GAS_HEADROOM_MIN;
}

const subAccountsAbi = parseAbi([
  'function getBalance(uint256 accountId, address asset, uint256 subId) view returns (int256)',
  'function createAccount(address owner, address manager) returns (uint256)',
  'function ownerOf(uint256 accountId) view returns (address)',
  'function manager(uint256 accountId) view returns (address)',
  'function lastAccountId() view returns (uint256)',
  'function getAccountBalances(uint256 accountId) view returns ((address asset, uint256 subId, int256 balance)[])',
  'function submitTransfer((uint256 fromAcc, uint256 toAcc, address asset, uint256 subId, int256 amount, bytes32 assetData) assetTransfer, bytes managerData) returns (uint256)',
  'event AccountCreated(address indexed owner, uint256 indexed accountId, address indexed manager)',
]);
const cashAbi = parseAbi([
  'function getCashToStableExchangeRate() view returns (uint256)',
  'function temporaryWithdrawFeeEnabled() view returns (bool)',
]);
const perpAbi = parseAbi([
  'function getIndexPrice() view returns (uint256, uint256)',
  'function totalPosition(address manager) view returns (uint256)',
  'function totalPositionCap(address manager) view returns (uint256)',
  'function isDisabled() view returns (bool)',
]);
const settleAbi = parseAbi(['function settlePerpsWithIndex(uint256 accountId)']);
const settleOptionsAbi = parseAbi(['function settleOptions(address option, uint256 accountId)']);
const optionAbi = parseAbi(['function calcSettlementValue(uint256 subId, int256 balance) view returns (int256 payout, bool priceSettled)']);
const spotFeedAbi = parseAbi(['function getSpot() view returns (uint256, uint256)', 'error CLF_DataTooOld()', 'error CLF_InvalidPrice()']);

/** Multicall3, at the same address on Base and on every fork of it. */
export const MULTICALL3: Address = '0xcA11bde05977b3631167028862bE2a173976CA11';
/** Calldata bytes per multicall: about 900 accounts' manager and owner reads in one eth_call. */
const DISCOVERY_BATCH_BYTES = 64_000;

export type AuctionCall =
  | { functionName: 'startAuction'; args: readonly [bigint, bigint] }
  | { functionName: 'convertToInsolventAuction'; args: readonly [bigint] }
  | { functionName: 'terminateAuction'; args: readonly [bigint] }
  | { functionName: 'bid'; args: readonly [bigint, bigint, bigint, bigint, bigint] };

export function createKeeperChain(config: Config, transportOverride?: Transport) {
  const transport = transportOverride ?? http(config.RPC_URL);
  const chain =
    config.CHAIN_ID === base.id
      ? base
      : defineChain({
          id: config.CHAIN_ID,
          name: `chain-${config.CHAIN_ID}`,
          nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
          rpcUrls: { default: { http: [config.RPC_URL] } },
        });
  // Reads made in the same tick go out as one Multicall3 eth_call (viem's default 1 KB of calldata a batch), so a
  // pass that reads every account at once costs a few requests, not one per read. A chain without Multicall3
  // configured (a test chain) reads one call at a time, as before.
  const client = createPublicClient({ chain, transport, batch: { multicall: true } });
  const keeper = privateKeyToAccount(config.KEEPER_KEY as Hex);
  const wallet = createWalletClient({ account: keeper, chain, transport });

  // The highest block a keeper transaction has landed in. The RPC is load-balanced, and a node behind the
  // one that returned the receipt answers a call at "latest" with the state before it: the bid simulated
  // against a bid account whose funding it has not seen, the next bid sized from cash already spent. Every
  // read, simulation and estimate is made at an explicit block no older than this; a node without the block
  // refuses it and is retried (readAtOrAfter), rather than answering stale.
  let landed = 0n;
  const noteLanded = (block: bigint) => {
    if (block > landed) landed = block;
  };
  const readBlock = async (): Promise<bigint | undefined> => {
    if (landed === 0n) return undefined;
    const head = await client.getBlockNumber({ cacheTime: 0 });
    return head > landed ? head : landed;
  };
  const pinned = async <T>(run: (at: { blockNumber?: bigint }) => Promise<T>): Promise<T> => readAtOrAfter(await readBlock(), run);
  const read = (<T>(args: object) => pinned((at) => client.readContract({ ...args, ...at } as never) as Promise<T>)) as typeof client.readContract;
  const pinnedEstimate = ((args: object) => pinned((at) => client.estimateContractGas({ ...args, ...at } as never))) as typeof client.estimateContractGas;
  const simulate = ((args: object) => pinned((at) => client.simulateContract({ ...args, ...at } as never))) as typeof client.simulateContract;
  const ethBalance = (address: Address) => pinned((at) => client.getBalance({ address, ...at }));

  const accounts = new Set<bigint>();
  /** Accounts the keeper itself owns under MANAGER: its funding account and every bid account. */
  const ownAccounts = new Set<bigint>([config.KEEPER_ACCOUNT]);
  // Bid accounts that were created but never bid from (funding or the bid itself failed): still
  // cash-only, so still valid bidders. Reused before creating another.
  const spareBidAccounts: bigint[] = [];

  async function send(request: Parameters<typeof wallet.writeContract>[0]) {
    // Every keeper transaction touches the perp cash (bid-account funding moves it directly), so
    // every one carries the same headroom as the auction calls.
    const estimate = await pinnedEstimate(request as never);
    const hash = await wallet.writeContract({ ...request, gas: withGasHeadroom(estimate) } as never);
    // checkReplacement off: behind a load-balanced RPC viem's replacement check throws on a landed tx (execution/src/receipt.ts)
    const receipt = await client.waitForTransactionReceipt({ hash, timeout: 60_000, checkReplacement: false });
    if (receipt.status !== 'success') throw new Error(`transaction reverted on chain: ${hash}`);
    noteLanded(receipt.blockNumber);
    return receipt;
  }

  async function balance(accountId: bigint, asset: Address): Promise<bigint> {
    return read({
      address: config.SUB_ACCOUNTS,
      abi: subAccountsAbi,
      functionName: 'getBalance',
      args: [accountId, asset, 0n],
    });
  }

  async function optional<T>(read: () => Promise<T>): Promise<T | null> {
    try {
      return await read();
    } catch {
      return null;
    }
  }

  /**
   * One asset's USD price, 18dp. The perp index (cNGN) throws as it always has: it is the same index the
   * margin read uses, so a failure here is a failure there. A spot feed (EURC) that reverts -- a stale
   * Chainlink round, CLF_DataTooOld -- is null instead, so that only accounts actually holding the asset
   * are held back by it (decide: "cannot price").
   */
  async function readPrice(asset: CollateralConfig): Promise<bigint | null> {
    if (asset.price.kind === 'perpIndex') {
      const [indexPrice] = await read({ address: asset.price.address, abi: perpAbi, functionName: 'getIndexPrice' });
      return indexPrice;
    }
    const address = asset.price.address;
    const spot = await optional(() => read({ address, abi: spotFeedAbi, functionName: 'getSpot' }));
    return spot === null ? null : spot[0];
  }

  /**
   * Every configured collateral the account holds, with its price; empty when it holds none (or none is
   * configured). An asset's price is read only for an account that holds it.
   */
  async function readCollateral(accountId: bigint): Promise<CollateralView[]> {
    const held: CollateralView[] = [];
    for (const asset of config.COLLATERAL) {
      const amount = await balance(accountId, asset.escrow);
      if (amount <= 0n) continue;
      held.push({ asset: asset.asset, amount, price: await readPrice(asset) });
    }
    return held;
  }

  /** A fresh cash-only account under MANAGER, owned by the keeper, to bid from. */
  async function createAccount(): Promise<bigint> {
    const created = await send({
      account: keeper,
      chain,
      address: config.SUB_ACCOUNTS,
      abi: subAccountsAbi,
      functionName: 'createAccount',
      args: [keeper.address, config.MANAGER],
    });
    const log = created.logs
      .map((entry) => {
        try {
          return decodeEventLog({ abi: subAccountsAbi, data: entry.data, topics: entry.topics });
        } catch {
          return null;
        }
      })
      .find((event) => event?.eventName === 'AccountCreated');
    if (!log || log.eventName !== 'AccountCreated') throw new Error('createAccount emitted no AccountCreated');
    ownAccounts.add(log.args.accountId);
    return log.args.accountId;
  }

  return {
    keeper,

    /**
     * Every account MANAGER manages, read from SubAccounts' own state: `lastAccountId`, then each account's manager
     * and owner in one multicall. It replaced a scan of AccountCreated and AccountManagerChanged logs on 2026-11-14:
     * the public Base RPC refuses eth_getLogs at any range, and a keyed plan bills a log query heavily. Accounts are
     * numbered from 1 and never burned, so the id range is complete, and a node that lags only delays an account by a
     * pass instead of skipping it for good, as a missed log did.
     */
    async discoverAccounts(): Promise<bigint[]> {
      const last = await client.readContract({ address: config.SUB_ACCOUNTS, abi: subAccountsAbi, functionName: 'lastAccountId' });
      const ids = Array.from({ length: Number(last) }, (_, i) => BigInt(i + 1));
      const reads = await client.multicall({
        multicallAddress: MULTICALL3,
        allowFailure: false,
        batchSize: DISCOVERY_BATCH_BYTES,
        contracts: ids.flatMap((id) => [
          { address: config.SUB_ACCOUNTS, abi: subAccountsAbi, functionName: 'manager', args: [id] } as const,
          { address: config.SUB_ACCOUNTS, abi: subAccountsAbi, functionName: 'ownerOf', args: [id] } as const,
        ]),
      });
      accounts.clear();
      ids.forEach((id, i) => {
        const [manager, owner] = [reads[2 * i] as Address, reads[2 * i + 1] as Address];
        if (manager.toLowerCase() !== config.MANAGER.toLowerCase()) return;
        accounts.add(id);
        if (owner.toLowerCase() === keeper.address.toLowerCase()) ownAccounts.add(id);
      });
      // The security module's account, the engine's VM pool and the keeper's own are never the keeper's to
      // liquidate; its own are watched in readHealth instead.
      return [...accounts]
        .filter((id) => id !== config.SECURITY_MODULE_ACCOUNT && id !== config.POOL_ACCOUNT && !ownAccounts.has(id))
        .sort((a, b) => (a < b ? -1 : 1));
    },

    /**
     * An account under the SRM, funded from the keeper's funding account, to bid from.
     * DutchAuction only accepts a bidder holding nothing but cash (DA_InvalidBidderPortfolio), so a
     * bid account is used for one landed bid: afterwards it holds the inherited position, and the
     * funding account stays cash-only and able to fund the next. A spare (never bid from) is reused
     * first, so failed attempts do not leave an account behind each time.
     */
    async createBidAccount(cash: bigint): Promise<bigint> {
      const spare = spareBidAccounts.pop();
      const accountId = spare ?? (await createAccount());
      try {
        await send({
          account: keeper,
          chain,
          address: config.SUB_ACCOUNTS,
          abi: subAccountsAbi,
          functionName: 'submitTransfer',
          args: [
            { fromAcc: config.KEEPER_ACCOUNT, toAcc: accountId, asset: config.CASH, subId: 0n, amount: cash, assetData: pad('0x', { size: 32 }) },
            '0x',
          ],
        });
      } catch (error) {
        spareBidAccounts.push(accountId);
        throw error;
      }
      return accountId;
    },

    /** Returns a bid account whose bid did not land: it holds only cash, so it can bid again. */
    releaseBidAccount(accountId: bigint): void {
      spareBidAccounts.push(accountId);
    },

    /**
     * The funding account must be the keeper's own and under this SRM. One opened through the app
     * or SubAccountCreator is held by Matching, not the keeper EOA, and every bid-account funding
     * transfer from it reverts (NotEnoughSubIdOrAssetAllowances). Checked each pass so /health, and
     * with it the enable and index-step gates, fail on it.
     */
    async assertFundingAccount(): Promise<void> {
      const [owner, manager] = await Promise.all([
        read({ address: config.SUB_ACCOUNTS, abi: subAccountsAbi, functionName: 'ownerOf', args: [config.KEEPER_ACCOUNT] }),
        read({ address: config.SUB_ACCOUNTS, abi: subAccountsAbi, functionName: 'manager', args: [config.KEEPER_ACCOUNT] }),
      ]);
      if (owner.toLowerCase() !== keeper.address.toLowerCase()) {
        throw new Error(`KEEPER_ACCOUNT #${config.KEEPER_ACCOUNT} is owned by ${owner}, not the keeper ${keeper.address}: it cannot fund bids`);
      }
      if (manager.toLowerCase() !== config.MANAGER.toLowerCase()) {
        throw new Error(`KEEPER_ACCOUNT #${config.KEEPER_ACCOUNT} is under ${manager}, not MANAGER ${config.MANAGER}`);
      }
    },


    /**
     * Everything decide() needs about one account. Throws if margin cannot be read (stale feeds), except
     * when the account holds a collateral whose own feed is what fails: the engine values it with that
     * feed, so its margin reverts with it. That account comes back with its unpriced collateral and zero
     * margins, for decide() to hold back ("cannot price") rather than for the pass to call it unreadable.
     */
    async readAccount(accountId: bigint): Promise<AccountView> {
      let margins: readonly [bigint, bigint, bigint];
      try {
        margins = await read({
          address: config.AUCTION,
          abi: auctionAbi,
          functionName: 'getMarginAndMarkToMarket',
          args: [accountId, 0n],
        });
      } catch (error) {
        const collateral = await optional(() => readCollateral(accountId));
        if (collateral === null || !collateral.some((held) => held.price === null)) throw error;
        const auction = await read({ address: config.AUCTION, abi: auctionAbi, functionName: 'getAuction', args: [accountId] });
        return {
          accountId,
          mm: 0n,
          bm: 0n,
          mtm: 0n,
          auction: { ongoing: auction.ongoing, insolvent: auction.insolvent, reservedCash: auction.reservedCash, startTime: auction.startTime },
          canTerminate: false,
          bidPrice: null,
          maxProportion: null,
          collateral,
        };
      }
      const [mm, bm, mtm] = margins;
      const auction = await read({
        address: config.AUCTION,
        abi: auctionAbi,
        functionName: 'getAuction',
        args: [accountId],
      });
      const view: AccountView = {
        accountId,
        mm,
        bm,
        mtm,
        auction: { ongoing: auction.ongoing, insolvent: auction.insolvent, reservedCash: auction.reservedCash, startTime: auction.startTime },
        canTerminate: false,
        bidPrice: null,
        maxProportion: null,
        collateral: await readCollateral(accountId),
      };
      if (!auction.ongoing) return view;

      const [status, bidPrice, maxProportion] = await Promise.all([
        read({ address: config.AUCTION, abi: auctionAbi, functionName: 'getAuctionStatus', args: [accountId] }),
        optional(() => read({ address: config.AUCTION, abi: auctionAbi, functionName: 'getCurrentBidPrice', args: [accountId] })),
        auction.insolvent
          ? Promise.resolve(null)
          : optional(() => read({ address: config.AUCTION, abi: auctionAbi, functionName: 'getMaxProportion', args: [accountId, 0n] })),
      ]);
      return { ...view, canTerminate: status[0], bidPrice, maxProportion };
    },

    /**
     * `--settle-frozen`: after the vault has frozen the perp (perp.disable(), the runbook's step past
     * INDEX_STEP_MAX_BPS), settles every account still holding it at the frozen price, which deletes
     * the position. The cap may only be cut to 0 once this has run: an account still holding the perp
     * when OI is above the cap cannot deposit or withdraw. An account mid-auction cannot be settled
     * (BM_AccountUnderLiquidation): it is skipped and reported, for the keeper's normal passes to
     * finish or terminate its auction first. Run until both lists are empty.
     */
    async settleFrozenPositions(dryRun: boolean): Promise<{ settled: bigint[]; underLiquidation: bigint[] }> {
      const perp = config.PERP;
      if (perp === undefined) throw new Error('--settle-frozen needs PERP: this keeper is configured with no perp');
      const disabled = await read({ address: perp, abi: perpAbi, functionName: 'isDisabled' });
      if (!disabled) throw new Error('the perp is not disabled: --settle-frozen only runs after the vault freezes it');
      const settled: bigint[] = [];
      const underLiquidation: bigint[] = [];
      // Every account under the SRM, the keeper's own bid accounts included: they hold positions too.
      const candidates = [...new Set([...(await this.discoverAccounts()), ...ownAccounts])];
      for (const accountId of candidates) {
        if ((await balance(accountId, perp)) === 0n) continue;
        const auction = await read({ address: config.AUCTION, abi: auctionAbi, functionName: 'getAuction', args: [accountId] });
        if (auction.ongoing) {
          underLiquidation.push(accountId);
          continue;
        }
        settled.push(accountId);
        if (dryRun) continue;
        await send({ account: keeper, chain, address: config.MANAGER, abi: settleAbi, functionName: 'settlePerpsWithIndex', args: [accountId] });
      }
      return { settled, underLiquidation };
    },

    /**
     * Settles every account holding an expired option whose price is fixed (options.ts), for each OPTION. Reads every
     * account under the manager, the keeper's own bid accounts included (they can inherit options from a bid). Nothing
     * is read when no OPTION is configured. Returns the plan, with what it sent (or would, on a dry run).
     */
    async settleExpiredOptions(dryRun: boolean): Promise<OptionSweepPlan & { sent: string[]; nowSec: bigint }> {
      if (config.OPTIONS.length === 0) return { settle: [], awaiting: [], sent: [], nowSec: 0n };
      const nowSec = (await client.getBlock({ blockTag: 'latest' })).timestamp;
      const options = new Set(config.OPTIONS.map((o) => o.toLowerCase()));
      const holdings: OptionHolding[] = [];
      const candidates = [...new Set([...(await this.discoverAccounts()), ...ownAccounts])];
      for (const accountId of candidates) {
        const balances = await read({ address: config.SUB_ACCOUNTS, abi: subAccountsAbi, functionName: 'getAccountBalances', args: [accountId] });
        for (const b of balances) {
          if (!options.has(b.asset.toLowerCase()) || b.balance === 0n || optionExpiry(b.subId) > nowSec) continue;
          const [, priceSettled] = await read({ address: b.asset, abi: optionAbi, functionName: 'calcSettlementValue', args: [b.subId, b.balance] });
          holdings.push({ account: accountId, option: b.asset, subId: b.subId, balance: b.balance, priceSettled });
        }
      }
      const plan = planOptionSettlement(holdings, nowSec);
      const sent: string[] = [];
      for (const { account, option } of plan.settle) {
        if (dryRun) continue;
        const receipt = await send({ account: keeper, chain, address: config.MANAGER, abi: settleOptionsAbi, functionName: 'settleOptions', args: [option as Address, account] });
        sent.push(receipt.transactionHash);
      }
      return { ...plan, sent, nowSec };
    },

    /** The chain id the RPC itself reports, for the startup check against CHAIN_ID. */
    async rpcChainId(): Promise<number> {
      return client.getChainId();
    },

    async keeperCash(): Promise<bigint> {
      return balance(config.KEEPER_ACCOUNT, config.CASH);
    },

    /** Each configured collateral across every keeper-owned account: what liquidations have paid it in so far. */
    async keeperCollateral(): Promise<Partial<Record<CollateralAsset, bigint>>> {
      const inventory: Partial<Record<CollateralAsset, bigint>> = {};
      for (const asset of config.COLLATERAL) {
        const held = await Promise.all([...ownAccounts].map((id) => balance(id, asset.escrow)));
        inventory[asset.asset] = held.reduce((sum, amount) => sum + amount, 0n);
      }
      return inventory;
    },

    async readHealth(): Promise<StackHealth> {
      const own = [...ownAccounts];
      const perp = config.PERP;
      const [ownPerp, ownMargins] = await Promise.all([
        // an engine with no perp (v2): nothing to inherit
        Promise.all(own.map((id) => (perp === undefined ? Promise.resolve(0n) : balance(id, perp)))),
        Promise.all(
          own.map((id) =>
            optional(() =>
              read({ address: config.AUCTION, abi: auctionAbi, functionName: 'getMarginAndMarkToMarket', args: [id, 0n] }),
            ),
          ),
        ),
      ]);
      const keeperAccountsUnderMargin = own.filter((_, i) => {
        const margins = ownMargins[i];
        return margins !== null && margins !== undefined && margins[0] < 0n;
      });
      const futures = await Promise.all(
        config.FUTURES.map(async (future) => {
          const [totalPosition, totalPositionCap] = await Promise.all([
            read({ address: future, abi: perpAbi, functionName: 'totalPosition', args: [config.MANAGER] }),
            read({ address: future, abi: perpAbi, functionName: 'totalPositionCap', args: [config.MANAGER] }),
          ]);
          return { future, totalPosition, totalPositionCap };
        }),
      );
      const [securityModuleCash, totalInsolventMM, cashExchangeRate, temporaryWithdrawFeeEnabled, keeperCash, keeperEthWei, totalPosition, totalPositionCap, keeperCollateral] =
        await Promise.all([
          balance(config.SECURITY_MODULE_ACCOUNT, config.CASH),
          read({ address: config.AUCTION, abi: auctionAbi, functionName: 'totalInsolventMM' }),
          read({ address: config.CASH, abi: cashAbi, functionName: 'getCashToStableExchangeRate' }),
          read({ address: config.CASH, abi: cashAbi, functionName: 'temporaryWithdrawFeeEnabled' }),
          balance(config.KEEPER_ACCOUNT, config.CASH),
          ethBalance(keeper.address),
          perp === undefined ? Promise.resolve(0n) : read({ address: perp, abi: perpAbi, functionName: 'totalPosition', args: [config.MANAGER] }),
          perp === undefined ? Promise.resolve(0n) : read({ address: perp, abi: perpAbi, functionName: 'totalPositionCap', args: [config.MANAGER] }),
          this.keeperCollateral(),
        ]);
      return {
        securityModuleCash,
        totalInsolventMM,
        cashExchangeRate,
        temporaryWithdrawFeeEnabled,
        keeperCash,
        keeperEthWei,
        keeperPerpPosition: ownPerp.reduce((sum, position) => sum + position, 0n),
        keeperCollateral,
        keeperAccountsUnderMargin,
        totalPosition,
        totalPositionCap,
        futures,
      };
    },

    /**
     * Simulates the call against the current chain, then sends it unless dry-running. A call that
     * would revert is reported, never sent: the state it was decided on has already moved.
     */
    async execute(call: AuctionCall, dryRun: boolean): Promise<{ sent: Hex | null }> {
      const params = {
        account: keeper,
        address: config.AUCTION,
        abi: auctionAbi,
        ...(call as { functionName: 'bid'; args: readonly [bigint, bigint, bigint, bigint, bigint] }),
      };
      const { request } = await simulate(params);
      if (dryRun) return { sent: null };
      // Auction calls settle interest and funding first, which depend on the block's timestamp, so
      // gas estimated against one block can fall short in the next. A liquidation that runs out of
      // gas is the failure a keeper exists to prevent: send with headroom.
      const estimate = await pinnedEstimate(params);
      const hash = await wallet.writeContract({ ...request, gas: withGasHeadroom(estimate) });
      // checkReplacement off: behind a load-balanced RPC viem's replacement check throws on a landed tx (execution/src/receipt.ts)
      const receipt = await client.waitForTransactionReceipt({ hash, timeout: 60_000, checkReplacement: false });
      if (receipt.status !== 'success') throw new Error(`${call.functionName} reverted on chain: ${hash}`);
      noteLanded(receipt.blockNumber);
      return { sent: hash };
    },
  };
}

export type KeeperChain = ReturnType<typeof createKeeperChain>;
