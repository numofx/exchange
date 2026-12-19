package api

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"strings"
	"testing"
	"time"

	"github.com/numofx/matching-backend/internal/instruments"
)

// From `cast calldata "quote((uint256,uint256,bool,uint256,uint256,uint256,uint256,uint64,uint16,uint8,bytes))"`
// with the values encodeBookQuote sends: market 1, no account, deadline 1800000000, 255 levels, fee bound 2^255-1;
// a buy of one lot with limit 2^255-1, and a sell of one contract with limit 0.
const (
	castQuoteBuyLot       = "0x24bea503000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000038d7ea4c680007fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff00000000000000000000000000000000000000000000000000000000000000007fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff000000000000000000000000000000000000000000000000000000006b49d20000000000000000000000000000000000000000000000000000000000000000ff000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001600000000000000000000000000000000000000000000000000000000000000000"
	castQuoteSellContract = "0x24bea50300000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000de0b6b3a7640000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000007fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff000000000000000000000000000000000000000000000000000000006b49d20000000000000000000000000000000000000000000000000000000000000000ff000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001600000000000000000000000000000000000000000000000000000000000000000"
)

func TestTheQuoteEncodingIsCasts(t *testing.T) {
	if got := encodeBookQuote(1, true, big.NewInt(1e15), 1_800_000_000); got != castQuoteBuyLot {
		t.Fatalf("buy encoding\n got %s\nwant %s", got, castQuoteBuyLot)
	}
	if got := encodeBookQuote(1, false, big.NewInt(1e18), 1_800_000_000); got != castQuoteSellContract {
		t.Fatalf("sell encoding\n got %s\nwant %s", got, castQuoteSellContract)
	}
}

// fakeBookChain answers nextMarketId and markets(id) per book from `series` (book -> its markets' {future, subId}, in
// id order; every market enabled unless `disabled[book][id]`; lotSize 1e15 unless `lots[book][id]`), and quote() with a flat fill, recording the market id
// each quote asked for.
type fakeBookChain struct {
	series       map[string][][2]string
	disabled     map[string]map[int64]bool
	lots         map[string]map[int64]*big.Int
	calls        int
	quoteMarkets []uint64
	quoteBooks   []string
}

func (f *fakeBookChain) ethCall(_ context.Context, book string, data string) (string, error) {
	f.calls++
	markets := f.series[book]
	switch {
	case strings.HasPrefix(data, "0x"+selectorBookNextMarketID):
		return "0x" + fmt.Sprintf("%064x", len(markets)+1), nil
	case strings.HasPrefix(data, "0x"+selectorBookMarkets):
		id, _ := new(big.Int).SetString(data[2+8:], 16)
		s := markets[id.Int64()-1]
		subID, _ := new(big.Int).SetString(s[1], 10)
		enabled := 1
		if f.disabled[book][id.Int64()] {
			enabled = 0
		}
		lot := big.NewInt(1e15)
		if l, ok := f.lots[book][id.Int64()]; ok {
			lot = l
		}
		return "0x" + strings.Repeat("0", 24) + strings.TrimPrefix(s[0], "0x") + strings.Repeat("0", 64) +
			fmt.Sprintf("%064x", subID) + strings.Repeat("0", 64*4) + fmt.Sprintf("%064x", lot) + strings.Repeat("0", 64*4) +
			fmt.Sprintf("%064x", enabled), nil
	}
	// quote: fill the asked amount at 0.000688 with a 1.03 fee
	market, _ := new(big.Int).SetString(data[2+8+64:2+8+64*2], 16)
	f.quoteMarkets = append(f.quoteMarkets, market.Uint64())
	f.quoteBooks = append(f.quoteBooks, book)
	amount, _ := new(big.Int).SetString(data[2+8+64*4:2+8+64*5], 16)
	return "0x" + fmt.Sprintf("%064x", amount) + fmt.Sprintf("%064x", big.NewInt(688_000_000_000_000)) +
		fmt.Sprintf("%064x", big.NewInt(1_030_000_000_000_000_000)) + fmt.Sprintf("%064x", 1), nil
}

const (
	eurcFuture  = "0xc350243c1d07ff598770ece12323799d2efbb227"
	cngnFuture  = "0xcacee66ad41fd1472a47d7d5fe372ffbfac9aa75"
	eurc30Nov26 = "1796050800"
	eurc31Dec26 = "1798729200"
)

func TestDepthFindsTheSeriesBookAndQuotesTheLadder(t *testing.T) {
	chain := &fakeBookChain{series: map[string][][2]string{
		testEurcBook: {{eurcFuture, eurc30Nov26}},
		testCngnBook: {{cngnFuture, "1796047200"}},
	}}
	svc := newBookDepthService(chain, []string{testEurcBook, testCngnBook})
	svc.now = func() time.Time { return time.Unix(1_795_100_000, 0) }
	market := instruments.Metadata{Symbol: "cNGN-30NOV26", AssetAddress: "0xcacee66ad41fd1472a47d7d5fe372ffbfac9aa75", SubID: "1796047200"}
	depth, err := svc.depth(context.Background(), market)
	if err != nil {
		t.Fatal(err)
	}
	if depth.Book != testCngnBook || depth.MarketID != 1 || len(depth.Bids) != 8 || len(depth.Asks) != 8 {
		t.Fatalf("%+v", depth)
	}
	if depth.Asks[0].Contracts != "0.001" || depth.Bids[0].Contracts != "0.001" {
		t.Fatalf("first rung is not the lot: %+v", depth.Asks[0])
	}
	if depth.Asks[4].Contracts != "1" || depth.Asks[4].Filled != "1" || depth.Asks[4].AvgPrice != "0.000688" || depth.Asks[4].Fee != "1.03" {
		t.Fatalf("one contract: %+v", depth.Asks[4])
	}
	calls := chain.calls
	if _, err := svc.depth(context.Background(), market); err != nil || chain.calls != calls {
		t.Fatalf("a second read inside the cache window made %d calls", chain.calls-calls)
	}
	if _, err := svc.depth(context.Background(), instruments.Metadata{Symbol: "X", AssetAddress: "0x01", SubID: "1"}); err != errNoBookForSeries {
		t.Fatalf("a series no book trades: %v", err)
	}
}

// The next series is market 2 on the same book, added after the service started: a miss re-reads nextMarketId, finds
// it, and quotes it as market 2.
func TestDepthFindsAMarketAddedLater(t *testing.T) {
	chain := &fakeBookChain{series: map[string][][2]string{testEurcBook: {{eurcFuture, eurc30Nov26}}}}
	svc := newBookDepthService(chain, []string{testEurcBook})
	svc.now = func() time.Time { return time.Unix(1_795_100_000, 0) }
	next := instruments.Metadata{Symbol: "EURC-31DEC26", AssetAddress: eurcFuture, SubID: eurc31Dec26}
	if _, err := svc.depth(context.Background(), next); err != errNoBookForSeries {
		t.Fatalf("before market 2 exists: %v", err)
	}
	chain.series[testEurcBook] = append(chain.series[testEurcBook], [2]string{eurcFuture, eurc31Dec26})
	chain.quoteMarkets = nil
	depth, err := svc.depth(context.Background(), next)
	if err != nil {
		t.Fatal(err)
	}
	if depth.MarketID != 2 || depth.Book != testEurcBook {
		t.Fatalf("found %s market %d", depth.Book, depth.MarketID)
	}
	for _, m := range chain.quoteMarkets {
		if m != 2 {
			t.Fatalf("quoted market %d for the market-2 series", m)
		}
	}
}

const testV3Book = "0x00000000000000000000000000000000000000b3"

// A series on two books while it moves (v2's market 2, v3's market 1): only the enabled one serves it. When the vault
// disables the old market and the new one is enabled, the next read (past the cache window) follows, with no restart.
func TestDepthFollowsTheEnabledMarketAcrossBooks(t *testing.T) {
	chain := &fakeBookChain{
		series: map[string][][2]string{
			testEurcBook: {{eurcFuture, eurc30Nov26}, {eurcFuture, eurc31Dec26}},
			testV3Book:   {{eurcFuture, eurc31Dec26}},
		},
		disabled: map[string]map[int64]bool{testV3Book: {1: true}},
	}
	svc := newBookDepthService(chain, []string{testEurcBook, testV3Book})
	now := time.Unix(1_795_100_000, 0)
	svc.now = func() time.Time { return now }
	series := instruments.Metadata{Symbol: "EURC-31DEC26", AssetAddress: eurcFuture, SubID: eurc31Dec26}

	depth, err := svc.depth(context.Background(), series)
	if err != nil || depth.Book != testEurcBook || depth.MarketID != 2 {
		t.Fatalf("before the move: %s market %d, %v", depth.Book, depth.MarketID, err)
	}

	// v3 enabled, v2's market 2 disabled
	chain.disabled = map[string]map[int64]bool{testEurcBook: {2: true}}
	now = now.Add(bookDepthCacheTTL + time.Second)
	chain.quoteBooks = nil
	depth, err = svc.depth(context.Background(), series)
	if err != nil || depth.Book != testV3Book || depth.MarketID != 1 {
		t.Fatalf("after the move: %s market %d, %v", depth.Book, depth.MarketID, err)
	}
	for _, b := range chain.quoteBooks {
		if b != testV3Book {
			t.Fatalf("quoted %s after the move", b)
		}
	}

	// neither enabled: no book serves it
	chain.disabled = map[string]map[int64]bool{testEurcBook: {2: true}, testV3Book: {1: true}}
	now = now.Add(bookDepthCacheTTL + time.Second)
	if _, err := svc.depth(context.Background(), series); err != errNoBookForSeries {
		t.Fatalf("both disabled: %v", err)
	}
}

// Both enabled: refused, never one picked by map order.
func TestDepthRefusesASeriesOpenOnTwoBooks(t *testing.T) {
	chain := &fakeBookChain{series: map[string][][2]string{
		testEurcBook: {{eurcFuture, eurc31Dec26}},
		testV3Book:   {{eurcFuture, eurc31Dec26}},
	}}
	svc := newBookDepthService(chain, []string{testEurcBook, testV3Book})
	svc.now = func() time.Time { return time.Unix(1_795_100_000, 0) }
	_, err := svc.depth(context.Background(), instruments.Metadata{Symbol: "EURC-31DEC26", AssetAddress: eurcFuture, SubID: eurc31Dec26})
	if !errors.Is(err, errSeriesOnTwoBooks) {
		t.Fatalf("two enabled markets: %v", err)
	}
}

// Each market's ladder starts at its own lot and keeps only larger sizes that are whole lots: the lot rung is the
// best price, and a rung that fills short means the curve ran out, not that the book rounded the size down.
func TestTheLadderStartsAtTheMarketsLot(t *testing.T) {
	for _, c := range []struct {
		lot  int64
		want string
	}{
		{1e15, "0.001 0.1 0.25 0.5 1 2 5 10"}, // cNGN, EURC
		{1e16, "0.01 0.1 0.25 0.5 1 2 5 10"},  // MXNB-31MAR27, market 5
		{1e17, "0.1 0.5 1 2 5 10"},            // MXNB-31DEC26: 0.25 is not whole lots
		{3e17, "0.3"},                         // no size above is a multiple: the lot alone
	} {
		var got []string
		for _, amount := range bookDepthLadder(big.NewInt(c.lot)) {
			got = append(got, bookWeiToDecimal(amount))
		}
		if strings.Join(got, " ") != c.want {
			t.Fatalf("lot %d: %v, want %s", c.lot, got, c.want)
		}
	}
}

// The depth of a market with a 10 MXNB lot (1e16) quotes 0.01 contract first, read from markets(id)'s lotSize.
func TestDepthQuotesTheMarketsOwnLotFirst(t *testing.T) {
	chain := &fakeBookChain{
		series: map[string][][2]string{testEurcBook: {{eurcFuture, eurc31Dec26}}},
		lots:   map[string]map[int64]*big.Int{testEurcBook: {1: big.NewInt(1e16)}},
	}
	svc := newBookDepthService(chain, []string{testEurcBook})
	svc.now = func() time.Time { return time.Unix(1_795_100_000, 0) }
	depth, err := svc.depth(context.Background(), instruments.Metadata{Symbol: "EURC-31DEC26", AssetAddress: eurcFuture, SubID: eurc31Dec26})
	if err != nil {
		t.Fatal(err)
	}
	if len(depth.Asks) != 8 || depth.Asks[0].Contracts != "0.01" || depth.Asks[0].Filled != "0.01" || depth.Bids[0].Contracts != "0.01" {
		t.Fatalf("%+v", depth.Asks)
	}
}
