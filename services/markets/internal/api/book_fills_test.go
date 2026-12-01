package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/numofx/matching-backend/internal/config"
	"github.com/numofx/matching-backend/internal/instruments"
	orderrepo "github.com/numofx/matching-backend/internal/orders"
)

// Fills written through the indexer's own path, read through the real router: each from the asking account's side.
func TestBookFillsByAccount(t *testing.T) {
	pool := openTestPool(t)
	ctx := context.Background()
	repo := orderrepo.NewRepository(pool)
	nonce := time.Now().UnixNano()
	book := testEurcBook
	sub := fmt.Sprint(1_900_000_000 + nonce%1_000_000)
	other := fmt.Sprint(1_800_000_000 + nonce%1_000_000)
	prefix := fmt.Sprintf("0x%064x", nonce)[:40]
	tx := func(i int) string { return fmt.Sprintf("%s%024x", prefix, i) }
	// Accounts of their own per run, so other runs' rows never show
	taker, maker := fmt.Sprint(5_000_000+nonce%1_000_000), fmt.Sprint(6_000_000+nonce%1_000_000)
	t.Cleanup(func() {
		_, _ = pool.Exec(ctx, "delete from trade_fills where source = 'book' and tx_hash like $1", prefix+"%")
		_, _ = pool.Exec(ctx, "delete from book_index_cursor where book_address = $1", book)
	})

	at := time.Unix(1_795_000_000, 0).UTC()
	fill := func(i int, subID, takerID, makerID string, side orderrepo.Side, price, size, fee string) orderrepo.BookFill {
		return orderrepo.BookFill{TxHash: tx(i), LogIndex: 0, BlockNumber: uint64(100 + i), BlockTime: at.Add(time.Duration(i) * time.Second),
			AssetAddress: eurcFuture, SubID: subID, TakerSubaccountID: takerID, MakerSubaccountID: makerID, Side: side,
			Price: price, Size: size, TakerFee: fee}
	}
	fills := []orderrepo.BookFill{
		fill(1, sub, taker, maker, orderrepo.SideBuy, "1.1", "300", "0.165"),
		fill(2, sub, maker, taker, orderrepo.SideBuy, "1.2", "100", "0.06"), // the account as maker: it sold
		fill(3, other, taker, maker, orderrepo.SideSell, "1.3", "50", "0.0325"),
	}
	if _, _, err := repo.ApplyBookEvents(ctx, book, fills, nil, nil, 200); err != nil {
		t.Fatal(err)
	}

	symbol := "EURC-TEST-" + sub
	cfg := config.Config{OnchainBooks: []config.OnchainBookSource{{Address: book, StartBlock: 1}}}
	registry := instruments.NewRegistry([]instruments.Metadata{{Symbol: symbol, AssetAddress: eurcFuture, SubID: sub,
		ContractType: instruments.ContractTypeFuture, Enabled: true}})
	router := NewServer(cfg, pool, registry).routes(newIntegrationCache(time.Second, time.Now))
	get := func(path string, want int) []map[string]any {
		t.Helper()
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
		if rec.Code != want {
			t.Fatalf("%s: %d %s", path, rec.Code, rec.Body.String())
		}
		var body struct {
			Fills []map[string]any `json:"fills"`
		}
		_ = json.Unmarshal(rec.Body.Bytes(), &body)
		return body.Fills
	}

	all := get("/book-fills?subaccount_id="+taker, http.StatusOK)
	if len(all) != 3 {
		t.Fatalf("every series %v", all)
	}
	// Newest first; in another series (not listed): no symbol
	if all[0]["market"] != "" || all[0]["side"] != "sell" || all[0]["role"] != "taker" {
		t.Fatalf("fill 3 %v", all[0])
	}
	if f := all[1]; f["role"] != "maker" || f["side"] != "sell" || f["fee"] != "0" || f["price"] != "1.2" || f["market"] != symbol {
		t.Fatalf("as maker %v", f)
	}
	if f := all[2]; f["role"] != "taker" || f["side"] != "buy" || f["fee"] != "0.165" || f["size"] != "300" || f["tx_hash"] != tx(1) {
		t.Fatalf("as taker %v", f)
	}
	// The maker's view of fill 1: it sold, paid nothing
	if f := get("/book-fills?subaccount_id="+maker+"&symbol="+symbol, http.StatusOK); len(f) != 2 || f[1]["side"] != "sell" || f[1]["fee"] != "0" {
		t.Fatalf("maker %v", f)
	}
	// One series, then paged before the newest
	series := get("/book-fills?subaccount_id="+taker+"&symbol="+symbol, http.StatusOK)
	if len(series) != 2 {
		t.Fatalf("series %v", series)
	}
	before := fmt.Sprint(int64(series[0]["trade_id"].(float64)))
	if page := get("/book-fills?subaccount_id="+taker+"&symbol="+symbol+"&before_trade_id="+before, http.StatusOK); len(page) != 1 || page[0]["price"] != "1.1" {
		t.Fatalf("page %v", page)
	}
	if empty := get("/book-fills?subaccount_id=999999999", http.StatusOK); empty == nil || len(empty) != 0 {
		t.Fatalf("empty %v", empty)
	}
	for _, bad := range []string{"/book-fills", "/book-fills?subaccount_id=0", "/book-fills?subaccount_id=60&limit=0",
		"/book-fills?subaccount_id=60&limit=501", "/book-fills?subaccount_id=60&before_trade_id=x"} {
		get(bad, http.StatusBadRequest)
	}
}
