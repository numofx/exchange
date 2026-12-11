package api

import (
	"net/http"

	"github.com/go-chi/chi/v5"
)

// routes builds the router Run serves. It is separate from Run so tests can drive requests through
// the real routing, and so the integration cache is provably in front of those endpoints rather
// than only present in the package.
func (s *Server) routes(integrations *integrationCache) chi.Router {
	router := chi.NewRouter()
	router.Get("/healthz", s.handleHealth)
	router.Get("/debug/markets", s.handleMarketDiagnostics)
	router.Get("/health", s.handleHealthReport)
	router.Get("/markets", publicRead(s.handleMarkets))
	router.Get("/book", publicRead(s.handleBook))
	router.Get("/book-depth", publicRead(s.handleBookDepth))
	router.Get("/book-orders", publicRead(s.handleBookOrders))
	router.Get("/book-fills", publicRead(s.handleBookFills))
	router.Get("/trades", publicRead(s.handleTrades))
	router.Get("/candles", publicRead(s.handleCandles))
	router.Get("/integrations/tickers", integrations.wrap(s.handleIntegrationTickers))
	router.Get("/integrations/orderbook", integrations.wrap(s.handleIntegrationOrderbook, "ticker_id", "depth"))
	router.Get("/integrations/trades", integrations.wrap(s.handleIntegrationTrades, "ticker_id", "limit", "before_trade_id"))
	router.Get("/orders", s.handleOrderHistory)
	router.Get("/fills", s.handleFills)
	router.Get("/positions", s.handlePositions)
	router.Get("/orders/{order_id}", s.handleGetOrderStatus)
	router.Post("/orders", s.handleCreateOrder)
	router.Post("/orders/cancel", s.handleCancelOrder)
	router.Post("/withdrawals", s.handleCreateWithdrawal)
	router.Post("/book-takes", s.handleCreateBookTake)
	router.Post("/custodian", s.handleCustodian)
	router.Get("/custodian/accounts", s.handleCustodianAccounts)
	router.Post("/custodian/stops", s.handleCustodianStops)
	router.Get("/custodian/stops", s.handleCustodianStopsList)
	router.Get("/custodian/stops/health", s.handleCustodianStopsHealth)
	router.Post("/custodian/stops/cancel", s.handleCustodianStopCancel)
	router.Post("/deposits", s.handleCreateDeposit)
	router.Get("/deposits/{action_hash}", s.handleGetDeposit)
	router.Get("/ws", s.handleWS)
	// The publisher's report is not public API, so it stays where the publisher calls it.
	router.Post("/v1/internal/index-status", s.handleIndexStatus)
	return router
}

// publicRead lets a browser on any origin read a public endpoint: chain data and market data, no account secrets, no
// credentials. Only simple GETs (no custom headers), so no preflight is needed.
func publicRead(h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		h(w, r)
	}
}
