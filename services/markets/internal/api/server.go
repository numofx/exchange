package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/go-chi/chi/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/numofx/matching-backend/internal/config"
	"github.com/numofx/matching-backend/internal/events"
	"github.com/numofx/matching-backend/internal/futures"
	"github.com/numofx/matching-backend/internal/instruments"
	"github.com/numofx/matching-backend/internal/options"
	"github.com/numofx/matching-backend/internal/orders"
	"github.com/numofx/matching-backend/internal/propamm"
	"github.com/numofx/matching-backend/internal/wsauth"
)

type Server struct {
	cfg         config.Config
	pool        *pgxpool.Pool
	orders      *orders.Repository
	instruments *instruments.Registry
	custody     custodyChecker
	signatures  signatureChecker
	hub         *events.Hub
	wsAuth      wsauth.Verifier
	// orderHistoryAuth verifies GET /orders and GET /fills frames: same domain as wsAuth, its own
	// statement and validity window, so neither kind of frame is accepted by the other.
	orderHistoryAuth wsauth.Verifier
	// withdrawals serves POST /withdrawals; nil when not fully configured, and the endpoint answers 503.
	withdrawals *withdrawalService
	bookTakes   *bookTakeService
	custodian   *custodianService
	// propamm is the PropVault the integrations endpoints serve as the spot pair; nil when unconfigured.
	propamm   *propamm.Vault
	bookDepth *bookDepthService
	// custodianStops holds stop losses on custodian accounts and fires them; nil without the custodian, the book
	// quote or a database.
	custodianStops *custodianStopService
	// deposits serves POST /deposits; nil unless DEPOSITS_ENABLED and fully configured, and the endpoint answers 503.
	deposits *depositService
	// perp reads cNGN-PERP's chain state for /markets and /positions; nil without a perp.
	perp *perpStateReader
	// futureSeries reads each listed future series, keyed by futureSeriesKey (asset and sub id, never the
	// expiry alone): /markets, order admission, reduce-only and /positions read a series only
	// through its own reader. Nil without a chain to read.
	futureSeries map[string]*futures.Reader
	optionSeries map[string]*options.Reader
	// indexLag is the index-lag gate; nil without INDEX_STATUS_TOKEN.
	indexLag *indexLagGate
}

type marketPresentation struct {
	Market             string `json:"market"`
	ContractType       string `json:"contract_type,omitempty"`
	SettlementType     string `json:"settlement_type,omitempty"`
	BaseAssetSymbol    string `json:"base_asset_symbol,omitempty"`
	QuoteAssetSymbol   string `json:"quote_asset_symbol,omitempty"`
	ExpiryTimestamp    int64  `json:"expiry_timestamp,omitempty"`
	LastTradeTimestamp *int64 `json:"last_trade_timestamp"`
	PriceSemantics     string `json:"price_semantics,omitempty"`
	DisplaySemantics   string `json:"display_semantics,omitempty"`
	DisplayName        string `json:"display_name,omitempty"`
	DisplayLabel       string `json:"display_label,omitempty"`
	TickSize           string `json:"tick_size,omitempty"`
	MinSize            string `json:"min_size,omitempty"`
	// AmountStep is the step desired_amount is taken in (what intake enforces); sizes must be whole
	// multiples of it.
	AmountStep string `json:"amount_step"`
	// Served without omitempty on purpose: a zero fee is a fact about the market, and a client
	// that cannot tell "no fee" from "field absent" will invent its own number.
	TakerFeeBps        int    `json:"taker_fee_bps"`
	MakerFeeBps        int    `json:"maker_fee_bps"`
	ContractMultiplier string `json:"contract_multiplier,omitempty"`
	// AmountScale is the signed on-chain amount of one unit of desired_amount, where the market fixes
	// one (the future: 1e15, a unit being 1 USDC of notional); intake refuses any other.
	AmountScale      string `json:"amount_scale,omitempty"`
	SettlementNote   string `json:"settlement_note,omitempty"`
	PricingModel     string `json:"pricing_model,omitempty"`
	DisplayPriceKind string `json:"display_price_kind,omitempty"`
	AssetAddress     string `json:"asset_address,omitempty"`
	SubID            string `json:"sub_id,omitempty"`
	OrderEntrySpec   string `json:"order_entry_spec,omitempty"`
	UIPriceUnit      string `json:"ui_price_unit,omitempty"`
	UISizeUnit       string `json:"ui_size_unit,omitempty"`
	UISideMeaning    string `json:"ui_side_meaning,omitempty"`
	EnginePriceUnit  string `json:"engine_price_unit,omitempty"`
	EngineAmountUnit string `json:"engine_amount_unit,omitempty"`
	EngineSidePolicy string `json:"engine_side_policy,omitempty"`
	UIPriceToEngine  string `json:"ui_price_to_engine,omitempty"`
	UISizeToEngine   string `json:"ui_size_to_engine,omitempty"`
	// The places the venue shows a price and a size at (the integrations endpoints round to them).
	// Absent: the engine's 18.
	UIPriceDecimals int `json:"ui_price_decimals,omitempty"`
	UISizeDecimals  int `json:"ui_size_decimals,omitempty"`
	// What an order for this market is signed for and settles in, so a client resolves the stack
	// from the venue rather than from its own configuration: the TradeModule, its quote asset, and
	// the manager the market's accounts live under (absent for a spot market on its own stack).
	TradeModuleAddress   string `json:"trade_module_address,omitempty"`
	QuoteAssetAddress    string `json:"quote_asset_address,omitempty"`
	MarginManagerAddress string `json:"margin_manager_address,omitempty"`
	// Perp is cNGN-PERP's live state from chain; absent for spot, and absent for the perp when
	// the chain could not be read (a client must treat that as unknown, not as zero).
	Perp *perpMarketState `json:"perp,omitempty"`
	// The fill band, on a future only: the venue admits orders and fills only between fill_band_low
	// and fill_band_high (cNGN per USDC, the index -/+ markIndexBand), the band FutureAsset enforces.
	// The edges are absent while the band cannot be read; then nothing fills.
	FillBandEnforced *bool              `json:"fill_band_enforced,omitempty"`
	FillBandLow      string             `json:"fill_band_low,omitempty"`
	FillBandHigh     string             `json:"fill_band_high,omitempty"`
	Future           *futureMarketState `json:"future,omitempty"`
	// Option is an option strike's terms and whether it is matching now; absent for every other market.
	Option *optionMarketState `json:"option,omitempty"`
}

type presentedOrder struct {
	OrderID          string                 `json:"order_id"`
	OwnerAddress     string                 `json:"owner_address"`
	SignerAddress    string                 `json:"signer_address"`
	SubaccountID     string                 `json:"subaccount_id"`
	RecipientID      string                 `json:"recipient_id"`
	Nonce            string                 `json:"nonce"`
	Side             orders.Side            `json:"side"`
	AssetAddress     string                 `json:"asset_address"`
	SubID            string                 `json:"sub_id"`
	DesiredAmount    string                 `json:"desired_amount"`
	FilledAmount     string                 `json:"filled_amount"`
	LimitPrice       string                 `json:"limit_price"`
	WorstFee         string                 `json:"worst_fee"`
	Expiry           int64                  `json:"expiry"`
	ActionJSON       json.RawMessage        `json:"action_json"`
	Signature        string                 `json:"signature"`
	Status           orders.Status          `json:"status"`
	CreatedAt        time.Time              `json:"created_at"`
	PostOnly         bool                   `json:"post_only"`
	ReduceOnly       bool                   `json:"reduce_only"`
	Market           string                 `json:"market,omitempty"`
	ContractType     string                 `json:"contract_type,omitempty"`
	SettlementType   string                 `json:"settlement_type,omitempty"`
	BaseAssetSymbol  string                 `json:"base_asset_symbol,omitempty"`
	QuoteAssetSymbol string                 `json:"quote_asset_symbol,omitempty"`
	ExpiryTimestamp  int64                  `json:"expiry_timestamp,omitempty"`
	PriceSemantics   string                 `json:"price_semantics,omitempty"`
	DisplayName      string                 `json:"display_name,omitempty"`
	DisplayLabel     string                 `json:"display_label,omitempty"`
	DisplaySemantic  string                 `json:"display_semantics,omitempty"`
	TickSize         string                 `json:"tick_size,omitempty"`
	SpotContract     *spotOrderContractEcho `json:"spot_contract,omitempty"`
}

type orderResponse struct {
	Order presentedOrder `json:"order"`
}

type orderStatusResponse struct {
	OrderID         string        `json:"order_id"`
	Status          orders.Status `json:"status"`
	FilledAmount    string        `json:"filled_amount"`
	RemainingAmount string        `json:"remaining_amount"`
	CancelReason    string        `json:"cancel_reason"`
	UpdatedAt       time.Time     `json:"updated_at"`
	// PostOnly is always present, never omitempty: "false" and "the field is missing" mean very
	// different things here. A client checking whether its post-only flag took effect must be
	// able to tell an order that was accepted as ordinary from a service too old to have the
	// concept at all.
	PostOnly bool `json:"post_only"`
	// ReduceOnly: the venue clamps and cancels this order against the account's position.
	ReduceOnly bool `json:"reduce_only"`
}

type bookResponse struct {
	MarketPresentation marketPresentation `json:"market_presentation"`
	Bids               []presentedOrder   `json:"bids"`
	Asks               []presentedOrder   `json:"asks"`
}

type presentedTrade struct {
	TradeID       int64       `json:"trade_id"`
	AssetAddress  string      `json:"asset_address"`
	SubID         string      `json:"sub_id"`
	Price         string      `json:"price"`
	Size          string      `json:"size"`
	AggressorSide orders.Side `json:"aggressor_side"`
	TakerOrderID  string      `json:"taker_order_id,omitempty"`
	MakerOrderID  string      `json:"maker_order_id,omitempty"`
	CreatedAt     time.Time   `json:"created_at"`
	// TxHash is the settling transaction, for a link to the explorer; omitted for fills recorded
	// before it was stored. Owner fills (/fills) carry the same field.
	TxHash string `json:"tx_hash,omitempty"`
	// Source is the tape: "matching" (signed orders through the matcher) or "book" (the OnchainBook, no order ids).
	Source         string                 `json:"source,omitempty"`
	ContractType   string                 `json:"contract_type,omitempty"`
	SettlementType string                 `json:"settlement_type,omitempty"`
	Market         string                 `json:"market,omitempty"`
	SpotContract   *spotOrderContractEcho `json:"spot_contract,omitempty"`
}

type presentedTradeStats struct {
	Change string `json:"change,omitempty"`
	High   string `json:"high,omitempty"`
	Last   string `json:"last,omitempty"`
	Low    string `json:"low,omitempty"`
	Volume string `json:"volume,omitempty"`
	// QuoteVolume is the 24h fill notional in the quote asset (USDC on cNGN-USDC); volume is in
	// the engine's traded unit.
	QuoteVolume string `json:"quote_volume,omitempty"`
}

type tradesResponse struct {
	MarketPresentation marketPresentation  `json:"market_presentation"`
	Stats              presentedTradeStats `json:"stats_24h"`
	Trades             []presentedTrade    `json:"trades"`
	NextBeforeTradeID  int64               `json:"next_before_trade_id,omitempty"`
}

type presentedCandle struct {
	BucketStart time.Time `json:"bucket_start"`
	Open        string    `json:"open"`
	High        string    `json:"high"`
	Low         string    `json:"low"`
	Close       string    `json:"close"`
	Volume      string    `json:"volume"`
	QuoteVolume string    `json:"quote_volume"`
	TradeCount  int64     `json:"trade_count"`
}

type candlesResponse struct {
	MarketPresentation marketPresentation `json:"market_presentation"`
	Interval           string             `json:"interval"`
	Candles            []presentedCandle  `json:"candles"`
}

type marketDiagnosticsResponse struct {
	Market             string `json:"market"`
	AssetAddress       string `json:"asset_address"`
	SubID              string `json:"sub_id"`
	ContractType       string `json:"contract_type,omitempty"`
	SettlementType     string `json:"settlement_type,omitempty"`
	LoadedInMatcher    bool   `json:"loaded_in_matcher"`
	OpenBidCount       int32  `json:"open_bid_count"`
	OpenAskCount       int32  `json:"open_ask_count"`
	TradeCount         int64  `json:"trade_count"`
	LastTradeTimestamp *int64 `json:"last_trade_timestamp"`
}

func NewServer(cfg config.Config, pool *pgxpool.Pool, registry *instruments.Registry) *Server {
	orderHistoryAuthMaxTTL := cfg.OrderHistoryAuthMaxTTL
	if orderHistoryAuthMaxTTL <= 0 {
		orderHistoryAuthMaxTTL = defaultOrderHistoryAuthMaxTTL
	}

	signatures := newSignatureChecker(cfg)
	custodian := newCustodianService(cfg)
	bookDepth := newBookDepthService(bookDepthChain(cfg), cfg.BookTakeBooks)
	futureSeries := newFutureSeriesReaders(cfg, registry)

	return &Server{
		cfg:         cfg,
		pool:        pool,
		orders:      orders.NewRepository(pool),
		instruments: registry,
		custody:     newCustodyChecker(cfg),
		signatures:  signatures,
		withdrawals: newWithdrawalService(cfg, signatures),
		bookTakes:   newBookTakeService(cfg, signatures),
		custodian:   custodian,
		bookDepth:   bookDepth,
		custodianStops: newCustodianStopService(custodian, cfg.ChainID, cfg.ChainRPCURL, cfg.MatchingAddress, pool,
			bookDepth, newReaderStopSeries(bookDepth, futureSeries)),
		deposits:     newDepositService(cfg, signatures, pool),
		perp:         newPerpStateReader(cfg),
		futureSeries: futureSeries,
		propamm:      newPropAMM(cfg),
		optionSeries: newOptionSeriesReaders(cfg),
		indexLag:     newIndexLagGate(cfg),
		hub:          events.NewHub(pool, cfg, slog.Default()),
		wsAuth:       wsauth.Verifier{Domain: cfg.WSAuthDomain, MaxTTL: cfg.WSAuthMaxTTL},
		orderHistoryAuth: wsauth.Verifier{
			Domain:    cfg.WSAuthDomain,
			MaxTTL:    orderHistoryAuthMaxTTL,
			Statement: wsauth.OrderHistoryStatement,
		},
	}
}

// Run serves until ctx is cancelled, then drains in-flight requests before
// returning. The drain matters on every deploy: the ALB stops sending new
// requests after deregistration, but a process that exits the instant it sees
// SIGTERM kills the requests already in its hands.
func (s *Server) Run(ctx context.Context) error {
	router := s.routes(newIntegrationCache(integrationCacheTTL, time.Now))

	// Real-time event fan-out: tail market_events over LISTEN/NOTIFY for the whole process.
	hubCtx, cancelHub := context.WithCancel(context.Background())
	defer cancelHub()
	go func() {
		if err := s.hub.Run(hubCtx); err != nil && !errors.Is(err, context.Canceled) {
			slog.Error("events hub stopped", "error", err)
		}
	}()

	// Retention for terminal orders. Runs here rather than in the matcher so exactly
	// one process prunes; without it active_orders grows without bound (a cancelled
	// row per replaced market-maker quote).
	go s.orders.RunPruneLoop(
		hubCtx,
		s.cfg.OrdersPruneHorizon,
		s.cfg.OrdersPruneInterval,
		s.cfg.OrdersPruneBatch,
		slog.Default(),
	)
	slog.Info(
		"orders_prune_config",
		"horizon", s.cfg.OrdersPruneHorizon.String(),
		"interval", s.cfg.OrdersPruneInterval.String(),
		"batch", s.cfg.OrdersPruneBatch,
	)

	// The custodian's account index, rebuilt in the background: GET /custodian/accounts answers 503 until it is.
	if s.custodian != nil {
		go s.custodian.index.run(hubCtx)
	}
	// The PropVault's swap tape, indexed in the background: its integrations trades and volumes answer 503 until synced.
	slog.Info("propamm_config", "enabled", s.propamm != nil)
	if s.propamm != nil {
		go s.propamm.Run(hubCtx)
	}
	// Stop losses: armed stops are watched against the books and relayed at their triggers.
	slog.Info("custodian_stops_config", "enabled", s.custodianStops != nil)
	if s.custodianStops != nil {
		go s.custodianStops.run(hubCtx)
	}

	s.logRegisteredMarkets()
	slog.Info(
		"custody_guard_config",
		"enabled", s.custody != nil,
		"enforce_matching_custody", s.cfg.EnforceMatchingCustody,
		"matching_address", strings.ToLower(strings.TrimSpace(s.cfg.MatchingAddress)),
		"chain_rpc_configured", strings.TrimSpace(s.cfg.ChainRPCURL) != "",
	)
	slog.Info("api listening", "addr", s.cfg.APIAddr)

	server := &http.Server{Addr: s.cfg.APIAddr, Handler: router}

	serveErr := make(chan error, 1)
	go func() {
		err := server.ListenAndServe()
		if errors.Is(err, http.ErrServerClosed) {
			err = nil
		}
		serveErr <- err
	}()

	select {
	case err := <-serveErr:
		return err
	case <-ctx.Done():
	}

	// Bounded so a wedged handler cannot hold the task past ECS's stop timeout,
	// which would turn a graceful stop back into a SIGKILL.
	slog.Info("api shutting down, draining in-flight requests")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), apiShutdownGrace)
	defer cancel()
	if err := server.Shutdown(shutdownCtx); err != nil {
		return err
	}
	slog.Info("api stopped")
	return <-serveErr
}

// apiShutdownGrace is shorter than the ALB's 30s deregistration delay, so the
// drain finishes while the load balancer is still holding new requests back.
const apiShutdownGrace = 20 * time.Second

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) handleMarkets(w http.ResponseWriter, r *http.Request) {
	if s.instruments == nil {
		writeJSON(w, http.StatusOK, []marketPresentation{})
		return
	}

	items := s.instruments.Enabled()
	sort.Slice(items, func(i, j int) bool {
		return items[i].Symbol < items[j].Symbol
	})

	response := make([]marketPresentation, 0, len(items))
	for _, item := range items {
		presentation := s.presentMarket(r.Context(), item)
		if item.IsFuture() {
			s.presentFuture(r.Context(), item, &presentation)
		}
		if item.IsOption() {
			s.presentOption(r.Context(), item, &presentation)
		}
		if item.IsPerpetual() && s.perp != nil {
			state, raw, err := s.perp.marketState(r.Context(), item)
			if err != nil {
				slog.Warn("read perp state", "market", item.Symbol, "error", err)
			} else {
				if s.indexLag != nil {
					// A copy: the cached state is shared, and the lag view changes every sample.
					shown := *state
					lag := s.indexLag.presentation(raw.index)
					shown.IndexLag = &lag
					state = &shown
				}
				if s.cfg.CNGNPerpCloseOnly {
					shown := *state
					shown.CloseOnly = true
					state = &shown
				}
				presentation.Perp = state
			}
		}
		response = append(response, presentation)
	}

	writeJSON(w, http.StatusOK, response)
}

func (s *Server) handleBook(w http.ResponseWriter, r *http.Request) {
	market, ok := s.resolveMarket(w, r)
	if !ok {
		return
	}

	bids, asks, err := s.orders.ListBook(r.Context(), strings.ToLower(market.AssetAddress), market.SubID, 25)
	if err != nil {
		slog.Error("list book", "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to load book"})
		return
	}
	s.logMarketQuery(r.Context(), "book_query", market)

	writeJSON(w, http.StatusOK, bookResponse{
		MarketPresentation: s.presentMarket(r.Context(), market),
		Bids:               presentOrders(bids, market),
		Asks:               presentOrders(asks, market),
	})
}

func (s *Server) handleTrades(w http.ResponseWriter, r *http.Request) {
	market, ok := s.resolveMarket(w, r)
	if !ok {
		return
	}

	limit := int32(50)
	beforeTradeID := int64(0)
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		parsed, err := strconv.Atoi(rawLimit)
		if err != nil || parsed <= 0 || parsed > 100 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "limit must be between 1 and 100"})
			return
		}
		limit = int32(parsed)
	}
	if rawBefore := strings.TrimSpace(r.URL.Query().Get("before_trade_id")); rawBefore != "" {
		parsed, err := strconv.ParseInt(rawBefore, 10, 64)
		if err != nil || parsed <= 0 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "before_trade_id must be a positive integer"})
			return
		}
		beforeTradeID = parsed
	}

	items, err := s.orders.ListTrades(r.Context(), strings.ToLower(market.AssetAddress), market.SubID, beforeTradeID, limit)
	if err != nil {
		slog.Error("list trades", "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to load trades"})
		return
	}
	stats, err := s.orders.GetTradeStats24h(r.Context(), strings.ToLower(market.AssetAddress), market.SubID)
	if err != nil {
		slog.Error("trade stats", "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to load trades"})
		return
	}
	s.logMarketQuery(r.Context(), "trades_query", market)

	nextBeforeTradeID := int64(0)
	if len(items) == int(limit) {
		nextBeforeTradeID = items[len(items)-1].TradeID
	}

	writeJSON(w, http.StatusOK, tradesResponse{
		MarketPresentation: s.presentMarket(r.Context(), market),
		Stats:              presentTradeStats(stats),
		Trades:             presentTrades(items, market),
		NextBeforeTradeID:  nextBeforeTradeID,
	})
}

func (s *Server) handleCandles(w http.ResponseWriter, r *http.Request) {
	market, ok := s.resolveMarket(w, r)
	if !ok {
		return
	}

	interval, err := orders.ParseCandleInterval(defaultString(r.URL.Query().Get("interval"), "1h"))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{
			"error": "interval must be one of " + strings.Join(orders.CandleIntervalNames(), ", "),
		})
		return
	}

	limit := int32(200)
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		parsed, err := strconv.Atoi(rawLimit)
		if err != nil || parsed <= 0 || parsed > 1000 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "limit must be between 1 and 1000"})
			return
		}
		limit = int32(parsed)
	}

	start, err := parseOptionalTime(r.URL.Query().Get("start"))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "start must be an RFC3339 timestamp"})
		return
	}
	end, err := parseOptionalTime(r.URL.Query().Get("end"))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "end must be an RFC3339 timestamp"})
		return
	}
	if !start.IsZero() && !end.IsZero() && !end.After(start) {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "end must be after start"})
		return
	}

	items, err := s.orders.ListCandles(
		r.Context(),
		strings.ToLower(market.AssetAddress),
		market.SubID,
		interval,
		start,
		end,
		limit,
	)
	if err != nil {
		slog.Error("list candles", "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to load candles"})
		return
	}
	s.logMarketQuery(r.Context(), "candles_query", market)

	writeJSON(w, http.StatusOK, candlesResponse{
		MarketPresentation: s.presentMarket(r.Context(), market),
		Interval:           interval.Name,
		Candles:            presentCandles(items),
	})
}

func presentCandles(items []orders.Candle) []presentedCandle {
	presented := make([]presentedCandle, 0, len(items))
	for _, item := range items {
		presented = append(presented, presentedCandle{
			BucketStart: item.BucketStart,
			Open:        item.Open,
			High:        item.High,
			Low:         item.Low,
			Close:       item.Close,
			Volume:      item.Volume,
			QuoteVolume: item.QuoteVolume,
			TradeCount:  item.TradeCount,
		})
	}
	return presented
}

func defaultString(value string, fallback string) string {
	if trimmed := strings.TrimSpace(value); trimmed != "" {
		return trimmed
	}
	return fallback
}

func parseOptionalTime(value string) (time.Time, error) {
	trimmed := strings.TrimSpace(value)
	if trimmed == "" {
		return time.Time{}, nil
	}
	return time.Parse(time.RFC3339, trimmed)
}

func (s *Server) handleGetOrderStatus(w http.ResponseWriter, r *http.Request) {
	orderID := strings.TrimSpace(chi.URLParam(r, "order_id"))
	if orderID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "order_id is required"})
		return
	}

	snapshot, err := s.orders.GetOrderStatusSnapshot(r.Context(), orderID)
	if err != nil {
		if errors.Is(err, orders.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]string{"error": "order not found"})
			return
		}
		slog.Error("load order status", "order_id", orderID, "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to load order"})
		return
	}

	remaining, err := remainingAmountString(snapshot.DesiredAmount, snapshot.FilledAmount)
	if err != nil {
		slog.Error("compute remaining amount", "order_id", orderID, "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to compute remaining amount"})
		return
	}

	writeJSON(w, http.StatusOK, orderStatusResponse{
		OrderID:         snapshot.OrderID,
		Status:          snapshot.Status,
		FilledAmount:    snapshot.FilledAmount,
		RemainingAmount: remaining,
		CancelReason:    snapshot.CancelReason,
		PostOnly:        snapshot.PostOnly,
		ReduceOnly:      snapshot.ReduceOnly,
		UpdatedAt:       snapshot.UpdatedAt.UTC(),
	})
}

func (s *Server) handleMarketDiagnostics(w http.ResponseWriter, r *http.Request) {
	if s.instruments == nil {
		writeJSON(w, http.StatusOK, []marketDiagnosticsResponse{})
		return
	}

	items := s.instruments.Enabled()
	sort.Slice(items, func(i, j int) bool {
		return items[i].Symbol < items[j].Symbol
	})

	response := make([]marketDiagnosticsResponse, 0, len(items))
	for _, item := range items {
		response = append(response, s.marketDiagnosticsPayload(r.Context(), item))
	}

	writeJSON(w, http.StatusOK, response)
}

// tradingPausedError is what a perp order gets while the SRM guardian's pause holds. The leading
// token is stable so clients can map it; the rest is for a human reading the raw response.
// tradingPausedError names the market: the perp, or spot once it shares the perp SRM.
func tradingPausedError(symbol string) string {
	return "trading_paused: the venue has paused " + symbol + "; open positions stay as they are and orders resume when the pause lifts"
}

// offchainOrdersClosedError is what POST /orders answers while OFFCHAIN_ORDERS_CLOSED is on. The leading token is
// stable so clients can map it.
const offchainOrdersClosedError = "offchain_orders_closed: the off-chain order book is closed; trade on the onchain book (POST /book-takes, POST /custodian, or the OnchainBook contract)"

func (s *Server) handleCreateOrder(w http.ResponseWriter, r *http.Request) {
	if s.cfg.OffchainOrdersClosed {
		writeJSON(w, http.StatusGone, map[string]string{"error": offchainOrdersClosedError, "docs": "https://docs.numofx.com/onchain-book"})
		return
	}
	var req createOrderRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
		return
	}

	params, err := req.toParams(s.cfg)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, errorBody(err))
		return
	}
	if s.custody != nil {
		if err := s.custody.ValidateDeposited(r.Context(), params.SubaccountID); err != nil {
			slog.Warn("order_submit_rejected_custody", "order_id", params.OrderID, "subaccount_id", params.SubaccountID, "error", err)
			if errors.Is(err, errCustodyUnreadable) {
				writeJSON(w, http.StatusServiceUnavailable, errorBody(errCustodyUnreadable))
				return
			}
			writeJSON(w, http.StatusBadRequest, errorBody(err))
			return
		}
	}
	// A bad signature can never settle, so the order would rest on the book as phantom depth
	// until expiry while the matcher retried it. Checking here is strictly cheaper than the
	// custody call above. Reported only until EnforceOrderSignatures is on, so the digest can be
	// proven against real traffic before it can reject anything.
	if err := s.verifyOrderSignature(r.Context(), req, params); err != nil {
		if s.cfg.EnforceOrderSignatures {
			writeJSON(w, http.StatusBadRequest, errorBody(err))
			return
		}
	}

	// A paused perp cannot settle anything: an order accepted now would rest as phantom depth
	// until the pause lifts. Refuse it with a reason the ticket can show. A closed (never enabled)
	// perp still takes resting orders: the enable gate needs a book before it opens the market.
	// Every market whose accounts live under the perp SRM (the perp, and spot once unified): a
	// paused SRM settles nothing, so an order accepted now would rest as phantom depth.
	if instrument, ok := s.instruments.ByAssetAndSubID(strings.ToLower(params.AssetAddress), params.SubID); ok && instrument.MarginManagerAddress != "" && s.perp != nil {
		paused, err := s.perp.Paused(r.Context(), instrument)
		if err != nil {
			slog.Warn("order_submit_pause_unreadable", "order_id", params.OrderID, "error", err)
		} else if paused {
			slog.Info("order_submit_rejected_paused", "order_id", params.OrderID, "market", instrument.Symbol)
			writeJSON(w, http.StatusConflict, map[string]string{"error": tradingPausedError(instrument.Symbol)})
			return
		}
		// New exposure waits while spot has moved away from the on-chain index (index_lag.go). The
		// perp only: a spot market under the same SRM has no index to lag behind.
		if s.indexLag != nil && instrument.IsPerpetual() {
			_, raw, err := s.perp.marketState(r.Context(), instrument)
			if err != nil {
				slog.Warn("order_submit_index_unreadable", "order_id", params.OrderID, "error", err)
				writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "the perp index could not be read; retry shortly"})
				return
			}
			if err := s.indexLag.allows(raw.index); err != nil {
				slog.Info("order_submit_rejected_index_lag", "order_id", params.OrderID, "error", err)
				status := http.StatusUnprocessableEntity
				if errors.Is(err, errIndexBlind) {
					status = http.StatusServiceUnavailable
				}
				writeJSON(w, status, errorBody(err))
				return
			}
		}
	}
	if instrument, ok := s.instruments.ByAssetAndSubID(strings.ToLower(params.AssetAddress), params.SubID); ok && instrument.IsFuture() {
		if status, msg := s.admitFuture(r.Context(), instrument, params); msg != "" {
			slog.Info("order_submit_rejected_future", "order_id", params.OrderID, "market", instrument.Symbol, "error", msg)
			writeJSON(w, status, map[string]string{"error": msg})
			return
		}
	}
	if instrument, ok := s.instruments.ByAssetAndSubID(strings.ToLower(params.AssetAddress), params.SubID); ok && instrument.IsOption() {
		if status, msg := s.admitOption(r.Context(), instrument, params); msg != "" {
			slog.Info("order_submit_rejected_option", "order_id", params.OrderID, "market", instrument.Symbol, "error", msg)
			writeJSON(w, status, map[string]string{"error": msg})
			return
		}
	}
	params = s.closeOnlyOrder(params)
	if params.ReduceOnly {
		if status, msg := s.admitReduceOnly(r.Context(), params); msg != "" {
			slog.Info("order_submit_rejected_reduce_only", "order_id", params.OrderID, "subaccount_id", params.SubaccountID, "error", msg)
			writeJSON(w, status, map[string]string{"error": msg})
			return
		}
	}
	order, err := s.orders.Create(r.Context(), params)
	if err != nil {
		// A post-only order that would cross is a rejection the caller asked for, not a failure.
		// 422 rather than 400: the request was well formed, and it is the state of the book -- not
		// the payload -- that makes it unacceptable, so the same bytes may succeed a moment later.
		if errors.Is(err, orders.ErrWouldCross) {
			slog.Info(
				"post_only_rejected",
				"order_id", params.OrderID,
				"side", params.Side,
				"limit_price_ticks", params.LimitPriceTicks,
			)
			writeJSON(w, http.StatusUnprocessableEntity, map[string]string{
				"error": "post_only order would cross the resting book and was not accepted; " +
					"reprice away from the opposing top of book and resubmit",
			})
			return
		}
		statusCode := http.StatusInternalServerError
		if strings.Contains(err.Error(), "duplicate order") {
			statusCode = http.StatusConflict
		}
		slog.Error("create order", "error", err)
		writeJSON(w, statusCode, errorBody(err))
		return
	}

	slog.Info(
		"order_submit_trace",
		"order_id", order.OrderID,
		"asset_address", strings.ToLower(order.AssetAddress),
		"sub_id", order.SubID,
		"side", order.Side,
		"desired_amount", order.DesiredAmount,
		"filled_amount", order.FilledAmount,
		"limit_price", order.LimitPrice,
		"limit_price_ticks", order.LimitPriceTicks,
		"status", order.Status,
	)

	instrument, _ := s.instruments.ByAssetAndSubID(strings.ToLower(order.AssetAddress), order.SubID)
	writeJSON(w, http.StatusCreated, orderResponse{Order: presentOrder(order, instrument)})
}

func (s *Server) handleCancelOrder(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid request body"})
		return
	}

	var req cancelOrderRequest
	if err := json.Unmarshal(body, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
		return
	}

	requester := resolveCancelRequester(r)
	sourceIP := resolveSourceIP(r)
	internal := cancelInternalHeaders(r)
	slog.Info(
		"order_cancel_request",
		"body", string(body),
		"requester", requester,
		"service", strings.TrimSpace(req.Service),
		"user_agent", r.UserAgent(),
		"source_ip", sourceIP,
		"internal_headers", internal,
	)

	if err := req.validate(); err != nil {
		writeJSON(w, http.StatusBadRequest, errorBody(err))
		return
	}

	reason := strings.TrimSpace(req.Reason)
	if reason == "" {
		reason = "unspecified"
	}
	cancelParams := orders.CancelOrderParams{
		OwnerAddress: strings.ToLower(req.OwnerAddress),
		Nonce:        req.Nonce,
		Reason:       reason,
		CancelledBy:  requester,
	}
	targetOrder, err := s.orders.FindActiveByOwnerNonce(r.Context(), cancelParams)
	if err != nil {
		if errors.Is(err, orders.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]string{"error": "active order not found"})
			return
		}
		slog.Error("load cancel target", "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to resolve cancel target"})
		return
	}
	if err := s.validateCancelNamespace(req, targetOrder); err != nil {
		slog.Warn(
			"cancel_namespace_violation",
			"order_id", targetOrder.OrderID,
			"service", strings.TrimSpace(req.Service),
			"reason", strings.TrimSpace(req.Reason),
			"error", err,
		)
		writeJSON(w, http.StatusForbidden, errorBody(err))
		return
	}
	// Signature check is observe-first: the outcome is always logged, but a cancel is rejected on
	// it only once EnforceCancelSignatures is on, so unsigned clients keep working until they ship
	// signed cancels. An unverifiable check (RPC failure) returns nil and never rejects.
	if sigErr := s.verifyCancelSignature(r.Context(), req, time.Now()); sigErr != nil && s.cfg.EnforceCancelSignatures {
		writeJSON(w, http.StatusUnauthorized, errorBody(sigErr))
		return
	}

	order, err := s.orders.CancelByOwnerNonce(r.Context(), cancelParams)
	if err != nil {
		if errors.Is(err, orders.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]string{"error": "active order not found"})
			return
		}
		slog.Error("cancel order", "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to cancel order"})
		return
	}

	slog.Info(
		"order_cancel_trace",
		"order_id", order.OrderID,
		"owner", order.OwnerAddress,
		"request_owner", strings.ToLower(req.OwnerAddress),
		"requester", requester,
		"service", strings.TrimSpace(req.Service),
		"user_agent", r.UserAgent(),
		"source_ip", sourceIP,
		"internal_headers", internal,
		"reason", reason,
	)

	instrument, _ := s.instruments.ByAssetAndSubID(strings.ToLower(order.AssetAddress), order.SubID)
	writeJSON(w, http.StatusOK, orderResponse{Order: presentOrder(order, instrument)})
}

func (s *Server) validateCancelNamespace(req cancelOrderRequest, target orders.Order) error {
	service := strings.TrimSpace(req.Service)
	if service == "" {
		return nil
	}
	orderID := strings.ToLower(strings.TrimSpace(target.OrderID))
	for _, prefix := range s.cfg.CancelProtectedOrderPrefixes {
		if strings.HasPrefix(orderID, prefix) {
			return fmt.Errorf("service-tagged cancels are not allowed for protected namespace %q", prefix)
		}
	}
	return nil
}

func resolveCancelRequester(r *http.Request) string {
	candidates := []string{
		"X-Principal",
		"X-Authenticated-User",
		"X-Forwarded-User",
		"X-User",
		"X-User-ID",
	}
	for _, key := range candidates {
		if value := strings.TrimSpace(r.Header.Get(key)); value != "" {
			return value
		}
	}
	if value := strings.TrimSpace(r.Header.Get("Authorization")); value != "" {
		parts := strings.Fields(value)
		if len(parts) > 0 {
			return strings.ToLower(parts[0]) + "_token"
		}
		return "authorization_present"
	}
	return "anonymous"
}

func resolveSourceIP(r *http.Request) string {
	if forwarded := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); forwarded != "" {
		if parts := strings.Split(forwarded, ","); len(parts) > 0 {
			if ip := strings.TrimSpace(parts[0]); ip != "" {
				return ip
			}
		}
	}
	if realIP := strings.TrimSpace(r.Header.Get("X-Real-IP")); realIP != "" {
		return realIP
	}
	if cfIP := strings.TrimSpace(r.Header.Get("CF-Connecting-IP")); cfIP != "" {
		return cfIP
	}
	host, _, err := net.SplitHostPort(strings.TrimSpace(r.RemoteAddr))
	if err == nil && host != "" {
		return host
	}
	return strings.TrimSpace(r.RemoteAddr)
}

func cancelInternalHeaders(r *http.Request) map[string]string {
	keys := []string{
		"X-Forwarded-For",
		"X-Real-IP",
		"X-Forwarded-Proto",
		"X-Forwarded-Host",
		"X-Forwarded-Port",
		"X-Envoy-External-Address",
		"X-Request-ID",
		"X-Railway-Edge",
		"X-Railway-Request-ID",
		"Fly-Client-IP",
		"CF-Connecting-IP",
		"True-Client-IP",
	}
	headers := make(map[string]string)
	for _, key := range keys {
		if value := strings.TrimSpace(r.Header.Get(key)); value != "" {
			headers[key] = value
		}
	}
	return headers
}

// unknownMarketResponse is the 400 for a request that names no listed market. It carries the
// identifiers the venue does accept, so a caller holding a stale or misspelled symbol can see what
// to send instead of guessing.
type unknownMarketResponse struct {
	Error   string   `json:"error"`
	Message string   `json:"message"`
	Markets []string `json:"markets"`
}

// resolveMarket reads the market a request names -- symbol, or asset_address with an optional
// sub_id -- through the registry's exact-match lookup, and refuses with a 400 when the request
// names none or names one the venue does not list. It never falls through to another market: until
// this, an unknown symbol was answered with the spot book under the caller's own name for it.
func (s *Server) resolveMarket(w http.ResponseWriter, r *http.Request) (instruments.Metadata, bool) {
	query := r.URL.Query()
	symbol := strings.TrimSpace(query.Get("symbol"))
	assetAddress := strings.TrimSpace(query.Get("asset_address"))

	var identifier string
	switch {
	case symbol != "":
		identifier = symbol
	case assetAddress != "":
		subID := strings.TrimSpace(query.Get("sub_id"))
		if subID == "" {
			subID = "0"
		}
		identifier = assetAddress + ":" + subID
	default:
		writeJSON(w, http.StatusBadRequest, unknownMarketResponse{
			Error:   "unknown_market",
			Message: "symbol or asset_address is required",
			Markets: s.marketIdentifiers(),
		})
		return instruments.Metadata{}, false
	}

	if item, deprecated, ok := s.instruments.ResolveIdentifier(identifier); ok {
		if deprecated {
			markDeprecatedIdentifier(w, item)
		}
		return item, true
	}
	writeJSON(w, http.StatusBadRequest, unknownMarketResponse{
		Error:   "unknown_market",
		Message: "no such market: " + identifier,
		Markets: s.marketIdentifiers(),
	})
	return instruments.Metadata{}, false
}

// markDeprecatedIdentifier flags a response to a request that named its market by a deprecated
// alias. The body already carries the canonical name; the headers say the one sent is on its way
// out and what to send instead.
func markDeprecatedIdentifier(w http.ResponseWriter, market instruments.Metadata) {
	w.Header().Set("Deprecation", "true")
	w.Header().Set("X-Canonical-Market", market.Symbol)
}

// marketIdentifiers is the registry's accepted symbols, never nil, so the JSON reads as a list.
func (s *Server) marketIdentifiers() []string {
	ids := s.instruments.Identifiers()
	if ids == nil {
		ids = []string{}
	}
	return ids
}

func writeJSON(w http.ResponseWriter, statusCode int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(statusCode)
	_ = json.NewEncoder(w).Encode(payload)
}

func remainingAmountString(desired string, filled string) (string, error) {
	desiredInt, ok := new(big.Int).SetString(strings.TrimSpace(desired), 10)
	if !ok {
		return "", fmt.Errorf("invalid desired amount")
	}
	filledInt, ok := new(big.Int).SetString(strings.TrimSpace(filled), 10)
	if !ok {
		return "", fmt.Errorf("invalid filled amount")
	}
	remaining := new(big.Int).Sub(desiredInt, filledInt)
	if remaining.Sign() < 0 {
		return "", fmt.Errorf("filled amount exceeds desired amount")
	}
	return remaining.String(), nil
}

func presentOrders(items []orders.Order, instrument instruments.Metadata) []presentedOrder {
	if len(items) == 0 {
		return []presentedOrder{}
	}

	presented := make([]presentedOrder, 0, len(items))
	for _, item := range items {
		presented = append(presented, presentOrder(item, instrument))
	}
	return presented
}

func presentTrades(items []orders.TradeFill, instrument instruments.Metadata) []presentedTrade {
	if len(items) == 0 {
		return []presentedTrade{}
	}

	presented := make([]presentedTrade, 0, len(items))
	for _, item := range items {
		spotContract, _ := deriveSpotContractFromTrade(item, instrument)
		txHash := ""
		if item.TxHash != nil {
			txHash = *item.TxHash
		}
		presented = append(presented, presentedTrade{
			TradeID:        item.TradeID,
			AssetAddress:   strings.ToLower(item.AssetAddress),
			SubID:          item.SubID,
			Price:          item.Price,
			Size:           item.Size,
			AggressorSide:  item.AggressorSide,
			TakerOrderID:   item.TakerOrderID,
			MakerOrderID:   item.MakerOrderID,
			CreatedAt:      item.CreatedAt,
			TxHash:         txHash,
			Source:         item.Source,
			ContractType:   instrument.ContractType,
			SettlementType: instrument.SettlementType,
			Market:         instrument.Symbol,
			SpotContract:   spotContract,
		})
	}
	return presented
}

func presentTradeStats(stats orders.TradeStats24h) presentedTradeStats {
	return presentedTradeStats{
		Change:      stats.Change,
		High:        stats.High,
		Last:        stats.Last,
		Low:         stats.Low,
		Volume:      stats.Volume,
		QuoteVolume: stats.QuoteVolume,
	}
}

func (s *Server) logRegisteredMarkets() {
	if s.instruments == nil {
		return
	}

	for _, item := range s.instruments.Enabled() {
		slog.Info(
			"market registered",
			"market", item.Symbol,
			"asset_address", item.AssetAddress,
			"sub_id", item.SubID,
			"contract_type", item.ContractType,
			"settlement_type", item.SettlementType,
			"loaded_in_matcher", item.Enabled,
		)
	}
}

func (s *Server) logMarketQuery(ctx context.Context, event string, market instruments.Metadata) {
	diagnostics := s.marketDiagnosticsPayload(ctx, market)
	slog.Info(
		event,
		"market", diagnostics.Market,
		"asset_address", diagnostics.AssetAddress,
		"sub_id", diagnostics.SubID,
		"loaded_in_matcher", diagnostics.LoadedInMatcher,
		"open_bid_count", diagnostics.OpenBidCount,
		"open_ask_count", diagnostics.OpenAskCount,
		"trade_count", diagnostics.TradeCount,
		"last_trade_timestamp", diagnostics.LastTradeTimestamp,
	)
}

func (s *Server) marketDiagnosticsPayload(ctx context.Context, market instruments.Metadata) marketDiagnosticsResponse {
	response := marketDiagnosticsResponse{
		Market:          market.Symbol,
		AssetAddress:    strings.ToLower(market.AssetAddress),
		SubID:           market.SubID,
		ContractType:    market.ContractType,
		SettlementType:  market.SettlementType,
		LoadedInMatcher: market.Enabled,
	}

	if s.pool == nil || s.orders == nil || market.AssetAddress == "" {
		return response
	}

	diagnostics, err := s.orders.GetMarketDiagnostics(ctx, market.AssetAddress, market.SubID)
	if err != nil {
		slog.Error("load market diagnostics", "market", market.Symbol, "error", err)
		return response
	}

	response.OpenBidCount = diagnostics.OpenBidCount
	response.OpenAskCount = diagnostics.OpenAskCount
	response.TradeCount = diagnostics.TradeCount
	if diagnostics.LastTradeTimestamp != nil {
		timestamp := diagnostics.LastTradeTimestamp.Unix()
		response.LastTradeTimestamp = &timestamp
	}

	return response
}

func presentOrder(order orders.Order, instrument instruments.Metadata) presentedOrder {
	spotContract, _ := deriveSpotContractFromOrder(order, instrument)
	presented := presentedOrder{
		OrderID:          order.OrderID,
		OwnerAddress:     order.OwnerAddress,
		SignerAddress:    order.SignerAddress,
		SubaccountID:     order.SubaccountID,
		RecipientID:      order.RecipientID,
		Nonce:            order.Nonce,
		Side:             order.Side,
		AssetAddress:     order.AssetAddress,
		SubID:            order.SubID,
		DesiredAmount:    order.DesiredAmount,
		FilledAmount:     order.FilledAmount,
		LimitPrice:       order.LimitPrice,
		WorstFee:         order.WorstFee,
		Expiry:           order.Expiry,
		PostOnly:         order.PostOnly,
		ReduceOnly:       order.ReduceOnly,
		ActionJSON:       order.ActionJSON,
		Signature:        order.Signature,
		Status:           order.Status,
		CreatedAt:        order.CreatedAt,
		Market:           instrument.Symbol,
		ContractType:     instrument.ContractType,
		SettlementType:   instrument.SettlementType,
		BaseAssetSymbol:  instrument.BaseAssetSymbol,
		QuoteAssetSymbol: instrument.QuoteAssetSymbol,
		ExpiryTimestamp:  instrument.ExpiryTimestamp,
		PriceSemantics:   instrument.PriceSemantics,
		DisplayName:      instrument.DisplayName,
		DisplayLabel:     instrument.DisplayLabel,
		DisplaySemantic:  instrument.DisplaySemantics,
		TickSize:         instrument.TickSize,
		SpotContract:     spotContract,
	}
	return presented
}

func presentMarket(market instruments.Metadata) marketPresentation {
	return marketPresentation{
		Market:               market.Symbol,
		ContractType:         market.ContractType,
		SettlementType:       market.SettlementType,
		BaseAssetSymbol:      market.BaseAssetSymbol,
		QuoteAssetSymbol:     market.QuoteAssetSymbol,
		ExpiryTimestamp:      market.ExpiryTimestamp,
		PriceSemantics:       market.PriceSemantics,
		DisplaySemantics:     market.DisplaySemantics,
		DisplayName:          market.DisplayName,
		DisplayLabel:         market.DisplayLabel,
		TickSize:             market.TickSize,
		MinSize:              market.MinSize,
		AmountStep:           amountAtomicStep(market),
		TakerFeeBps:          market.TakerFeeBps,
		MakerFeeBps:          market.MakerFeeBps,
		ContractMultiplier:   market.ContractMultiplier,
		AmountScale:          market.AmountScale,
		SettlementNote:       market.SettlementNote,
		PricingModel:         market.PricingModel,
		DisplayPriceKind:     market.DisplayPriceKind,
		AssetAddress:         strings.ToLower(market.AssetAddress),
		SubID:                market.SubID,
		OrderEntrySpec:       market.OrderEntrySpec,
		UIPriceUnit:          market.UIPriceUnit,
		UISizeUnit:           market.UISizeUnit,
		UISideMeaning:        market.UISideMeaning,
		EnginePriceUnit:      market.EnginePriceUnit,
		EngineAmountUnit:     market.EngineAmountUnit,
		EngineSidePolicy:     market.EngineSidePolicy,
		UIPriceToEngine:      market.UIPriceToEngine,
		UISizeToEngine:       market.UISizeToEngine,
		UIPriceDecimals:      market.UIPriceDecimals,
		UISizeDecimals:       market.UISizeDecimals,
		TradeModuleAddress:   strings.ToLower(market.TradeModuleAddress),
		QuoteAssetAddress:    strings.ToLower(market.QuoteAssetAddress),
		MarginManagerAddress: strings.ToLower(market.MarginManagerAddress),
	}
}

func (s *Server) presentMarket(ctx context.Context, market instruments.Metadata) marketPresentation {
	presentation := presentMarket(market)
	if s.pool == nil || s.orders == nil || market.AssetAddress == "" {
		return presentation
	}

	diagnostics, err := s.orders.GetMarketDiagnostics(ctx, market.AssetAddress, market.SubID)
	if err != nil {
		slog.Error("load market trade state", "market", market.Symbol, "error", err)
		return presentation
	}
	if diagnostics.LastTradeTimestamp != nil {
		timestamp := diagnostics.LastTradeTimestamp.Unix()
		presentation.LastTradeTimestamp = &timestamp
	}

	return presentation
}
