package matching

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/numofx/matching-backend/internal/config"
	"github.com/numofx/matching-backend/internal/instruments"
	"github.com/numofx/matching-backend/internal/orders"
)

func TestBookOrderTopicsMatchTheirSignatures(t *testing.T) {
	for sig, topic := range map[string]string{
		"OrderPosted(uint256,uint256,uint256,bool,uint256,uint256,uint64,bool)": bookOrderPostedTopic,
		"OrderChanged(uint256,uint256,uint256,uint256,uint64)":                  bookOrderChangedTopic,
		// OrderRemoval is an enum: uint8 in the ABI
		"OrderRemoved(uint256,uint256,uint256,uint8)":          bookOrderRemovedTopic,
		"OrderFilled(uint256,uint256,uint256,uint256,uint256)": bookOrderFilledTopic,
	} {
		if got := keccakHex(sig); got != topic {
			t.Fatalf("%s topic %s, want %s", sig, got, topic)
		}
	}
}

func topicWord(v int64) string { return "0x" + bookWord(big.NewInt(v)) }

func boolWord(b bool) string {
	if b {
		return bookWord(big.NewInt(1))
	}
	return bookWord(big.NewInt(0))
}

func orderLogAt(tx string, block, index uint64, topics []string, words ...string) rawBookLog {
	return rawBookLog{
		Topics: topics, Data: "0x" + strings.Join(words, ""),
		TransactionHash: tx, BlockNumber: fmt.Sprintf("0x%x", block), LogIndex: fmt.Sprintf("0x%x", index),
	}
}

func postedLog(tx string, block, index uint64, market, order, account int64, bid bool, price, amount *big.Int,
	expiry uint64, reduceOnly bool) rawBookLog {
	return orderLogAt(tx, block, index,
		[]string{bookOrderPostedTopic, topicWord(market), topicWord(order), topicWord(account)},
		boolWord(bid), bookWord(price), bookWord(amount), bookWord(new(big.Int).SetUint64(expiry)), boolWord(reduceOnly))
}

func filledLog(tx string, block, index uint64, market, order, account int64, amount, price *big.Int) rawBookLog {
	return orderLogAt(tx, block, index,
		[]string{bookOrderFilledTopic, topicWord(market), topicWord(order), topicWord(account)},
		bookWord(amount), bookWord(price))
}

func changedLog(tx string, block, index uint64, market, order, newOrder int64, amount *big.Int, expiry uint64) rawBookLog {
	return orderLogAt(tx, block, index, []string{bookOrderChangedTopic, topicWord(market), topicWord(order)},
		bookWord(big.NewInt(newOrder)), bookWord(amount), bookWord(new(big.Int).SetUint64(expiry)))
}

func removedLog(tx string, block, index uint64, market, order, account int64, reason int64) rawBookLog {
	return orderLogAt(tx, block, index,
		[]string{bookOrderRemovedTopic, topicWord(market), topicWord(order), topicWord(account)},
		bookWord(big.NewInt(reason)))
}

func TestDecodeOrderLogsRefusesWhatTheBookNeverEmits(t *testing.T) {
	ok := postedLog("0xa", 10, 2, 1, 7, 60, false, dec18(116, 2), dec18(3, 1), 0, false)
	reorged := removedLog("0xb", 9, 0, 1, 7, 60, 0)
	reorged.Removed = true
	got, err := decodeOrderLogs([]rawBookLog{
		filledLog("0xa", 10, 5, 1, 7, 60, dec18(1, 1), dec18(116, 2)), ok, reorged,
		fillLog("0xa", 10, 6, 1, 57, 60, true, dec18(1, 1), dec18(116, 2), big.NewInt(0)),
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0].kind != orders.BookOrderPosted || got[1].kind != orders.BookOrderFilled {
		t.Fatalf("decoded %+v: want posted then filled, the reorged entry and the Fill left out", got)
	}
	if got[0].isBid || got[0].price.Cmp(dec18(116, 2)) != 0 || got[0].account.Int64() != 60 {
		t.Fatalf("posted %+v", got[0])
	}

	bad := map[string]rawBookLog{
		"a topic short": orderLogAt("0xc", 1, 0, []string{bookOrderPostedTopic, topicWord(1), topicWord(2)},
			boolWord(true), bookWord(big.NewInt(1)), bookWord(big.NewInt(1)), bookWord(big.NewInt(0)), boolWord(false)),
		"a word short": orderLogAt("0xc", 1, 0,
			[]string{bookOrderFilledTopic, topicWord(1), topicWord(2), topicWord(3)}, bookWord(big.NewInt(1))),
		"a bool of 2": orderLogAt("0xc", 1, 0,
			[]string{bookOrderPostedTopic, topicWord(1), topicWord(2), topicWord(3)},
			bookWord(big.NewInt(2)), bookWord(big.NewInt(1)), bookWord(big.NewInt(1)), bookWord(big.NewInt(0)), boolWord(false)),
		"a reason past Purged": removedLog("0xc", 1, 0, 1, 2, 3, 5),
		"an expiry past uint64": orderLogAt("0xc", 1, 0, []string{bookOrderChangedTopic, topicWord(1), topicWord(2)},
			bookWord(big.NewInt(2)), bookWord(big.NewInt(1)), bookWord(new(big.Int).Lsh(big.NewInt(1), 64))),
	}
	for name, l := range bad {
		if _, err := decodeOrderLogs([]rawBookLog{l}); err == nil {
			t.Fatalf("%s: decoded", name)
		}
	}
}

// A resting account's OrderFilled events and the take's Fill for it must agree; a spline maker's Fill has none.
func TestCheckOrderFillsHoldsRestingFillsToTheTakesFill(t *testing.T) {
	raw := []rawBookLog{
		filledLog("0xa", 10, 1, 1, 7, 60, dec18(1, 1), dec18(116, 2)),
		filledLog("0xa", 10, 2, 1, 8, 60, dec18(5, 2), dec18(117, 2)),
		fillLog("0xa", 10, 3, 1, 57, 60, true, dec18(15, 2), dec18(116333, 5), big.NewInt(0)),
		fillLog("0xa", 10, 4, 1, 57, 56, true, dec18(1, 1), dec18(118, 2), big.NewInt(0)), // a spline maker
		takeLog("0xa", 10, 5, 1, 57, true, dec18(25, 2), dec18(117, 2), big.NewInt(0)),
	}
	fills, err := decodeBookLogs(raw)
	if err != nil {
		t.Fatal(err)
	}
	orderLogs, err := decodeOrderLogs(raw)
	if err != nil {
		t.Fatal(err)
	}
	if err := checkOrderFills(fills, orderLogs); err != nil {
		t.Fatal(err)
	}
	// One order's fill a wei short of the account's Fill
	short := append([]rawBookLog{}, raw...)
	short[1] = filledLog("0xa", 10, 2, 1, 8, 60, new(big.Int).Sub(dec18(5, 2), big.NewInt(1)), dec18(117, 2))
	orderLogs, _ = decodeOrderLogs(short)
	if err := checkOrderFills(fills, orderLogs); err == nil {
		t.Fatal("resting fills that do not sum to the take's Fill were accepted")
	}
	// An OrderFilled with no Fill for its account in that transaction
	orderLogs, _ = decodeOrderLogs([]rawBookLog{filledLog("0xb", 11, 1, 1, 9, 61, dec18(1, 1), dec18(116, 2))})
	if err := checkOrderFills(fills, orderLogs); err == nil {
		t.Fatal("a resting fill with no Fill was accepted")
	}
}

// The lifecycle, against the test database, through the indexer: posts, a take that fills a resting order in part,
// a cut in place, a replacement, a cancel and a full fill. Then the fail-closed cases: an event the stored orders
// cannot explain writes nothing, fills included, and holds the cursor.
func TestBookIndexerKeepsRestingOrders(t *testing.T) {
	databaseURL := os.Getenv("MARKETS_SERVICE_TEST_DATABASE_URL")
	if databaseURL == "" {
		t.Skip("MARKETS_SERVICE_TEST_DATABASE_URL is not set")
	}
	pool, err := pgxpool.New(context.Background(), databaseURL)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)
	ctx := context.Background()
	repo := orders.NewRepository(pool)

	nonce := time.Now().UnixNano()
	asset := fmt.Sprintf("0x%040x", nonce)
	book := fmt.Sprintf("0x%040x", nonce+1)
	const expiry = 1796050800
	tx := func(i int64) string { return fmt.Sprintf("0x%064x", nonce+10+i) }
	t.Cleanup(func() {
		for _, q := range []string{
			"delete from trade_fills where asset_address = $1",
			"delete from market_events where market_key = $1 || ':" + fmt.Sprint(expiry) + "'",
		} {
			_, _ = pool.Exec(ctx, q, asset)
		}
		for _, q := range []string{
			"delete from book_takes where book_address = $1",
			"delete from book_orders where book_address = $1",
			"delete from book_order_events where book_address = $1",
			"delete from book_index_cursor where book_address = $1",
		} {
			_, _ = pool.Exec(ctx, q, book)
		}
	})

	p116, p117 := dec18(116, 2), dec18(117, 2)
	chain := &bookChain{head: 1_000, markets: map[int64][2]string{1: {asset, fmt.Sprint(expiry)}}, calls: map[string]int{}}
	chain.logs = []rawBookLog{
		// account 60 rests 0.3 contracts at 1.16 (order 1) and 0.2 at 1.17 (order 2); account 61 0.1 at 1.17 (3)
		postedLog(tx(1), 500, 0, 1, 1, 60, false, p116, dec18(3, 1), 0, false),
		postedLog(tx(1), 500, 1, 1, 2, 60, false, p117, dec18(2, 1), 1_800_000_000, true),
		postedLog(tx(2), 501, 0, 1, 3, 61, false, p117, dec18(1, 1), 0, false),
		// account 57 takes 0.1 of order 1
		filledLog(tx(3), 502, 0, 1, 1, 60, dec18(1, 1), p116),
		fillLog(tx(3), 502, 1, 1, 57, 60, true, dec18(1, 1), p116, dec18(58, 3)),
		takeLog(tx(3), 502, 2, 1, 57, true, dec18(1, 1), p116, dec18(58, 3)),
		// order 2 cut in place to 0.15; order 1 grows to 0.4: posted as order 4, then the change
		changedLog(tx(4), 503, 0, 1, 2, 2, dec18(15, 2), 1_800_000_000),
		postedLog(tx(5), 504, 0, 1, 4, 60, false, p116, dec18(4, 1), 0, false),
		changedLog(tx(5), 504, 1, 1, 1, 4, dec18(4, 1), 0),
		// account 61 cancels order 3
		removedLog(tx(6), 505, 0, 1, 3, 61, 0),
		// account 58 takes all of order 4
		filledLog(tx(7), 506, 0, 1, 4, 60, dec18(4, 1), p116),
		fillLog(tx(7), 506, 1, 1, 58, 60, true, dec18(4, 1), p116, big.NewInt(0)),
		takeLog(tx(7), 506, 2, 1, 58, true, dec18(4, 1), p116, big.NewInt(0)),
	}
	rpc := chain.serve(t)
	defer rpc.Close()
	fee := 5
	cfg := config.Config{
		ChainRPCURL: rpc.URL,
		FutureSeries: []config.FutureSeries{{AssetAddress: asset, Expiry: expiry, ManagerAddress: "0x00000000000000000000000000000000000000e9",
			Kind: config.FutureKindLinear, BaseAsset: "EURC", ContractSize: "1000", TakerFeeBps: &fee}},
	}
	b := newBookIndexer(cfg, config.OnchainBookSource{Address: book, StartBlock: 400}, repo, instruments.DefaultRegistry(cfg))
	if err := b.tick(ctx); err != nil {
		t.Fatal(err)
	}

	type row struct {
		account, side, price, size, remaining, remainingWei, status string
		replacedBy                                                  *string
		expires                                                     *time.Time
		reduceOnly                                                  bool
	}
	read := func(order int64) row {
		t.Helper()
		var r row
		if err := pool.QueryRow(ctx, `select subaccount_id::text, side, price, size, remaining, remaining_wei::text, status,
replaced_by::text, expires_at, reduce_only from book_orders where book_address = $1 and market_id = 1 and order_id = $2`,
			book, order).Scan(&r.account, &r.side, &r.price, &r.size, &r.remaining, &r.remainingWei, &r.status,
			&r.replacedBy, &r.expires, &r.reduceOnly); err != nil {
			t.Fatalf("order %d: %v", order, err)
		}
		return r
	}
	// Order 1: 300 posted, 100 filled, then replaced by order 4 with 200 left
	if r := read(1); r.status != "replaced" || r.replacedBy == nil || *r.replacedBy != "4" || r.remaining != "200" ||
		r.size != "300" || r.side != "sell" || r.price != "1.16" {
		t.Fatalf("order 1 %+v", r)
	}
	// Order 2: cut in place to 150, still open, reduce-only, expiring
	if r := read(2); r.status != "open" || r.remaining != "150" || r.remainingWei != dec18(15, 2).String() ||
		!r.reduceOnly || r.expires == nil || r.expires.Unix() != 1_800_000_000 {
		t.Fatalf("order 2 %+v", r)
	}
	if r := read(3); r.status != "cancelled" || r.account != "61" {
		t.Fatalf("order 3 %+v", r)
	}
	if r := read(4); r.status != "filled" || r.remaining != "0" || r.remainingWei != "0" {
		t.Fatalf("order 4 %+v", r)
	}
	open, err := repo.ListBookOrders(ctx, orders.BookOrderFilter{Books: []string{book}, SubaccountID: "60", Status: "open",
		Limit: 10})
	if err != nil {
		t.Fatal(err)
	}
	if len(open) != 1 || open[0].OrderID != "2" {
		t.Fatalf("account 60's open orders %+v, want order 2 alone", open)
	}
	var events int
	if err := pool.QueryRow(ctx, `select count(*) from book_order_events where book_address = $1`, book).Scan(&events); err != nil {
		t.Fatal(err)
	}
	if events != 9 {
		t.Fatalf("%d order events stored, want 9", events)
	}
	// The resting fills are on the series' tape as the book's fills, as a spline's are
	if trades, _ := repo.ListTrades(ctx, asset, fmt.Sprint(expiry), 0, 10); len(trades) != 2 {
		t.Fatalf("%d trades on the tape, want 2", len(trades))
	}

	// Fail closed. Each case appends one range the stored orders cannot explain: nothing of it is written (its fill
	// included), and the cursor stays where it was.
	cursor, _, _ := repo.BookIndexCursor(ctx, book)
	cases := map[string][]rawBookLog{
		"a fill of more than is left": {
			filledLog(tx(20), 1_100, 0, 1, 2, 60, dec18(2, 1), p117),
			fillLog(tx(20), 1_100, 1, 1, 57, 60, true, dec18(2, 1), p117, big.NewInt(0)),
			takeLog(tx(20), 1_100, 2, 1, 57, true, dec18(2, 1), p117, big.NewInt(0)),
		},
		"a fill at another price": {
			filledLog(tx(21), 1_100, 0, 1, 2, 60, dec18(1, 1), p116),
			fillLog(tx(21), 1_100, 1, 1, 57, 60, true, dec18(1, 1), p116, big.NewInt(0)),
			takeLog(tx(21), 1_100, 2, 1, 57, true, dec18(1, 1), p116, big.NewInt(0)),
		},
		"a fill of a closed order": {
			filledLog(tx(22), 1_100, 0, 1, 3, 61, dec18(1, 1), p117),
			fillLog(tx(22), 1_100, 1, 1, 57, 61, true, dec18(1, 1), p117, big.NewInt(0)),
			takeLog(tx(22), 1_100, 2, 1, 57, true, dec18(1, 1), p117, big.NewInt(0)),
		},
		"a fill for another account": {
			filledLog(tx(23), 1_100, 0, 1, 2, 61, dec18(1, 1), p117),
			fillLog(tx(23), 1_100, 1, 1, 57, 61, true, dec18(1, 1), p117, big.NewInt(0)),
			takeLog(tx(23), 1_100, 2, 1, 57, true, dec18(1, 1), p117, big.NewInt(0)),
		},
		"a cut in place to more":        {changedLog(tx(24), 1_100, 0, 1, 2, 2, dec18(2, 1), 1_800_000_000)},
		"a replacement never posted":    {changedLog(tx(25), 1_100, 0, 1, 2, 9, dec18(1, 1), 0)},
		"a removal of a closed order":   {removedLog(tx(26), 1_100, 0, 1, 4, 60, 0)},
		"an order id posted twice":      {postedLog(tx(27), 1_100, 0, 1, 2, 60, false, p117, dec18(1, 1), 0, false)},
		"a change of an order unposted": {changedLog(tx(28), 1_100, 0, 1, 99, 99, dec18(1, 1), 0)},
	}
	base := chain.logs
	for name, logs := range cases {
		chain.mu.Lock()
		chain.head = 1_200
		chain.logs = append(append([]rawBookLog{}, base...), logs...)
		chain.mu.Unlock()
		err := b.tick(ctx)
		if err == nil {
			t.Fatalf("%s: applied", name)
		}
		if !errors.Is(err, orders.ErrBookOrderState) {
			t.Fatalf("%s: failed for another reason: %v", name, err)
		}
		if got, _, _ := repo.BookIndexCursor(ctx, book); got != cursor {
			t.Fatalf("%s: cursor moved %d -> %d", name, cursor, got)
		}
		if trades, _ := repo.ListTrades(ctx, asset, fmt.Sprint(expiry), 0, 10); len(trades) != 2 {
			t.Fatalf("%s: %d trades on the tape, the failed range's fill was written", name, len(trades))
		}
		if r := read(2); r.status != "open" || r.remaining != "150" {
			t.Fatalf("%s: order 2 became %+v", name, r)
		}
	}
	// A resting fill that disagrees with the take's Fill for its account: the order event alone is valid (0.05 of
	// order 2's 0.15), so only the cross-check in decode stands between it and the tape.
	chain.mu.Lock()
	chain.logs = append(append([]rawBookLog{}, base...),
		filledLog(tx(29), 1_100, 0, 1, 2, 60, dec18(5, 2), p117),
		fillLog(tx(29), 1_100, 1, 1, 57, 60, true, dec18(1, 1), p117, big.NewInt(0)),
		takeLog(tx(29), 1_100, 2, 1, 57, true, dec18(1, 1), p117, big.NewInt(0)))
	chain.mu.Unlock()
	if err := b.tick(ctx); err == nil || !strings.Contains(err.Error(), "resting orders filled") {
		t.Fatalf("a resting fill that disagrees with its Fill: %v", err)
	}
	if got, _, _ := repo.BookIndexCursor(ctx, book); got != cursor {
		t.Fatalf("cursor moved %d -> %d", cursor, got)
	}

	// The same range, consistent, applies
	chain.mu.Lock()
	chain.logs = append(append([]rawBookLog{}, base...),
		filledLog(tx(30), 1_100, 0, 1, 2, 60, dec18(15, 2), p117),
		fillLog(tx(30), 1_100, 1, 1, 57, 60, true, dec18(15, 2), p117, big.NewInt(0)),
		takeLog(tx(30), 1_100, 2, 1, 57, true, dec18(15, 2), p117, big.NewInt(0)))
	chain.mu.Unlock()
	if err := b.tick(ctx); err != nil {
		t.Fatal(err)
	}
	if r := read(2); r.status != "filled" {
		t.Fatalf("order 2 %+v", r)
	}
}

// What OnchainBook v3 itself emitted (captured 2026-11-30 from risk-core's OnchainBookFifo setup, account 6 resting,
// account 5 taking): two asks posted (300 at 1.10009; 200 at 1.100095 with an expiry), a take of 100 from the first,
// the second cut in place to 150, the first grown to 400 (posted as order 3, then OrderChanged), the second
// cancelled. "LOG <step> <topics...> | <data>"; each step is its own transaction and block.
var bookV3CapturedLogs = []string{
	"LOG 1 0x5588a111e7e4b2db7b887b4e5fabda3f7b754a352c026239585b44ab360e55f3 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000006 | 0x00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000f444e06c6f5a0000000000000000000000000000000000000000000000000000429d069189e000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000",
	"LOG 1 0x5588a111e7e4b2db7b887b4e5fabda3f7b754a352c026239585b44ab360e55f3 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000002 0x0000000000000000000000000000000000000000000000000000000000000006 | 0x00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000f445292ee2ef00000000000000000000000000000000000000000000000000002c68af0bb140000000000000000000000000000000000000000000000000000000000006afa4dc00000000000000000000000000000000000000000000000000000000000000000",
	"LOG 2 0x565ce1b7a83aa59eb4ee53bce92a47b6723e6a299e8ff742cc378600acf0dc27 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000006 | 0x000000000000000000000000000000000000000000000000016345785d8a00000000000000000000000000000000000000000000000000000f444e06c6f5a000",
	"LOG 2 0x8fc4d8f9db92eeeee5422077188e98e26b904620540784ef16dbe279d0b5ef94 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000005 0x0000000000000000000000000000000000000000000000000000000000000006 | 0x0000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000016345785d8a00000000000000000000000000000000000000000000000000000f444e06c6f5a00000000000000000000000000000000000000000000000000000c36a4d238c4800",
	"LOG 2 0xf32b723fce7697fe2cd9b5c43451ac97e39dafb0614d2574ad9a3c2c62ea7f01 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000005 | 0x0000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000016345785d8a00000000000000000000000000000000000000000000000000000f444e06c6f5a00000000000000000000000000000000000000000000000000000c36a4d238c4800",
	"LOG 3 0x1a64ba1b6b385c43f4444f52ae9a40055896d6caee52a378a70fca6b830f8e88 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000002 | 0x00000000000000000000000000000000000000000000000000000000000000020000000000000000000000000000000000000000000000000214e8348c4f0000000000000000000000000000000000000000000000000000000000006afa4dc0",
	"LOG 4 0x5588a111e7e4b2db7b887b4e5fabda3f7b754a352c026239585b44ab360e55f3 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000003 0x0000000000000000000000000000000000000000000000000000000000000006 | 0x00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000f444e06c6f5a000000000000000000000000000000000000000000000000000058d15e17628000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000",
	"LOG 4 0x1a64ba1b6b385c43f4444f52ae9a40055896d6caee52a378a70fca6b830f8e88 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000001 | 0x0000000000000000000000000000000000000000000000000000000000000003000000000000000000000000000000000000000000000000058d15e1762800000000000000000000000000000000000000000000000000000000000000000000",
	"LOG 5 0x714df9aa2f78a318e91996529027a2c12c1e5f2b2c6bc93432a38252f853fa33 0x0000000000000000000000000000000000000000000000000000000000000001 0x0000000000000000000000000000000000000000000000000000000000000002 0x0000000000000000000000000000000000000000000000000000000000000006 | 0x0000000000000000000000000000000000000000000000000000000000000000",
}

func capturedBookV3Logs(t *testing.T, txBase int64) []rawBookLog {
	t.Helper()
	var out []rawBookLog
	index := map[string]uint64{}
	for _, line := range bookV3CapturedLogs {
		head, data, ok := strings.Cut(line, " | ")
		if !ok {
			t.Fatalf("captured line %q", line)
		}
		fields := strings.Fields(head)
		step := fields[1]
		n, _ := new(big.Int).SetString(step, 10)
		tx := fmt.Sprintf("0x%064x", txBase+n.Int64())
		out = append(out, rawBookLog{
			Topics: fields[2:], Data: data, TransactionHash: tx,
			BlockNumber: fmt.Sprintf("0x%x", 600+n.Int64()), LogIndex: fmt.Sprintf("0x%x", index[step]),
		})
		index[step]++
	}
	return out
}

// The contract's own events, through the indexer into the test database: the state they describe, exactly.
func TestBookIndexerReadsTheContractsOwnOrderEvents(t *testing.T) {
	databaseURL := os.Getenv("MARKETS_SERVICE_TEST_DATABASE_URL")
	if databaseURL == "" {
		t.Skip("MARKETS_SERVICE_TEST_DATABASE_URL is not set")
	}
	pool, err := pgxpool.New(context.Background(), databaseURL)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)
	ctx := context.Background()
	repo := orders.NewRepository(pool)

	nonce := time.Now().UnixNano()
	asset := fmt.Sprintf("0x%040x", nonce)
	book := fmt.Sprintf("0x%040x", nonce+1)
	const expiry = 1796050800
	t.Cleanup(func() {
		_, _ = pool.Exec(ctx, "delete from trade_fills where asset_address = $1", asset)
		_, _ = pool.Exec(ctx, "delete from market_events where market_key = $1", asset+":"+fmt.Sprint(expiry))
		for _, q := range []string{"book_takes", "book_orders", "book_order_events", "book_index_cursor"} {
			_, _ = pool.Exec(ctx, "delete from "+q+" where book_address = $1", book)
		}
	})
	chain := &bookChain{head: 1_000, markets: map[int64][2]string{1: {asset, fmt.Sprint(expiry)}}, calls: map[string]int{}}
	chain.logs = capturedBookV3Logs(t, nonce)
	rpc := chain.serve(t)
	defer rpc.Close()
	fee := 5
	cfg := config.Config{
		ChainRPCURL: rpc.URL,
		FutureSeries: []config.FutureSeries{{AssetAddress: asset, Expiry: expiry, ManagerAddress: "0x00000000000000000000000000000000000000e9",
			Kind: config.FutureKindLinear, BaseAsset: "EURC", ContractSize: "1000", TakerFeeBps: &fee}},
	}
	b := newBookIndexer(cfg, config.OnchainBookSource{Address: book, StartBlock: 500}, repo, instruments.DefaultRegistry(cfg))
	if err := b.tick(ctx); err != nil {
		t.Fatal(err)
	}
	want := map[int64]string{
		1: "6 sell 1.10009 300 200 replaced 3",
		2: "6 sell 1.100095 200 150 cancelled -",
		3: "6 sell 1.10009 400 400 open -",
	}
	for id, w := range want {
		var account, side, price, size, remaining, status, replaced string
		if err := pool.QueryRow(ctx, `select subaccount_id::text, side, price, size, remaining, status,
coalesce(replaced_by::text, '-') from book_orders where book_address = $1 and market_id = 1 and order_id = $2`, book, id).
			Scan(&account, &side, &price, &size, &remaining, &status, &replaced); err != nil {
			t.Fatalf("order %d: %v", id, err)
		}
		if got := strings.Join([]string{account, side, price, size, remaining, status, replaced}, " "); got != w {
			t.Fatalf("order %d: %s, want %s", id, got, w)
		}
	}
	var expires time.Time
	if err := pool.QueryRow(ctx, `select expires_at from book_orders where book_address = $1 and order_id = 2`, book).
		Scan(&expires); err != nil || expires.Unix() != 1794788800 {
		t.Fatalf("order 2 expires %v (%v), want the posted expiry 1794788800", expires, err)
	}
	trades, err := repo.ListTrades(ctx, asset, fmt.Sprint(expiry), 0, 10)
	if err != nil || len(trades) != 1 || trades[0].Size != "100" || trades[0].Price != "1.10009" {
		t.Fatalf("tape %+v (%v), want the one resting fill of 100 at 1.10009", trades, err)
	}
}
