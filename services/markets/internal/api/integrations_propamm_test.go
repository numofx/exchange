package api

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/numofx/matching-backend/internal/config"
	"github.com/numofx/matching-backend/internal/instruments"
)

const (
	testVault = "0x22a87930822ca6abf1cae26b36b638ef8345c47e"
	testBase  = "0x46c85152bfe9f96829aa94755d9f915f9b10ef5f"
	testQuote = "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
)

func hexWord(n *big.Int) string { s := n.Text(16); return strings.Repeat("0", 64-len(s)) + s }

// stubVaultRPC answers as the vault would: 6-decimal tokens, 1,500 cNGN per USDC bought, 1,510 per USDC sold, no
// fill above 1,000 USDC a side, and two swaps an hour ago.
func stubVaultRPC(t *testing.T) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Method string            `json:"method"`
			Params []json.RawMessage `json:"params"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			t.Errorf("decode request: %v", err)
		}
		var result any
		switch req.Method {
		case "eth_blockNumber":
			result = "0x200"
		case "eth_getBlockByNumber":
			result = map[string]string{"timestamp": fmt.Sprintf("0x%x", time.Now().Add(-time.Hour).Unix())}
		case "eth_getLogs":
			word := func(n int64) string { return hexWord(big.NewInt(n)) }
			result = []map[string]any{
				// bought 150,000 cNGN for 100 USDC
				{"data": "0x" + word(0) + word(100_000_000) + word(150_000_000_000) + word(0) + word(0) + word(0),
					"blockNumber": "0x150", "logIndex": "0x1", "transactionHash": "0xaa", "topics": []string{}},
				// sold 302,000 cNGN for 200 USDC
				{"data": "0x" + word(1) + word(302_000_000_000) + word(200_000_000) + word(0) + word(0) + word(0),
					"blockNumber": "0x151", "logIndex": "0x0", "transactionHash": "0xbb", "topics": []string{}},
			}
		case "eth_call":
			var call struct {
				Data string `json:"data"`
			}
			_ = json.Unmarshal(req.Params[0], &call)
			data, _ := hex.DecodeString(strings.TrimPrefix(call.Data, "0x"))
			switch hex.EncodeToString(data[:4]) {
			case "313ce567": // decimals()
				result = "0x" + hexWord(big.NewInt(6))
			case "468f9321": // quoteBatch(address,address,uint256[],address)
				tokenIn := "0x" + hex.EncodeToString(data[4+32+12:4+64])
				n := int(new(big.Int).SetBytes(data[4+128 : 4+160]).Int64())
				var outs, fees strings.Builder
				for i := range n {
					in := new(big.Int).SetBytes(data[4+160+i*32 : 4+192+i*32])
					out := new(big.Int)
					if tokenIn == testQuote && in.Cmp(big.NewInt(1_000_000_000)) <= 0 {
						out.Mul(in, big.NewInt(1500))
					} else if tokenIn == testBase && in.Cmp(big.NewInt(1_510_000_000_000)) <= 0 {
						out.Quo(in, big.NewInt(1510))
					}
					outs.WriteString(hexWord(out))
					fees.WriteString(hexWord(new(big.Int)))
				}
				result = "0x" + hexWord(big.NewInt(64)) + hexWord(big.NewInt(int64(96+n*32))) + hexWord(big.NewInt(int64(n))) +
					outs.String() + hexWord(big.NewInt(int64(n))) + fees.String()
			default:
				t.Errorf("unexpected eth_call %x", data[:4])
			}
		default:
			t.Errorf("unexpected method %s", req.Method)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": 1, "result": result})
	}))
}

// The vault is served through the real handlers and config: the wiring, not just the reader.
func TestIntegrationsServeThePropVault(t *testing.T) {
	rpc := stubVaultRPC(t)
	defer rpc.Close()
	cfg := config.Config{ChainRPCURL: rpc.URL, PropAMM: &config.PropAMMSource{
		Vault: testVault, Base: testBase, Quote: testQuote, BaseSymbol: "cNGN", QuoteSymbol: "USDC", StartBlock: 0x100,
	}}
	server := NewServer(cfg, nil, instruments.DefaultRegistry(cfg))
	get := func(handler http.HandlerFunc, target string) *httptest.ResponseRecorder {
		rec := httptest.NewRecorder()
		handler(rec, httptest.NewRequest(http.MethodGet, target, nil))
		return rec
	}

	// Before the tape is indexed, trades say so rather than serving an empty history.
	if rec := get(server.handleIntegrationTrades, "/integrations/trades?ticker_id=cNGN_USDC"); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("trades before sync: %d %s", rec.Code, rec.Body.String())
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go server.propamm.Run(ctx)
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := server.propamm.Trades(0, 1); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the swap index never synced")
		}
		time.Sleep(10 * time.Millisecond)
	}

	t.Run("orderbook", func(t *testing.T) {
		rec := get(server.handleIntegrationOrderbook, "/integrations/orderbook?ticker_id=cNGN_USDC&depth=10")
		if rec.Code != http.StatusOK {
			t.Fatalf("status=%d body=%s", rec.Code, rec.Body.String())
		}
		var got integrationOrderbookResponse
		_ = json.Unmarshal(rec.Body.Bytes(), &got)
		// Asks fill up to 1,000 USDC (four rungs: 10, 100, 500, 1,000), each at 1/1500 USDC per cNGN.
		if got.TickerID != "cNGN_USDC" || len(got.Asks) != 4 || got.Asks[0][0] != "0.000666666667" || got.Asks[0][1] != "15000" {
			t.Fatalf("asks %+v", got.Asks)
		}
		if len(got.Bids) == 0 || got.Bids[0][0] != "0.0006622516" {
			t.Fatalf("bids %+v", got.Bids)
		}
	})

	t.Run("tickers", func(t *testing.T) {
		rec := get(server.handleIntegrationTickers, "/integrations/tickers")
		var got []integrationTicker
		if rec.Code != http.StatusOK || json.Unmarshal(rec.Body.Bytes(), &got) != nil || len(got) != 1 {
			t.Fatalf("status=%d body=%s", rec.Code, rec.Body.String())
		}
		tk := got[0]
		if tk.TickerID != "cNGN_USDC" || tk.BaseCurrency != "cNGN" || tk.TargetCurrency != "USDC" ||
			tk.BaseVolume != "452000" || tk.TargetVolume != "300" || *tk.Bid != "0.0006622516" || *tk.Ask != "0.000666666667" {
			t.Fatalf("ticker %s", rec.Body.String())
		}
		// The latest fill sold 302,000 cNGN for 200 USDC.
		if *tk.LastPrice != "0.000662251655" {
			t.Fatalf("last %s", *tk.LastPrice)
		}
	})

	t.Run("trades, newest first, oriented to cNGN", func(t *testing.T) {
		rec := get(server.handleIntegrationTrades, "/integrations/trades?ticker_id=cngn-usdc&limit=1")
		var got integrationTradesResponse
		if rec.Code != http.StatusOK || json.Unmarshal(rec.Body.Bytes(), &got) != nil || len(got.Trades) != 1 {
			t.Fatalf("status=%d body=%s", rec.Code, rec.Body.String())
		}
		tr := got.Trades[0]
		if tr.Type != "sell" || tr.BaseVolume != "302000" || tr.TargetVolume != "200" || got.NextBeforeTradeID != tr.TradeID {
			t.Fatalf("trade %+v next %d", tr, got.NextBeforeTradeID)
		}
		rec = get(server.handleIntegrationTrades, fmt.Sprintf("/integrations/trades?ticker_id=cNGN_USDC&before_trade_id=%d", tr.TradeID))
		_ = json.Unmarshal(rec.Body.Bytes(), &got)
		if len(got.Trades) != 1 || got.Trades[0].Type != "buy" || got.Trades[0].BaseVolume != "150000" {
			t.Fatalf("older page %s", rec.Body.String())
		}
	})

	t.Run("an unknown ticker is still refused", func(t *testing.T) {
		if rec := get(server.handleIntegrationOrderbook, "/integrations/orderbook?ticker_id=USDC_cNGN"); rec.Code != http.StatusBadRequest {
			t.Fatalf("status=%d", rec.Code)
		}
	})
}
