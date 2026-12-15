package api

import (
	"errors"
	"log/slog"
	"math/big"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/numofx/matching-backend/internal/config"
	"github.com/numofx/matching-backend/internal/orders"
	"github.com/numofx/matching-backend/internal/propamm"
)

// The PropVault as an integrations pair. Spot left the off-chain book (delisted 2026-11-19) and now trades against
// this vault, routed by aggregators, so /integrations serves it under its BASE_QUOTE ticker: the book from the vault's
// quotes at a ladder of sizes, the ticker and the trades from its Swap events. Prices are quote per base (USDC per
// cNGN), as the off-chain pair was.

// propammPriceScale is the places a vault price is shown at: about 7 significant figures at 0.00066 USDC per cNGN.
const propammPriceScale = 12

func newPropAMM(cfg config.Config) *propamm.Vault {
	if cfg.PropAMM == nil {
		return nil
	}
	return propamm.New(propamm.Config{
		RPCURL:      strings.TrimSpace(cfg.ChainRPCURL),
		Vault:       cfg.PropAMM.Vault,
		Base:        cfg.PropAMM.Base,
		Quote:       cfg.PropAMM.Quote,
		BaseSymbol:  cfg.PropAMM.BaseSymbol,
		QuoteSymbol: cfg.PropAMM.QuoteSymbol,
		StartBlock:  cfg.PropAMM.StartBlock,
	})
}

// isPropAMMTicker reports whether the request's ticker_id names the vault's pair.
func (s *Server) isPropAMMTicker(r *http.Request) bool {
	return s.propamm != nil && s.propamm.Matches(r.URL.Query().Get("ticker_id"))
}

func writePropAMMError(w http.ResponseWriter, what string, err error) {
	if errors.Is(err, propamm.ErrNotSynced) {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": err.Error() + "; retry shortly"})
		return
	}
	slog.Error("integration propamm", "what", what, "error", err)
	writeJSON(w, http.StatusBadGateway, map[string]string{"error": "the vault could not be read; retry shortly"})
}

func propammPrice(p *big.Rat, roundUp bool) *string {
	if p == nil {
		return nil
	}
	formatted := formatDecimalDirected(p, propammPriceScale, roundUp)
	return &formatted
}

func (s *Server) propammTicker(r *http.Request) (integrationTicker, error) {
	baseDecimals, quoteDecimals, err := s.propamm.Decimals(r.Context())
	if err != nil {
		return integrationTicker{}, err
	}
	stats, err := s.propamm.Stats24h(time.Now())
	if err != nil {
		return integrationTicker{}, err
	}
	book, err := s.propamm.Book(r.Context())
	if err != nil {
		return integrationTicker{}, err
	}
	ticker := integrationTicker{
		TickerID:       s.propamm.TickerID(),
		BaseCurrency:   s.propamm.BaseSymbol(),
		TargetCurrency: s.propamm.QuoteSymbol(),
		LastPrice:      propammPrice(stats.Last, false),
		BaseVolume:     formatDecimalDirected(stats.BaseVolume, baseDecimals, false),
		TargetVolume:   formatDecimalDirected(stats.QuoteVolume, quoteDecimals, false),
		High:           propammPrice(stats.High, false),
		Low:            propammPrice(stats.Low, false),
	}
	// Rounded as the orderbook's top levels are, so the two endpoints agree.
	if len(book.Bids) > 0 {
		ticker.Bid = propammPrice(book.Bids[0].Price, false)
	}
	if len(book.Asks) > 0 {
		ticker.Ask = propammPrice(book.Asks[0].Price, true)
	}
	return ticker, nil
}

func (s *Server) handlePropAMMOrderbook(w http.ResponseWriter, r *http.Request) {
	depth, ok := parseBoundedQueryInt(r, "depth", integrationBookDefaultDepth, integrationBookMaxDepth)
	if !ok {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "depth must be between 1 and " + strconv.Itoa(integrationBookMaxDepth)})
		return
	}
	baseDecimals, _, err := s.propamm.Decimals(r.Context())
	if err != nil {
		writePropAMMError(w, "orderbook", err)
		return
	}
	book, err := s.propamm.Book(r.Context())
	if err != nil {
		writePropAMMError(w, "orderbook", err)
		return
	}
	writeJSON(w, http.StatusOK, integrationOrderbookResponse{
		TickerID:  s.propamm.TickerID(),
		Timestamp: book.At.UnixMilli(),
		Bids:      propammLevels(book.Bids, baseDecimals, false, depth),
		Asks:      propammLevels(book.Asks, baseDecimals, true, depth),
	})
}

// propammLevels formats a side best first: bid prices round down and ask prices up, sizes down, so nothing shown is
// better than the vault quotes.
func propammLevels(levels []propamm.Level, baseDecimals int, ask bool, depth int) []integrationLevel {
	out := []integrationLevel{}
	for _, l := range levels {
		if len(out) == depth {
			break
		}
		size := formatDecimalDirected(l.Size, baseDecimals, false)
		if size == "0" {
			continue
		}
		out = append(out, integrationLevel{formatDecimalDirected(l.Price, propammPriceScale, ask), size})
	}
	return out
}

func (s *Server) handlePropAMMTrades(w http.ResponseWriter, r *http.Request) {
	limit, ok := parseBoundedQueryInt(r, "limit", integrationTradesDefault, integrationTradesMax)
	if !ok {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "limit must be between 1 and " + strconv.Itoa(integrationTradesMax)})
		return
	}
	before := int64(0)
	if raw := strings.TrimSpace(r.URL.Query().Get("before_trade_id")); raw != "" {
		parsed, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || parsed <= 0 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "before_trade_id must be a positive integer"})
			return
		}
		before = parsed
	}
	baseDecimals, quoteDecimals, err := s.propamm.Decimals(r.Context())
	if err != nil {
		writePropAMMError(w, "trades", err)
		return
	}
	items, err := s.propamm.Trades(before, limit)
	if err != nil {
		writePropAMMError(w, "trades", err)
		return
	}
	trades := make([]integrationTrade, 0, len(items))
	for _, t := range items {
		side := orders.SideSell
		if t.Buy {
			side = orders.SideBuy
		}
		trades = append(trades, integrationTrade{
			TradeID:        t.ID,
			Price:          formatDecimal(t.Price, propammPriceScale),
			BaseVolume:     formatDecimal(t.Base, baseDecimals),
			TargetVolume:   formatDecimal(t.Quote, quoteDecimals),
			TradeTimestamp: t.Timestamp.UnixMilli(),
			Type:           side,
		})
	}
	next := int64(0)
	if len(items) == limit {
		next = items[len(items)-1].ID
	}
	writeJSON(w, http.StatusOK, integrationTradesResponse{TickerID: s.propamm.TickerID(), Trades: trades, NextBeforeTradeID: next})
}
