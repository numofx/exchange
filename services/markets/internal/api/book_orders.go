package api

import (
	"fmt"
	"log/slog"
	"math/big"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/numofx/matching-backend/internal/orders"
)

const (
	bookOrdersDefaultLimit = 100
	bookOrdersMaxLimit     = 500
	// Price levels each side in /book-depth's `resting`
	bookDepthRestingLevels = 20
)

type bookOrderPresentation struct {
	Book     string `json:"book"`
	MarketID string `json:"market_id"`
	OrderID  string `json:"order_id"`
	// Market is the series' symbol; empty if the venue no longer lists it
	Market       string `json:"market"`
	SubaccountID string `json:"subaccount_id"`
	Side         string `json:"side"`
	Price        string `json:"price"`
	// Size and Remaining in the series' order units, as /trades; Contracts the remaining in contracts, as /book-depth
	Size               string `json:"size"`
	Remaining          string `json:"remaining"`
	RemainingContracts string `json:"remaining_contracts"`
	ReduceOnly         bool   `json:"reduce_only"`
	// ExpiresAt is the order's own expiry, null if none. An order past it stays on the book until a take or a cancel
	// removes it: listed as open, with status "expired" (no take fills it).
	ExpiresAt *int64 `json:"expires_at"`
	Status    string `json:"status"`
	// ReplacedBy is the order a larger size or a new expiry moved this one to
	ReplacedBy *string `json:"replaced_by"`
	PostedAt   int64   `json:"posted_at"`
	ClosedAt   *int64  `json:"closed_at"`
}

// handleBookOrders serves GET /book-orders?subaccount_id=[&symbol= | &asset_address=&sub_id=][&status=][&limit=]: an
// account's orders on the indexed OnchainBooks (v3 resting orders), newest first. status: open (the default), closed
// or all. Public, unlike /orders: these are the book's own events, which anyone can read on chain. Read from the book
// indexer, so about 20 blocks behind the head.
func (s *Server) handleBookOrders(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	books := s.indexedBooks()
	if len(books) == 0 {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "no onchain book is indexed"})
		return
	}
	query := r.URL.Query()
	subaccount := strings.TrimSpace(query.Get("subaccount_id"))
	if !isDecimalID(subaccount) {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "subaccount_id must be a positive integer"})
		return
	}
	status := strings.TrimSpace(query.Get("status"))
	if status == "" {
		status = "open"
	}
	if status != "open" && status != "closed" && status != "all" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "status must be open, closed or all"})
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
	filter := orders.BookOrderFilter{Books: books, SubaccountID: subaccount, Status: status, Limit: limit}
	if query.Get("symbol") != "" || query.Get("asset_address") != "" {
		market, ok := s.resolveMarket(w, r)
		if !ok {
			return
		}
		filter.AssetAddress, filter.SubID = market.AssetAddress, market.SubID
	}
	items, err := s.orders.ListBookOrders(r.Context(), filter)
	if err != nil {
		slog.Error("list book orders", "subaccount", subaccount, "error", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed to load book orders"})
		return
	}
	now := time.Now()
	out := make([]bookOrderPresentation, 0, len(items))
	for _, o := range items {
		out = append(out, s.presentBookOrder(o, now))
	}
	writeJSON(w, http.StatusOK, map[string]any{"subaccount_id": subaccount, "status": status, "orders": out})
}

// presentBookOrder is `o` as of `now`: an open order past its own expiry is "expired", still on the book (and still
// counted against the account's orders there) until a take or a cancel removes it.
func (s *Server) presentBookOrder(o orders.BookOrder, now time.Time) bookOrderPresentation {
	p := bookOrderPresentation{
		Book: o.BookAddress, MarketID: o.MarketID, OrderID: o.OrderID, SubaccountID: o.SubaccountID, Side: string(o.Side),
		Price: o.Price, Size: o.Size, Remaining: o.Remaining, RemainingContracts: weiToContracts(o.RemainingWei),
		ReduceOnly: o.ReduceOnly, Status: o.Status, ReplacedBy: o.ReplacedBy, PostedAt: o.PostedAt.Unix(),
	}
	if m, ok := s.instruments.ByAssetAndSubID(o.AssetAddress, o.SubID); ok {
		p.Market = m.Symbol
	}
	if o.ExpiresAt != nil {
		t := o.ExpiresAt.Unix()
		p.ExpiresAt = &t
		if p.Status == "open" && now.After(*o.ExpiresAt) {
			p.Status = "expired"
		}
	}
	if o.ClosedAt != nil {
		t := o.ClosedAt.Unix()
		p.ClosedAt = &t
	}
	return p
}

// restingDepth is a series' resting orders on its book as price levels, from the book indexer: what /book-depth's
// ladder already counts (the book's quote() walks splines and resting orders together), shown level by level.
type restingDepth struct {
	Bids []restingLevel `json:"bids"`
	Asks []restingLevel `json:"asks"`
}

type restingLevel struct {
	Price     string `json:"price"`
	Contracts string `json:"contracts"`
	Orders    int    `json:"orders"`
}

// resting reads a series' resting levels on `book`, or nil if the book is not indexed (books before v3 have none).
func (s *Server) resting(r *http.Request, book, assetAddress, subID string) (*restingDepth, error) {
	indexed := false
	for _, b := range s.indexedBooks() {
		indexed = indexed || strings.EqualFold(b, book)
	}
	if !indexed {
		return nil, nil
	}
	levels, err := s.orders.RestingLevels(r.Context(), book, assetAddress, subID, time.Now(), bookDepthRestingLevels)
	if err != nil {
		return nil, err
	}
	out := &restingDepth{Bids: []restingLevel{}, Asks: []restingLevel{}}
	for _, l := range levels {
		level := restingLevel{Price: l.Price, Contracts: weiToContracts(l.RemainingWei), Orders: l.Orders}
		if l.Side == orders.SideBuy {
			out.Bids = append(out.Bids, level)
		} else {
			out.Asks = append(out.Asks, level)
		}
	}
	return out, nil
}

func (s *Server) indexedBooks() []string {
	out := make([]string, 0, len(s.cfg.OnchainBooks))
	for _, b := range s.cfg.OnchainBooks {
		out = append(out, b.Address)
	}
	return out
}

func isDecimalID(v string) bool {
	if v == "" || len(v) > 78 || v[0] == '0' {
		return false
	}
	for _, c := range v {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// weiToContracts is a chain amount (1e18 a contract) as an exact decimal of contracts; "" if unreadable.
func weiToContracts(wei string) string {
	n, ok := new(big.Int).SetString(wei, 10)
	if !ok {
		return ""
	}
	r := new(big.Rat).SetFrac(n, new(big.Int).Exp(big.NewInt(10), big.NewInt(18), nil))
	for places := 0; places <= 18; places++ {
		scaled := new(big.Rat).Mul(r, new(big.Rat).SetInt(new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(places)), nil)))
		if scaled.IsInt() {
			return r.FloatString(places)
		}
	}
	return r.FloatString(18)
}
