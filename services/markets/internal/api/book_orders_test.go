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

func TestIsDecimalIDAndWeiToContracts(t *testing.T) {
	for v, want := range map[string]bool{"1": true, "60": true, "": false, "0": false, "01": false, "-1": false, "1e3": false} {
		if isDecimalID(v) != want {
			t.Fatalf("isDecimalID(%q)", v)
		}
	}
	for wei, want := range map[string]string{"300000000000000000": "0.3", "1000000000000000000": "1", "0": "0", "1": "0.000000000000000001"} {
		if got := weiToContracts(wei); got != want {
			t.Fatalf("weiToContracts(%s) = %s, want %s", wei, got, want)
		}
	}
}

// Orders written through the indexer's own path, then read through the real router: /book-orders by account, status
// and series; /book-depth's resting levels beside the ladder.
func TestBookOrdersAndRestingDepth(t *testing.T) {
	pool := openTestPool(t)
	ctx := context.Background()
	repo := orderrepo.NewRepository(pool)
	nonce := time.Now().UnixNano()
	book := testEurcBook
	// A series of its own per run, so other runs' rows never show
	sub := fmt.Sprint(1_900_000_000 + nonce%1_000_000)
	tx := func(i int) string { return fmt.Sprintf("0x%064x", nonce+int64(i)) }
	t.Cleanup(func() {
		_, _ = pool.Exec(ctx, "delete from book_order_events where book_address = $1 and tx_hash like $2", book, fmt.Sprintf("0x%064x", nonce)[:40]+"%")
		_, _ = pool.Exec(ctx, "delete from book_orders where book_address = $1 and sub_id in ($2::numeric, $3::numeric)", book, sub,
			fmt.Sprint(1_800_000_000+nonce%1_000_000))
		_, _ = pool.Exec(ctx, "delete from book_index_cursor where book_address = $1", book)
	})

	at := time.Unix(1_795_000_000, 0).UTC()
	future := time.Now().Add(time.Hour).UTC().Truncate(time.Second)
	past := time.Now().Add(-time.Hour).UTC().Truncate(time.Second)
	ev := func(i int, kind orderrepo.BookOrderEventKind, order, account string) orderrepo.BookOrderEvent {
		return orderrepo.BookOrderEvent{Kind: kind, TxHash: tx(i), LogIndex: 0, BlockNumber: uint64(100 + i),
			BlockTime: at.Add(time.Duration(i) * time.Second), MarketID: "1", OrderID: order, SubaccountID: account,
			AssetAddress: eurcFuture, SubID: sub}
	}
	post := func(i int, order, account string, side orderrepo.Side, price, wei, size string, expires *time.Time) orderrepo.BookOrderEvent {
		e := ev(i, orderrepo.BookOrderPosted, order, account)
		e.Side, e.Price, e.AmountWei, e.Size, e.ExpiresAt = side, price, wei, size, expires
		return e
	}
	events := []orderrepo.BookOrderEvent{
		post(1, "1", "60", orderrepo.SideSell, "1.1001", "300000000000000000", "300", nil),
		post(2, "2", "60", orderrepo.SideSell, "1.1001", "200000000000000000", "200", &future),
		post(3, "3", "61", orderrepo.SideSell, "1.1003", "100000000000000000", "100", nil),
		post(4, "4", "60", orderrepo.SideBuy, "1.0998", "500000000000000000", "500", nil),
		post(5, "5", "61", orderrepo.SideBuy, "1.0999", "100000000000000000", "100", &past), // expired: not depth
		post(11, "8", "60", orderrepo.SideBuy, "1.0991", "100000000000000000", "100", &past),
		post(6, "6", "60", orderrepo.SideBuy, "1.0990", "100000000000000000", "100", nil),
		post(9, "7", "61", orderrepo.SideBuy, "1.0995", "300000000000000000", "300", nil),
	}
	fill := ev(7, orderrepo.BookOrderFilled, "1", "60")
	fill.AmountWei, fill.Size, fill.Price = "100000000000000000", "100", "1.1001"
	cancel := ev(8, orderrepo.BookOrderRemoved, "6", "60")
	cancel.Reason = "cancelled"
	// Account 60 in another series on the same book (market 2): left out when a symbol is asked for
	other := post(10, "1", "60", orderrepo.SideSell, "1.2", "100000000000000000", "100", nil)
	other.MarketID, other.SubID = "2", fmt.Sprint(1_800_000_000+nonce%1_000_000)
	events = append(events, fill, cancel, other)
	if _, _, err := repo.ApplyBookEvents(ctx, book, nil, nil, events, 200); err != nil {
		t.Fatal(err)
	}

	symbol := "EURC-TEST-" + sub
	cfg := config.Config{OnchainBooks: []config.OnchainBookSource{{Address: book, StartBlock: 1}}}
	registry := instruments.NewRegistry([]instruments.Metadata{{Symbol: symbol, AssetAddress: eurcFuture, SubID: sub,
		ContractType: instruments.ContractTypeFuture, Enabled: true}})
	server := NewServer(cfg, pool, registry)
	chain := &fakeBookChain{series: map[string][][2]string{book: {{eurcFuture, sub}}}}
	server.bookDepth = newBookDepthService(chain, []string{book})
	router := server.routes(newIntegrationCache(time.Second, time.Now))

	get := func(path string, want int) map[string]any {
		t.Helper()
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
		if rec.Code != want {
			t.Fatalf("%s: %d %s", path, rec.Code, rec.Body.String())
		}
		if got := rec.Header().Get("Access-Control-Allow-Origin"); got != "*" {
			t.Fatalf("%s: Access-Control-Allow-Origin %q", path, got)
		}
		var out map[string]any
		_ = json.Unmarshal(rec.Body.Bytes(), &out)
		return out
	}
	ids := func(body map[string]any) []string {
		var out []string
		for _, o := range body["orders"].([]any) {
			out = append(out, o.(map[string]any)["order_id"].(string))
		}
		return out
	}

	// Account 60's orders on the book in the series, newest first: 8, 4, 2, 1 (6 cancelled); 8 is past its expiry
	open := get("/book-orders?subaccount_id=60&symbol="+symbol, http.StatusOK)
	if got := fmt.Sprint(ids(open)); got != "[8 4 2 1]" {
		t.Fatalf("open %s", got)
	}
	if lapsed := open["orders"].([]any)[0].(map[string]any); lapsed["status"] != "expired" || lapsed["closed_at"] != nil ||
		lapsed["expires_at"] != float64(past.Unix()) {
		t.Fatalf("order 8 %v", lapsed)
	}
	if live := open["orders"].([]any)[2].(map[string]any); live["status"] != "open" || live["expires_at"] != float64(future.Unix()) {
		t.Fatalf("order 2 %v", live)
	}
	first := open["orders"].([]any)[3].(map[string]any)
	if first["remaining"] != "200" || first["remaining_contracts"] != "0.2" || first["size"] != "300" ||
		first["market"] != symbol || first["side"] != "sell" || first["status"] != "open" || first["expires_at"] != nil {
		t.Fatalf("order 1 %v", first)
	}
	// Without a series, every series: the other market's order 1 too (its series is not listed, so no symbol)
	all := get("/book-orders?subaccount_id=60", http.StatusOK)["orders"].([]any)
	if len(all) != 5 || all[1].(map[string]any)["market_id"] != "2" || all[1].(map[string]any)["market"] != "" {
		t.Fatalf("every series %v", all)
	}
	if got := fmt.Sprint(ids(get("/book-orders?subaccount_id=60&status=closed&symbol="+symbol, http.StatusOK))); got != "[6]" {
		t.Fatalf("closed %s", got)
	}
	if got := fmt.Sprint(ids(get("/book-orders?subaccount_id=60&status=all&limit=2&symbol="+symbol, http.StatusOK))); got != "[8 6]" {
		t.Fatalf("all, 2 %s", got)
	}
	// An empty list is [], never null
	if body := get("/book-orders?subaccount_id=999999&symbol="+symbol, http.StatusOK); len(body["orders"].([]any)) != 0 {
		t.Fatalf("%v", body)
	}
	for _, bad := range []string{"/book-orders", "/book-orders?subaccount_id=0", "/book-orders?subaccount_id=6x",
		"/book-orders?subaccount_id=60&status=pending", "/book-orders?subaccount_id=60&limit=0",
		"/book-orders?subaccount_id=60&limit=501"} {
		get(bad, http.StatusBadRequest)
	}

	// Depth: the ladder from the chain, and the resting levels from the indexer. Asks lowest first: 1.1001 holds orders
	// 1 (0.2 left) and 2 (0.2); 1.1003 order 3. Bids highest first: 1.0998 order 4, then 1.0995 order 7; order 5
	// expired, 6 cancelled.
	depth := get("/book-depth?symbol="+symbol, http.StatusOK)
	resting := depth["resting"].(map[string]any)
	asks, bids := resting["asks"].([]any), resting["bids"].([]any)
	if len(asks) != 2 || len(bids) != 2 {
		t.Fatalf("resting %v", resting)
	}
	if a := asks[0].(map[string]any); a["price"] != "1.1001" || a["contracts"] != "0.4" || a["orders"] != float64(2) {
		t.Fatalf("best ask %v", a)
	}
	if a := asks[1].(map[string]any); a["price"] != "1.1003" || a["contracts"] != "0.1" {
		t.Fatalf("second ask %v", a)
	}
	if b := bids[0].(map[string]any); b["price"] != "1.0998" || b["contracts"] != "0.5" || b["orders"] != float64(1) {
		t.Fatalf("best bid %v", b)
	}
	if b := bids[1].(map[string]any); b["price"] != "1.0995" || b["contracts"] != "0.3" {
		t.Fatalf("second bid %v", b)
	}
	if len(depth["asks"].([]any)) != len(bookDepthSizes)+1 {
		t.Fatalf("the ladder is still there: %v", depth["asks"])
	}

	// A book that is not indexed for orders shows no `resting` at all, rather than an empty book
	server.cfg.OnchainBooks = nil
	server.bookDepth = newBookDepthService(&fakeBookChain{series: map[string][][2]string{book: {{eurcFuture, sub}}}}, []string{book})
	router = server.routes(newIntegrationCache(time.Second, time.Now))
	if _, ok := get("/book-depth?symbol="+symbol, http.StatusOK)["resting"]; ok {
		t.Fatal("resting shown for a book that is not indexed")
	}
	get("/book-orders?subaccount_id=60", http.StatusNotFound)
}
