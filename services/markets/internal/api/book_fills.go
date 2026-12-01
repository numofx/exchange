package api

import (
	"fmt"
	"log/slog"
	"net/http"
	"strconv"
	"strings"

	"github.com/numofx/matching-backend/internal/orders"
)

type bookFillPresentation struct {
	TradeID int64 `json:"trade_id"`
	// Market is the series' symbol; empty if the venue no longer lists it
	Market       string `json:"market"`
	SubaccountID string `json:"subaccount_id"`
	// Role is the account's part in the fill: taker or maker
	Role  string `json:"role"`
	Side  string `json:"side"`
	Price string `json:"price"`
	// Size in the series' order units, as /trades
	Size string `json:"size"`
	// Fee is what the account paid in USDC: the taker fee, 0 for a maker
	Fee       string `json:"fee"`
	TxHash    string `json:"tx_hash"`
	CreatedAt int64  `json:"created_at"`
}

// handleBookFills serves GET /book-fills?subaccount_id=[&symbol= | &asset_address=&sub_id=][&before_trade_id=][&limit=]:
// every OnchainBook fill the account took part in, as taker or maker, newest first. Public, as /book-orders: the
// book's Fill events are on chain. From the book indexer, so about 20 blocks behind the head. GET /fills is the
// matcher's only.
func (s *Server) handleBookFills(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	query := r.URL.Query()
	subaccount := strings.TrimSpace(query.Get("subaccount_id"))
	if !isDecimalID(subaccount) {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "subaccount_id must be a positive integer"})
		return
	}
	limit := bookOrdersDefaultLimit
	if raw := strings.TrimSpace(query.Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 || n > bookOrdersMaxLimit {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": fmt.Sprintf("limit must be 1 to %d", bookOrdersMaxLimit)})
			return
		}
		limit = n
	}
	filter := orders.AccountBookFillFilter{SubaccountID: subaccount, Limit: limit}
	if raw := strings.TrimSpace(query.Get("before_trade_id")); raw != "" {
		n, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || n < 1 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "before_trade_id must be a positive integer"})
			return
		}
		filter.Before = n
	}
	if query.Get("symbol") != "" || query.Get("asset_address") != "" {
		market, ok := s.resolveMarket(w, r)
		if !ok {
			return
		}
		filter.AssetAddress, filter.SubID = market.AssetAddress, market.SubID
	}
	items, err := s.orders.ListAccountBookFills(r.Context(), filter)
	if err != nil {
		slog.Error("list book fills", "subaccount", subaccount, "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to load book fills"})
		return
	}
	out := make([]bookFillPresentation, 0, len(items))
	for _, f := range items {
		p := bookFillPresentation{
			TradeID: f.TradeID, SubaccountID: f.SubaccountID, Role: f.Role, Side: string(f.Side), Price: f.Price,
			Size: f.Size, Fee: f.Fee, TxHash: f.TxHash, CreatedAt: f.CreatedAt.Unix(),
		}
		if m, ok := s.instruments.ByAssetAndSubID(f.AssetAddress, f.SubID); ok {
			p.Market = m.Symbol
		}
		out = append(out, p)
	}
	writeJSON(w, http.StatusOK, map[string]any{"subaccount_id": subaccount, "fills": out})
}
