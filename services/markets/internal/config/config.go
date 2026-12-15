package config

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"os"
	"strconv"
	"strings"
	"time"
)

type Config struct {
	AppEnv              string
	APIAddr             string
	DatabaseURL         string
	MatcherPollInterval time.Duration
	// MatcherHealthAddr is where the matcher serves its own /healthz (MATCHER_HEALTH_ADDR, default
	// ":8082"); empty disables it.
	MatcherHealthAddr string
	ChainRPCURL       string
	// ChainRPCFallbackURL (CHAIN_RPC_FALLBACK_URL) is the keyed endpoint rpcfallback retries 429s on; the settlement
	// verifier also asks it directly before taking a transaction as never seen.
	ChainRPCFallbackURL    string
	ChainID                string
	MatchingAddress        string
	EnforceMatchingCustody bool
	// EnforceOrderSignatures rejects an order whose signature does not authorize its action.
	// Off by default: the digest must match ActionVerifier exactly, and a mismatch would reject
	// every order, so turn it on only after the mismatch logs show a clean run against real
	// traffic. Signatures are checked and logged either way.
	EnforceOrderSignatures bool
	// OffchainOrdersClosed (OFFCHAIN_ORDERS_CLOSED) refuses every new POST /orders with 410. The makers quote the
	// OnchainBook, not the off-chain matcher, so an order posted here rests unfilled. Cancels, reads and the
	// matcher's book indexing are unaffected.
	OffchainOrdersClosed bool
	// EnforceCancelSignatures rejects a cancel whose signature does not authorize it. Off by
	// default and rolled out the same way as EnforceOrderSignatures: the signature is checked and
	// logged either way, and enforcement is flipped on only once the logs show real clients are
	// signing cancels cleanly. Until a client sends a signature, an unsigned cancel is simply
	// unverifiable and — with enforcement off — still allowed, exactly as it is today.
	EnforceCancelSignatures bool
	TradeModuleAddress      string
	ExecutorURL             string
	ExecutorManagerData     string
	// ExecutorTimeout bounds the whole HTTP exchange with execution-service. It must
	// exceed that service's RECEIPT_TIMEOUT_MS whenever WAIT_FOR_RECEIPT is on: if the
	// matcher gives up first, the transaction is still in flight, the pair is released,
	// and the retry simulates against a nonce whose fill has not landed yet -- so it
	// passes, and a second verifyAndMatch goes out for a fill already broadcast.
	ExecutorTimeout time.Duration
	// WithdrawalModuleAddress is the WithdrawalModule every signed withdrawal must target. With
	// ExecutorWithdrawURL unset or this unset, POST /withdrawals answers 503.
	WithdrawalModuleAddress string
	// WithdrawalAssetAddresses are the wrapped assets a withdrawal may pay out of, lowercased:
	// WITHDRAWAL_ASSET_ADDRESSES, or by default the quote asset and the cNGN spot asset.
	WithdrawalAssetAddresses []string
	// ExecutorWithdrawURL is execution-service's POST /withdraw. Unlike ExecutorURL it is read by
	// the API process, not the matcher.
	ExecutorWithdrawURL string
	// ExecutorWithdrawTimeout bounds the forward to execution-service, which waits for the receipt.
	// It must exceed that service's WITHDRAWAL_RECEIPT_TIMEOUT_MS, or the API reports an unknown
	// outcome for a withdrawal that was about to land.
	ExecutorWithdrawTimeout time.Duration
	// BookTakeModuleAddress is BookTakeModule (contracts/execution, 2026-11-19): a signed take on an OnchainBook for
	// an account Matching holds. BookTakeBooks are the books POST /book-takes accepts (lowercased), and
	// ExecutorBookTakeURL execution-service's POST /book-take. Any of the three unset: the endpoint answers 503.
	BookTakeModuleAddress string
	BookTakeBooks         []string
	ExecutorBookTakeURL   string
	// CustodianAddress is BookCustodian (contracts/risk-core, docs/book-custodian-spec.md, deployed 2026-11-19).
	// POST /custodian relays its calls to ExecutorCustodianURL (execution-service's POST /custodian) for the books in
	// BookTakeBooks and the assets in CustodianAssets; GET /custodian/accounts indexes its events from
	// CustodianDeployBlock. Address or URL unset: both answer 503.
	CustodianAddress     string
	CustodianAssets      []string
	CustodianDeployBlock uint64
	ExecutorCustodianURL string
	// Signed deposits (POST /deposits), through the deployed DepositModule with the venue paying gas. Off unless
	// DEPOSITS_ENABLED; when on and anything below is missing, the endpoint answers 503 rather than half-check.
	DepositsEnabled bool
	// DepositModuleAddress is the DepositModule every signed deposit must target.
	DepositModuleAddress string
	// DepositAssetAddresses are the wrapped assets a deposit may pay into, lowercased: DEPOSIT_ASSET_ADDRESSES, or by
	// default the perp's CashAsset alone. The chain also accepts the cNGN escrow; this allowlist is what refuses it.
	DepositAssetAddresses []string
	// DepositManagerAddress is the only manager a new account may be opened under: DEPOSIT_MANAGER_ADDRESS, or by
	// default the perp SRM.
	DepositManagerAddress string
	// DepositMinAmount is the smallest deposit, in 6-decimal USDC base units (DEPOSIT_MIN_AMOUNT, default 10 USDC).
	DepositMinAmount *big.Int
	// DepositAssets is each depositable wrapped asset with its token's symbol and its own minimum, in the token's
	// 6-decimal base units: DEPOSIT_ASSETS as address:SYMBOL:minimum,... When unset, DepositAssetAddresses with
	// DepositMinAmount, as USDC. DepositAssetAddresses always lists the same addresses.
	DepositAssets []DepositAsset
	// DepositsPerOwnerPerMinute caps how often one owner can make the venue simulate, and pay gas for, a deposit.
	DepositsPerOwnerPerMinute int
	// DepositsPerOwnerPerHour caps the deposits one owner can have the venue submit in a rolling hour. Without it one
	// wallet at the per-minute rate could spend the executor's whole hourly budget and lock everyone else out.
	DepositsPerOwnerPerHour int
	// ExecutorDepositURL is execution-service's POST /deposit.
	ExecutorDepositURL string
	// ExecutorDepositTimeout must exceed execution-service's DEPOSIT_RECEIPT_TIMEOUT_MS.
	ExecutorDepositTimeout time.Duration
	// AlertWebhookURL is the ops webhook (ALERT_WEBHOOK_URL) the matcher posts settlement failures to. Empty: off.
	AlertWebhookURL     string
	ExpectedOrderOwner  string
	ExpectedOrderSigner string
	DeribitBaseURL      string
	DeribitWSURL        string

	CNGNSpotAssetAddress string
	// EURCSpotAssetAddress (EURC_SPOT_ASSET_ADDRESS) is EURC-USDC's WrappedERC20Asset escrow of Base
	// EURC, under the same MarginEngine, TradeModule and quote asset as cNGN spot. Empty: EURC-USDC is
	// not listed. A withdrawable asset by default when set.
	EURCSpotAssetAddress string
	// CNGNSpotDelisted (CNGN_SPOT_DELISTED) and EURCSpotDelisted (EURC_SPOT_DELISTED) take a spot market off
	// /markets and refuse its orders, the matcher loading it no more, while its escrow address stays: the
	// escrows are also what cNGN and EURC are deposited into and withdrawn from (withdrawalAssets), and futures
	// accounts hold them as collateral. Blanking the address instead would strand every holder.
	CNGNSpotDelisted bool
	EURCSpotDelisted bool
	// SpotMarginManagerAddress is the manager the spot markets' accounts live under (both cNGN-USDC and
	// EURC-USDC: they are under the same MarginEngine), when spot runs
	// on the perp stack (the unified account): set to the perp SRM so the venue refuses spot orders
	// while that SRM is paused and presents the manager to clients. Empty: spot's own stack.
	SpotMarginManagerAddress string

	// cNGN-PERP, on its own stack (risk-core CNGN_PERP_STACK.json and execution
	// CNGN_PERP_TRADE_MODULE.json). The TradeModule, CashAsset and SRM are the venue's shared stack:
	// spot and the future trade through that module and settle in that cash, and deposits default to
	// it. The asset is the listing. All four lists the perp; the three without the asset keeps the
	// shared stack with the perp delisted; none is neither. Anything else is refused: a partial set
	// would route orders through the wrong module or check them against the wrong manager.
	CNGNPerpAssetAddress       string
	CNGNPerpTradeModuleAddress string
	CNGNPerpCashAddress        string
	CNGNPerpSRMAddress         string
	// CNGNPerpCloseOnlyManager is a manager being wound down (the live SRM, after the MarginEngine
	// cutover): the matcher crosses a perp order from an account under it only if the fill reduces
	// that account's position. Unset, nothing is close-only and no account's manager is read.
	CNGNPerpCloseOnlyManager string
	// CNGNPerpCloseOnly makes the whole perp close-only: every perp order is taken as reduce-only (the
	// API refuses one that would open, add to or flip a position) and the matcher holds every perp leg,
	// resting ones included, to what reduces its account's position. For a perp with no market maker to
	// exit against. Exits stay open; nothing new can be opened. Do not turn it off before
	// numofx/trading-app#131: the trading app reads a /positions perp read failure (a 200 with the perp
	// keys absent) as a flat perp. Terraform refuses cngn_perp_close_only = false until then.
	CNGNPerpCloseOnly bool
	// CNGNPerpReopenAck (CNGN_PERP_REOPEN_ACK) must equal PerpReopenAck for a configured perp to boot
	// without close-only: see validatePerpStack.
	CNGNPerpReopenAck string
	// CNGNPerpCollateralAddress is the perp stack's own cNGN escrow (risk-core
	// CNGN_PERP_COLLATERAL.json `escrow`), once the vault has whitelisted it as a base asset on the
	// perp SRM. Optional: unset, the perp is margined in its cash only and /positions reports no
	// collateral. It is also a withdrawable asset by default.
	CNGNPerpCollateralAddress string
	// The cNGN future (risk-core MARGIN_ENGINE.json): a FutureAsset series quoted in cNGN per USDC,
	// traded on the perp's TradeModule and settled in the perp's cash, margined by the MarginEngine.
	// All three or none, and only beside a perp stack. The series' sub id is its expiry. Unset, no
	// such series is listed. This is the v1 series (FutureKindInverse); FutureSeries lists more, and
	// FutureSeriesList is every series the venue lists (exchange #228).
	CNGNFutureAssetAddress   string
	CNGNFutureExpiry         int64
	CNGNFutureManagerAddress string
	// CNGNFutureCloseOnly (CNGN_FUTURE_CLOSE_ONLY) takes every order on the series above as reduce-only.
	CNGNFutureCloseOnly bool
	// FutureSeries (FUTURE_SERIES, a JSON array) are the series listed beside the one above: MarginEngine
	// v2's <BASE>-<expiry> series. Each is read, admitted and matched through its own reader.
	FutureSeries []FutureSeries
	// OnchainBooks are risk-core's OnchainBooks whose Fill and TakeExecuted events the matcher indexes onto the series'
	// tapes (matching/book_indexer.go), one indexer each: ONCHAIN_BOOK_ADDRESS (v1, EURC-30NOV26),
	// ONCHAIN_BOOK_V2_ADDRESS (spec C4), ONCHAIN_BOOK_CNGN_ADDRESS and ONCHAIN_BOOK_V3_ADDRESS (resting orders), each
	// with its <NAME>_START_BLOCK. Empty, nothing is indexed.
	OnchainBooks []OnchainBookSource

	// PropAMM is the BaiBai PropVault the integrations endpoints serve as the spot pair (spot trades against it,
	// routed by aggregators, since the off-chain spot books were delisted): PROPAMM_VAULT_ADDRESS, its base and quote
	// tokens (PROPAMM_BASE_ADDRESS, PROPAMM_QUOTE_ADDRESS, with PROPAMM_BASE_SYMBOL / PROPAMM_QUOTE_SYMBOL) and its
	// deploy block (PROPAMM_START_BLOCK). All or none; none leaves the endpoints serving the registry alone.
	PropAMM *PropAMMSource
	// OptionSeries (OPTION_SERIES, a JSON array) are the listed option expiries, each strike a call and a put market
	// (option_series.go). Unset, no options are listed.
	OptionSeries []OptionSeries
	// The index-lag gate (api/index_lag.go). IndexStatusToken authenticates the publisher's spot
	// reports on POST /v1/internal/index-status; empty disables the endpoint and the gate. With
	// IndexLagGate on, a new perp order is refused while the latest good spot sample is more than
	// IndexLagMaxBps from the on-chain index, or when no sample newer than IndexStatusMaxAge exists.
	// The publisher samples once a minute and refuses a sample when fewer than three sources answer,
	// so the max age is the TWAP window (5 minutes), not a couple of samples: two refused samples in a
	// row happened within an hour of going live and must not blind the venue.
	IndexStatusToken  string
	IndexLagGate      bool
	IndexLagMaxBps    int
	IndexStatusMaxAge time.Duration
	// CashAssetAddress is the CashAsset contract. Kept as the legacy source of QuoteAssetAddress
	// so an existing deployment that only sets CASH_ASSET_ADDRESS keeps working unchanged.
	CashAssetAddress string
	// QuoteAssetAddress is the asset the TradeModule settles the quote leg in, i.e. its
	// `quoteAsset()`. Required to check that a buyer can fund notional + fee before a pair is
	// crossed: the funding check reads SubAccounts.getBalance(account, quoteAsset, 0), and reading
	// the WRONG asset is worse than reading none -- every buyer looks funded or unfunded against a
	// ledger the trade does not touch.
	//
	// This is a separate variable from CASH_ASSET_ADDRESS because the two stop being the same
	// contract the moment the USDC leg moves to the wrapped USDC asset. Defaults to
	// CASH_ASSET_ADDRESS when QUOTE_ASSET_ADDRESS is unset, which is what every deployment before
	// that migration wants.
	QuoteAssetAddress            string
	EnforceFundingCheck          bool
	EnforceActionDataInvariants  bool
	CancelProtectedOrderPrefixes []string

	// Real-time event pipeline (internal/events). See docs/realtime-api-design.md.
	EventsPruneHorizon      time.Duration // max age of a market_events row (= max reconnect-replay window)
	EventsPruneInterval     time.Duration // how often the prune job runs
	EventsReconcileInterval time.Duration // backstop drain cadence in case a NOTIFY is missed
	EventsSubBuffer         int           // per-subscriber channel depth before a slow consumer is dropped

	// Retention for terminal rows in active_orders (internal/orders). Market-maker
	// requoting leaves a cancelled row per replaced quote — thousands per day — and
	// without this the table grows without bound. 'filled' orders are never pruned.
	OrdersPruneHorizon  time.Duration // max age of a cancelled/expired order row
	OrdersPruneInterval time.Duration // how often the prune job runs; 0 disables it
	OrdersPruneBatch    int           // rows deleted per statement, to bound WAL per transaction

	// WebSocket auth (internal/wsauth) for the private 'orders' channel.
	WSAuthDomain     string        // SIWE domain bound into the signed message
	WSAuthMaxTTL     time.Duration // max validity window of a single signed auth frame (replay bound)
	WSAllowedOrigins []string      // browser Origin allowlist; empty = same-origin only

	// Max validity window of a GET /orders auth frame (internal/wsauth, OrderHistoryStatement).
	// Longer than WSAuthMaxTTL because every history request is verified, where a socket verifies
	// once per connection; the frame only reads the signer's own orders.
	OrderHistoryAuthMaxTTL time.Duration
}

func Load() (Config, error) {
	cfg := Config{
		AppEnv:                  getenvDefault("APP_ENV", "dev"),
		APIAddr:                 getenvDefault("API_ADDR", ":8080"),
		DatabaseURL:             os.Getenv("DATABASE_URL"),
		ChainRPCURL:             getenvDefault("CHAIN_RPC_URL", os.Getenv("RPC_URL")),
		ChainRPCFallbackURL:     strings.TrimSpace(os.Getenv("CHAIN_RPC_FALLBACK_URL")),
		MatcherHealthAddr:       getenvDefault("MATCHER_HEALTH_ADDR", ":8082"),
		ChainID:                 os.Getenv("CHAIN_ID"),
		MatchingAddress:         os.Getenv("MATCHING_ADDRESS"),
		EnforceMatchingCustody:  getenvBool("ENFORCE_MATCHING_CUSTODY", true),
		EnforceOrderSignatures:  getenvBool("ENFORCE_ORDER_SIGNATURES", false),
		OffchainOrdersClosed:    getenvBool("OFFCHAIN_ORDERS_CLOSED", false),
		EnforceCancelSignatures: getenvBool("ENFORCE_CANCEL_SIGNATURES", false),
		TradeModuleAddress:      os.Getenv("TRADE_MODULE_ADDRESS"),
		ExecutorURL:             os.Getenv("EXECUTOR_URL"),
		WithdrawalModuleAddress: strings.ToLower(strings.TrimSpace(os.Getenv("WITHDRAWAL_MODULE_ADDRESS"))),
		ExecutorWithdrawURL:     strings.TrimSpace(os.Getenv("EXECUTOR_WITHDRAW_URL")),
		BookTakeModuleAddress:   strings.ToLower(strings.TrimSpace(os.Getenv("BOOK_TAKE_MODULE_ADDRESS"))),
		ExecutorBookTakeURL:     strings.TrimSpace(os.Getenv("EXECUTOR_BOOK_TAKE_URL")),
		CustodianAddress:        strings.ToLower(strings.TrimSpace(os.Getenv("CUSTODIAN_ADDRESS"))),
		ExecutorCustodianURL:    strings.TrimSpace(os.Getenv("EXECUTOR_CUSTODIAN_URL")),
		ExecutorManagerData:     "0x",
		ExpectedOrderOwner:      os.Getenv("EXPECTED_ORDER_OWNER"),
		ExpectedOrderSigner:     os.Getenv("EXPECTED_ORDER_SIGNER"),
		DeribitBaseURL:          getenvDefault("DERIBIT_BASE_URL", "https://test.deribit.com/api/v2"),
		DeribitWSURL:            getenvDefault("DERIBIT_WS_URL", "wss://test.deribit.com/ws/api/v2"),

		CNGNSpotAssetAddress:         strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_SPOT_ASSET_ADDRESS"))),
		EURCSpotAssetAddress:         strings.ToLower(strings.TrimSpace(os.Getenv("EURC_SPOT_ASSET_ADDRESS"))),
		CNGNSpotDelisted:             getenvBool("CNGN_SPOT_DELISTED", false),
		EURCSpotDelisted:             getenvBool("EURC_SPOT_DELISTED", false),
		SpotMarginManagerAddress:     strings.ToLower(strings.TrimSpace(os.Getenv("SPOT_MARGIN_MANAGER_ADDRESS"))),
		CNGNPerpAssetAddress:         strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_PERP_ASSET_ADDRESS"))),
		CNGNPerpTradeModuleAddress:   strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_PERP_TRADE_MODULE_ADDRESS"))),
		CNGNPerpCashAddress:          strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_PERP_CASH_ADDRESS"))),
		CNGNPerpSRMAddress:           strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_PERP_SRM_ADDRESS"))),
		CNGNPerpCloseOnlyManager:     strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_PERP_CLOSE_ONLY_MANAGER"))),
		CNGNPerpCloseOnly:            getenvBool("CNGN_PERP_CLOSE_ONLY", false),
		CNGNPerpReopenAck:            strings.TrimSpace(os.Getenv("CNGN_PERP_REOPEN_ACK")),
		CNGNPerpCollateralAddress:    strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_PERP_COLLATERAL_ADDRESS"))),
		CNGNFutureAssetAddress:       strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_FUTURE_ASSET_ADDRESS"))),
		CNGNFutureManagerAddress:     strings.ToLower(strings.TrimSpace(os.Getenv("CNGN_FUTURE_MANAGER_ADDRESS"))),
		CNGNFutureCloseOnly:          getenvBool("CNGN_FUTURE_CLOSE_ONLY", false),
		IndexStatusToken:             strings.TrimSpace(os.Getenv("INDEX_STATUS_TOKEN")),
		IndexLagGate:                 getenvBool("INDEX_LAG_GATE", false),
		IndexLagMaxBps:               getenvIntDefault("INDEX_LAG_MAX_BPS", 100),
		IndexStatusMaxAge:            getenvDurationDefault("INDEX_STATUS_MAX_AGE", 300*time.Second),
		CashAssetAddress:             strings.ToLower(strings.TrimSpace(os.Getenv("CASH_ASSET_ADDRESS"))),
		QuoteAssetAddress:            strings.ToLower(strings.TrimSpace(os.Getenv("QUOTE_ASSET_ADDRESS"))),
		EnforceFundingCheck:          getenvBool("ENFORCE_FUNDING_CHECK", true),
		EnforceActionDataInvariants:  getenvBool("ENFORCE_ACTION_DATA_INVARIANTS", true),
		CancelProtectedOrderPrefixes: getenvCSV("CANCEL_PROTECTED_ORDER_ID_PREFIXES", "validation:,smoke:,manual:"),
	}

	managerData, err := loadExecutorManagerData()
	if err != nil {
		return Config{}, err
	}
	cfg.ExecutorManagerData = managerData

	if cfg.DatabaseURL == "" {
		return Config{}, fmt.Errorf("DATABASE_URL is required")
	}

	pollInterval, err := time.ParseDuration(getenvDefault("MATCHER_POLL_INTERVAL", "250ms"))
	if err != nil {
		return Config{}, fmt.Errorf("parse MATCHER_POLL_INTERVAL: %w", err)
	}
	cfg.MatcherPollInterval = pollInterval

	cfg.ExecutorTimeout = getenvDurationDefault("EXECUTOR_TIMEOUT", 5*time.Second)
	cfg.ExecutorWithdrawTimeout = getenvDurationDefault("EXECUTOR_WITHDRAW_TIMEOUT", 45*time.Second)
	cfg.WithdrawalAssetAddresses = withdrawalAssets(cfg)
	for _, book := range getenvCSV("BOOK_TAKE_BOOKS", "") {
		cfg.BookTakeBooks = append(cfg.BookTakeBooks, strings.ToLower(book))
	}
	for _, asset := range getenvCSV("CUSTODIAN_ASSETS", "") {
		cfg.CustodianAssets = append(cfg.CustodianAssets, strings.ToLower(asset))
	}
	if raw := strings.TrimSpace(os.Getenv("CUSTODIAN_DEPLOY_BLOCK")); raw != "" {
		block, err := strconv.ParseUint(raw, 10, 64)
		if err != nil {
			return Config{}, fmt.Errorf("parse CUSTODIAN_DEPLOY_BLOCK: %w", err)
		}
		cfg.CustodianDeployBlock = block
	}

	cfg.AlertWebhookURL = strings.TrimSpace(os.Getenv("ALERT_WEBHOOK_URL"))
	cfg.DepositsEnabled = getenvBool("DEPOSITS_ENABLED", false)
	cfg.DepositModuleAddress = strings.ToLower(strings.TrimSpace(os.Getenv("DEPOSIT_MODULE_ADDRESS")))
	cfg.DepositAssetAddresses = getenvCSV("DEPOSIT_ASSET_ADDRESSES", cfg.CNGNPerpCashAddress)
	cfg.DepositManagerAddress = strings.ToLower(strings.TrimSpace(getenvDefault("DEPOSIT_MANAGER_ADDRESS", cfg.CNGNPerpSRMAddress)))
	cfg.ExecutorDepositURL = strings.TrimSpace(os.Getenv("EXECUTOR_DEPOSIT_URL"))
	cfg.ExecutorDepositTimeout = getenvDurationDefault("EXECUTOR_DEPOSIT_TIMEOUT", 45*time.Second)
	cfg.DepositsPerOwnerPerMinute = getenvIntDefault("DEPOSITS_PER_OWNER_PER_MINUTE", 3)
	cfg.DepositsPerOwnerPerHour = getenvIntDefault("DEPOSITS_PER_OWNER_PER_HOUR", 6)
	minDeposit, ok := new(big.Int).SetString(getenvDefault("DEPOSIT_MIN_AMOUNT", "10000000"), 10)
	if !ok || minDeposit.Sign() <= 0 {
		return Config{}, fmt.Errorf("DEPOSIT_MIN_AMOUNT must be a positive integer of 6-decimal USDC base units")
	}
	cfg.DepositMinAmount = minDeposit
	assets, err := parseDepositAssets(os.Getenv("DEPOSIT_ASSETS"), cfg.DepositAssetAddresses, minDeposit)
	if err != nil {
		return Config{}, err
	}
	cfg.DepositAssets = assets
	cfg.DepositAssetAddresses = make([]string, 0, len(assets))
	for _, asset := range assets {
		cfg.DepositAssetAddresses = append(cfg.DepositAssetAddresses, asset.Address)
	}

	cfg.EventsPruneHorizon = getenvDurationDefault("EVENTS_PRUNE_HORIZON", 2*time.Hour)
	cfg.EventsPruneInterval = getenvDurationDefault("EVENTS_PRUNE_INTERVAL", 5*time.Minute)
	cfg.EventsReconcileInterval = getenvDurationDefault("EVENTS_RECONCILE_INTERVAL", 5*time.Second)
	cfg.EventsSubBuffer = getenvIntDefault("EVENTS_SUB_BUFFER", 256)

	cfg.OrdersPruneHorizon = getenvDurationDefault("ORDERS_PRUNE_HORIZON", 30*24*time.Hour)
	cfg.OrdersPruneInterval = getenvDurationDefault("ORDERS_PRUNE_INTERVAL", time.Hour)
	cfg.OrdersPruneBatch = getenvIntDefault("ORDERS_PRUNE_BATCH", 5000)

	cfg.WSAuthDomain = getenvDefault("WS_AUTH_DOMAIN", "markets.numo.xyz")
	cfg.WSAuthMaxTTL = getenvDurationDefault("WS_AUTH_MAX_TTL", 5*time.Minute)
	cfg.OrderHistoryAuthMaxTTL = getenvDurationDefault("ORDER_HISTORY_AUTH_MAX_TTL", 24*time.Hour)
	cfg.WSAllowedOrigins = getenvCSV("WS_ALLOWED_ORIGINS", "")

	if err := cfg.validateFundingCheck(); err != nil {
		return Config{}, err
	}
	if err := cfg.validateTradeModule(); err != nil {
		return Config{}, err
	}
	if raw := strings.TrimSpace(os.Getenv("CNGN_FUTURE_EXPIRY")); raw != "" {
		expiry, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || expiry <= 0 {
			return Config{}, fmt.Errorf("CNGN_FUTURE_EXPIRY %q is not a unix timestamp", raw)
		}
		cfg.CNGNFutureExpiry = expiry
	}
	series, err := parseFutureSeries(os.Getenv("FUTURE_SERIES"))
	if err != nil {
		return Config{}, err
	}
	cfg.FutureSeries = series
	if err := cfg.validateFutureStack(); err != nil {
		return Config{}, err
	}
	optionSeries, err := parseOptionSeries(os.Getenv("OPTION_SERIES"))
	if err != nil {
		return Config{}, err
	}
	cfg.OptionSeries = optionSeries
	if err := cfg.validateOptionStack(); err != nil {
		return Config{}, err
	}
	if err := cfg.validateEURCSpot(); err != nil {
		return Config{}, err
	}
	if err := cfg.validatePerpStack(); err != nil {
		return Config{}, err
	}
	if err := cfg.loadOnchainBooks(os.Getenv); err != nil {
		return Config{}, err
	}
	if err := cfg.loadPropAMM(os.Getenv); err != nil {
		return Config{}, err
	}

	return cfg, nil
}

// IsProduction reports whether this process is running against real funds. Anything that is not
// explicitly a development or test environment is treated as production, so a typo'd APP_ENV
// fails safe rather than quietly disabling guards.
func (c Config) IsProduction() bool {
	switch strings.ToLower(strings.TrimSpace(c.AppEnv)) {
	case "", "dev", "development", "local", "test", "ci":
		return false
	default:
		return true
	}
}

// validateFundingCheck refuses to start in production with the funding check silently inert.
//
// The check reads the buyer's cash and requires it to cover notional + fee before a pair is
// crossed. Without CASH_ASSET_ADDRESS it no-ops: matching still works, but underfunded buys are
// discovered only when the settlement transaction reverts, after the book has moved. That is the
// behaviour the check exists to remove, and it is invisible from the outside -- nothing errors,
// nothing is logged per-match, trades simply fail on chain. A missing variable must not be the
// difference between the guard running and not.
//
// Set ENFORCE_FUNDING_CHECK=false to run without it deliberately. That is a decision someone makes,
// not a default they fall into.
func (c Config) validateFundingCheck() error {
	if !c.EnforceFundingCheck || !c.IsProduction() {
		return nil
	}

	var missing []string
	if !isConfiguredAddress(c.QuoteAsset()) {
		missing = append(missing, "QUOTE_ASSET_ADDRESS (or CASH_ASSET_ADDRESS)")
	}
	if !isConfiguredAddress(c.MatchingAddress) {
		missing = append(missing, "MATCHING_ADDRESS")
	}
	if strings.TrimSpace(c.ChainRPCURL) == "" {
		missing = append(missing, "CHAIN_RPC_URL")
	}
	if len(missing) == 0 {
		return nil
	}

	return fmt.Errorf(
		"APP_ENV=%s requires %s for the pre-trade funding check; "+
			"without them a buyer short of notional + fee is only caught when the trade reverts on chain. "+
			"Set them, or set ENFORCE_FUNDING_CHECK=false to run without the check deliberately",
		c.AppEnv, strings.Join(missing, ", "),
	)
}

// QuoteAsset is the asset the configured TradeModule settles the quote leg in.
//
// QUOTE_ASSET_ADDRESS falls back to CASH_ASSET_ADDRESS so a deployment predating the wrapped-quote
// migration needs no new variable and keeps reading the same contract it always did. Once the
// quote leg moves off the settlement ledger the two are different contracts, and
// QUOTE_ASSET_ADDRESS is the one that must be right -- the funding check reads it, and reading the
// cash ledger for a wrapped-quote module judges every buyer against balances the trade does not
// touch.
//
// Resolved here rather than mutated into the struct in Load so the fallback holds for a Config
// built any way, including the struct literals in tests.
func (c Config) QuoteAsset() string {
	if strings.TrimSpace(c.QuoteAssetAddress) != "" {
		return c.QuoteAssetAddress
	}
	return c.CashAssetAddress
}

// validateTradeModule refuses to start in production without TRADE_MODULE_ADDRESS.
//
// The variable used to be loaded and never read, which made it look as though the Go service
// enforced a module allowlist when the only enforcement was in execution-service. It is now what
// validateActionModule pins every submitted order to, so leaving it unset silently reopens the
// book to orders naming any module -- including the one this venue is migrating away from.
func (c Config) validateTradeModule() error {
	if !c.IsProduction() || isConfiguredAddress(c.TradeModuleAddress) {
		return nil
	}
	return fmt.Errorf(
		"APP_ENV=%s requires TRADE_MODULE_ADDRESS; without it orders naming any trade module are "+
			"accepted and rested, and a cross-module pair is only rejected after it has crossed",
		c.AppEnv,
	)
}

// PerpEnabled reports whether cNGN-PERP is listed. The asset address is the switch; the shared
// stack is required alongside it by validatePerpStack. Unset with the shared stack set, the perp is
// delisted: no listing, no perp state, funding, margin check or position indexer.
func (c Config) PerpEnabled() bool {
	return strings.TrimSpace(c.CNGNPerpAssetAddress) != ""
}

// PerpTradeStackConfigured reports whether the shared stack is set: the perp's TradeModule,
// CashAsset and SRM. Spot and the future trade through that module and settle in that cash whether
// or not the perp is listed, and the USDC withdrawal ledger check reads that cash.
func (c Config) PerpTradeStackConfigured() bool {
	return isConfiguredAddress(c.CNGNPerpTradeModuleAddress) &&
		isConfiguredAddress(c.CNGNPerpCashAddress) &&
		isConfiguredAddress(c.CNGNPerpSRMAddress)
}

// perpSharedStackNames are the shared stack's variables, in the order a refusal names them.
var perpSharedStackNames = []string{"CNGN_PERP_TRADE_MODULE_ADDRESS", "CNGN_PERP_CASH_ADDRESS", "CNGN_PERP_SRM_ADDRESS"}

// validatePerpStack refuses a partial perp configuration, in every environment. Three sets are
// accepted: all four (the perp listed), the shared three without the asset (the perp delisted, spot
// and the future still on its module and cash), and none. Anything else is one deployment half
// configured: with the module but not the SRM the margin check would read nothing, and with the
// asset but not the module perp orders would be pinned to the spot module and rejected (or, worse,
// if the two ever matched, settled in the wrong cash).
func (c Config) validatePerpStack() error {
	fields := map[string]string{
		"CNGN_PERP_TRADE_MODULE_ADDRESS": c.CNGNPerpTradeModuleAddress,
		"CNGN_PERP_CASH_ADDRESS":         c.CNGNPerpCashAddress,
		"CNGN_PERP_SRM_ADDRESS":          c.CNGNPerpSRMAddress,
	}
	var set, missing []string
	for _, name := range perpSharedStackNames {
		if isConfiguredAddress(fields[name]) {
			set = append(set, name)
		} else {
			missing = append(missing, name)
		}
	}
	listed := isConfiguredAddress(c.CNGNPerpAssetAddress)
	if listed && len(missing) != 0 {
		return fmt.Errorf("the perp stack is configured partially: CNGN_PERP_ASSET_ADDRESS set but %s missing; "+
			"set all four, the three shared ones without CNGN_PERP_ASSET_ADDRESS to delist the perp, or none",
			strings.Join(missing, ", "))
	}
	if !listed && strings.TrimSpace(c.CNGNPerpAssetAddress) != "" {
		return fmt.Errorf("CNGN_PERP_ASSET_ADDRESS %q is not an address", c.CNGNPerpAssetAddress)
	}
	if len(set) != 0 && len(missing) != 0 {
		return fmt.Errorf("the perp stack is configured partially: %s set but %s missing; "+
			"set all four, the three shared ones without CNGN_PERP_ASSET_ADDRESS to delist the perp, or none",
			strings.Join(set, ", "), strings.Join(missing, ", "))
	}
	if closeOnly := strings.TrimSpace(c.CNGNPerpCloseOnlyManager); closeOnly != "" {
		if !isConfiguredAddress(closeOnly) {
			return fmt.Errorf("CNGN_PERP_CLOSE_ONLY_MANAGER %q is not an address", closeOnly)
		}
		if !listed {
			return errors.New("CNGN_PERP_CLOSE_ONLY_MANAGER is set without a listed perp (CNGN_PERP_ASSET_ADDRESS)")
		}
		if strings.EqualFold(closeOnly, c.CNGNPerpSRMAddress) {
			return errors.New("CNGN_PERP_CLOSE_ONLY_MANAGER is CNGN_PERP_SRM_ADDRESS: the manager accounts open under cannot be close-only")
		}
	}
	if c.CNGNPerpCloseOnly && !listed {
		return errors.New("CNGN_PERP_CLOSE_ONLY is set without a listed perp (CNGN_PERP_ASSET_ADDRESS)")
	}
	if listed && !c.CNGNPerpCloseOnly && c.CNGNPerpReopenAck != PerpReopenAck {
		return fmt.Errorf("the perp is configured without CNGN_PERP_CLOSE_ONLY=true, and CNGN_PERP_REOPEN_ACK is not %q: "+
			"the perp may not reopen until numofx/trading-app#131 is fixed (the trading app shows a perp holder as flat "+
			"whenever /positions cannot read the perp). Set CNGN_PERP_CLOSE_ONLY=true, or, once #131 is merged and "+
			"deployed, CNGN_PERP_REOPEN_ACK=%s", PerpReopenAck, PerpReopenAck)
	}
	return nil
}

// PerpReopenAck is the CNGN_PERP_REOPEN_ACK value that lets a configured perp boot without close-only.
// Its name is the issue that blocks reopening, so setting it is a statement that the issue is fixed.
// The guard is in the service so that every deploy path (AWS, Railway, a laptop) meets it; remove it
// with the issue.
const PerpReopenAck = "trading-app-131"

func isConfiguredAddress(value string) bool {
	trimmed := strings.TrimSpace(strings.ToLower(value))
	if !strings.HasPrefix(trimmed, "0x") || len(trimmed) != 42 {
		return false
	}
	return trimmed != "0x0000000000000000000000000000000000000000"
}

func getenvDurationDefault(key string, fallback time.Duration) time.Duration {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return fallback
	}
	parsed, err := time.ParseDuration(value)
	if err != nil {
		return fallback
	}
	return parsed
}

func getenvIntDefault(key string, fallback int) int {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return fallback
	}
	parsed, err := strconv.Atoi(value)
	if err != nil {
		return fallback
	}
	return parsed
}

func getenvDefault(key, fallback string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return fallback
}

func getenvMillisecondsDuration(key string, fallbackMs int64) (time.Duration, error) {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return time.Duration(fallbackMs) * time.Millisecond, nil
	}

	ms, err := strconv.ParseInt(value, 10, 64)
	if err != nil {
		return 0, err
	}
	return time.Duration(ms) * time.Millisecond, nil
}

func getenvFloatDefault(key string, fallback float64) float64 {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return fallback
	}

	parsed, err := strconv.ParseFloat(value, 64)
	if err != nil {
		return fallback
	}
	return parsed
}

func getenvBool(key string, fallback bool) bool {
	value := strings.TrimSpace(strings.ToLower(os.Getenv(key)))
	if value == "" {
		return fallback
	}

	switch value {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	default:
		return fallback
	}
}

// validateEURCSpot refuses an EURC_SPOT_ASSET_ADDRESS that is not an address, or that is another
// market's asset: the registry keys markets by (asset, sub_id), so a shared address would list two
// markets under one key and answer one of them with the other's book.
func (c Config) validateEURCSpot() error {
	eurc := strings.TrimSpace(c.EURCSpotAssetAddress)
	if eurc == "" {
		return nil
	}
	if !isConfiguredAddress(eurc) {
		return fmt.Errorf("EURC_SPOT_ASSET_ADDRESS %q is not an address", eurc)
	}
	for name, other := range map[string]string{
		"CNGN_SPOT_ASSET_ADDRESS":      c.CNGNSpotAssetAddress,
		"CNGN_PERP_ASSET_ADDRESS":      c.CNGNPerpAssetAddress,
		"CNGN_FUTURE_ASSET_ADDRESS":    c.CNGNFutureAssetAddress,
		"CNGN_PERP_COLLATERAL_ADDRESS": c.CNGNPerpCollateralAddress,
		"QUOTE_ASSET_ADDRESS":          c.QuoteAsset(),
	} {
		if strings.EqualFold(eurc, strings.TrimSpace(other)) {
			return fmt.Errorf("EURC_SPOT_ASSET_ADDRESS is %s: EURC-USDC needs its own escrow", name)
		}
	}
	for _, series := range c.FutureSeries {
		if strings.EqualFold(eurc, series.AssetAddress) {
			return fmt.Errorf("EURC_SPOT_ASSET_ADDRESS is %s's FutureAsset: EURC-USDC needs its own escrow", series.MarketSymbol())
		}
	}
	return nil
}

// withdrawalAssets are the assets a signed withdrawal may pay out of: WITHDRAWAL_ASSET_ADDRESSES when set,
// otherwise those this venue settles in: the quote asset, the cNGN and EURC spot assets and, when set, the
// shared stack's cash and the perp's cNGN collateral escrow (both stay withdrawable with the perp delisted).
func withdrawalAssets(cfg Config) []string {
	if configured := getenvCSV("WITHDRAWAL_ASSET_ADDRESSES", ""); len(configured) > 0 {
		return configured
	}
	assets := make([]string, 0, 5)
	// The perp's cash is withdrawable too: it is real USDC held by that stack's CashAsset; so is
	// the cNGN its collateral escrow holds.
	for _, asset := range []string{cfg.QuoteAsset(), cfg.CNGNSpotAssetAddress, cfg.EURCSpotAssetAddress, cfg.CNGNPerpCashAddress, cfg.CNGNPerpCollateralAddress} {
		if asset = strings.ToLower(strings.TrimSpace(asset)); asset != "" {
			assets = append(assets, asset)
		}
	}
	return assets
}

func getenvCSV(key string, fallback string) []string {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		raw = fallback
	}
	if strings.TrimSpace(raw) == "" {
		return nil
	}

	parts := strings.Split(raw, ",")
	values := make([]string, 0, len(parts))
	for _, part := range parts {
		trimmed := strings.ToLower(strings.TrimSpace(part))
		if trimmed == "" {
			continue
		}
		values = append(values, trimmed)
	}
	return values
}

func loadExecutorManagerData() (string, error) {
	if path := strings.TrimSpace(os.Getenv("EXECUTOR_MANAGER_DATA_FILE")); path != "" {
		data, err := os.ReadFile(path)
		if err != nil {
			return "", fmt.Errorf("read EXECUTOR_MANAGER_DATA_FILE: %w", err)
		}
		return parseExecutorManagerData(data)
	}

	value := strings.TrimSpace(os.Getenv("EXECUTOR_MANAGER_DATA"))
	if value == "" {
		return "0x", nil
	}
	return value, nil
}

func parseExecutorManagerData(data []byte) (string, error) {
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" {
		return "0x", nil
	}

	if strings.HasPrefix(trimmed, "{") {
		var payload struct {
			ManagerData string `json:"manager_data"`
		}
		if err := json.Unmarshal(data, &payload); err != nil {
			return "", fmt.Errorf("parse EXECUTOR_MANAGER_DATA_FILE json: %w", err)
		}
		if strings.TrimSpace(payload.ManagerData) == "" {
			return "", fmt.Errorf("EXECUTOR_MANAGER_DATA_FILE json missing manager_data")
		}
		return strings.TrimSpace(payload.ManagerData), nil
	}
	return trimmed, nil
}

// DepositAsset is one wrapped asset POST /deposits accepts.
type DepositAsset struct {
	// Address is the wrapped asset (the CashAsset, or a WrappedERC20Asset escrow), lowercased.
	Address string
	// Symbol is its token's, for messages and responses: "USDC", "cNGN".
	Symbol string
	// MinAmount is the smallest deposit, in the token's 6-decimal base units.
	MinAmount *big.Int
}

// parseDepositAssets reads DEPOSIT_ASSETS ("address:SYMBOL:minimum,..."), or, when it is empty, the older pair of
// addresses and one minimum, all as USDC.
func parseDepositAssets(spec string, fallbackAddresses []string, fallbackMin *big.Int) ([]DepositAsset, error) {
	spec = strings.TrimSpace(spec)
	if spec == "" {
		out := make([]DepositAsset, 0, len(fallbackAddresses))
		for _, address := range fallbackAddresses {
			out = append(out, DepositAsset{Address: strings.ToLower(strings.TrimSpace(address)), Symbol: "USDC", MinAmount: fallbackMin})
		}
		return out, nil
	}
	var out []DepositAsset
	seen := map[string]bool{}
	for _, entry := range strings.Split(spec, ",") {
		parts := strings.Split(strings.TrimSpace(entry), ":")
		if len(parts) != 3 {
			return nil, fmt.Errorf("DEPOSIT_ASSETS entry %q must be address:SYMBOL:minimum", entry)
		}
		address := strings.ToLower(strings.TrimSpace(parts[0]))
		if len(address) != 42 || !strings.HasPrefix(address, "0x") {
			return nil, fmt.Errorf("DEPOSIT_ASSETS entry %q: %q is not an address", entry, parts[0])
		}
		symbol := strings.TrimSpace(parts[1])
		if symbol == "" {
			return nil, fmt.Errorf("DEPOSIT_ASSETS entry %q has no symbol", entry)
		}
		minimum, ok := new(big.Int).SetString(strings.TrimSpace(parts[2]), 10)
		if !ok || minimum.Sign() <= 0 {
			return nil, fmt.Errorf("DEPOSIT_ASSETS entry %q: the minimum must be a positive integer of 6-decimal base units", entry)
		}
		if seen[address] {
			return nil, fmt.Errorf("DEPOSIT_ASSETS lists %s twice", address)
		}
		seen[address] = true
		out = append(out, DepositAsset{Address: address, Symbol: symbol, MinAmount: minimum})
	}
	return out, nil
}

// OnchainBookSource is one book the matcher indexes: its address (lower case) and deploy block.
type OnchainBookSource struct {
	Address    string
	StartBlock uint64
}

// onchainBookEnvNames are the env prefixes of the books, in order: <NAME>_ADDRESS and <NAME>_START_BLOCK.
// ONCHAIN_BOOK_CNGN (2026-11-18) is the adapter-less cNGN book (risk-core ONCHAIN_BOOK_CNGN.json): the same events.
// ONCHAIN_BOOK_V3 is a book with resting orders (risk-core OnchainBook v3, not deployed as of 2026-11-30): the same
// Fill and TakeExecuted, plus the order events the indexer keeps in book_orders. Every book is read for both; the
// earlier ones emit no order events.
var onchainBookEnvNames = []string{"ONCHAIN_BOOK", "ONCHAIN_BOOK_V2", "ONCHAIN_BOOK_CNGN", "ONCHAIN_BOOK_V3"}

func (c *Config) loadOnchainBooks(getenv func(string) string) error {
	c.OnchainBooks = nil
	for _, name := range onchainBookEnvNames {
		if err := c.loadOnchainBook(name, getenv(name+"_ADDRESS"), getenv(name+"_START_BLOCK")); err != nil {
			return err
		}
	}
	return nil
}

// loadOnchainBook reads one book's address and start block. An address without a start block is refused rather than
// started from the head: the fills between the deploy and the first run would never be on the tape. The same book
// twice is refused: two indexers would race on one cursor.
func (c *Config) loadOnchainBook(name, address, startBlock string) error {
	address = strings.ToLower(strings.TrimSpace(address))
	startBlock = strings.TrimSpace(startBlock)
	if address == "" {
		if startBlock != "" {
			return fmt.Errorf("%s_START_BLOCK is set without %s_ADDRESS", name, name)
		}
		return nil
	}
	if _, err := hex.DecodeString(strings.TrimPrefix(address, "0x")); err != nil || !isConfiguredAddress(address) {
		return fmt.Errorf("%s_ADDRESS %q is not an address", name, address)
	}
	block, err := strconv.ParseUint(startBlock, 10, 64)
	if err != nil || block == 0 {
		return fmt.Errorf("%s_START_BLOCK %q: the book's deploy block is required with %s_ADDRESS", name, startBlock, name)
	}
	for _, b := range c.OnchainBooks {
		if b.Address == address {
			return fmt.Errorf("%s_ADDRESS %s is already configured: one indexer per book", name, address)
		}
	}
	c.OnchainBooks = append(c.OnchainBooks, OnchainBookSource{Address: address, StartBlock: block})
	return nil
}

// OnchainBookEnabled reports whether any book's fills are indexed.
func (c Config) OnchainBookEnabled() bool {
	return len(c.OnchainBooks) > 0
}

// PropAMMSource is one PropVault and its pair. Addresses are lower case.
type PropAMMSource struct {
	Vault       string
	Base        string
	Quote       string
	BaseSymbol  string
	QuoteSymbol string
	StartBlock  uint64
}

func (c *Config) loadPropAMM(getenv func(string) string) error {
	c.PropAMM = nil
	vault := strings.ToLower(strings.TrimSpace(getenv("PROPAMM_VAULT_ADDRESS")))
	base := strings.ToLower(strings.TrimSpace(getenv("PROPAMM_BASE_ADDRESS")))
	quote := strings.ToLower(strings.TrimSpace(getenv("PROPAMM_QUOTE_ADDRESS")))
	start := strings.TrimSpace(getenv("PROPAMM_START_BLOCK"))
	if vault == "" && base == "" && quote == "" && start == "" {
		return nil
	}
	for name, addr := range map[string]string{"PROPAMM_VAULT_ADDRESS": vault, "PROPAMM_BASE_ADDRESS": base, "PROPAMM_QUOTE_ADDRESS": quote} {
		if !isHexAddress(addr) {
			return fmt.Errorf("%s must be an address when any PROPAMM_* is set, got %q", name, addr)
		}
	}
	block, err := strconv.ParseUint(start, 10, 64)
	if err != nil || block == 0 {
		return fmt.Errorf("PROPAMM_START_BLOCK must be the vault's deploy block, got %q", start)
	}
	if strings.TrimSpace(c.ChainRPCURL) == "" {
		return fmt.Errorf("PROPAMM_VAULT_ADDRESS needs CHAIN_RPC_URL")
	}
	c.PropAMM = &PropAMMSource{
		Vault:       vault,
		Base:        base,
		Quote:       quote,
		BaseSymbol:  getenvOr(getenv, "PROPAMM_BASE_SYMBOL", "cNGN"),
		QuoteSymbol: getenvOr(getenv, "PROPAMM_QUOTE_SYMBOL", "USDC"),
		StartBlock:  block,
	}
	return nil
}

func getenvOr(getenv func(string) string, key, fallback string) string {
	if v := strings.TrimSpace(getenv(key)); v != "" {
		return v
	}
	return fallback
}

func isHexAddress(s string) bool {
	if len(s) != 42 || !strings.HasPrefix(s, "0x") {
		return false
	}
	for _, c := range s[2:] {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}
