package propamm

import (
	"context"
	"encoding/hex"
	"math/big"
	"os"
	"strings"
	"testing"
	"time"
)

// The vault is compiled in neither contract tree, so selectorcheck cannot see it: these are pinned to `cast sig` and
// `cast keccak` of the same signatures, and the topic to the one recorded when the vault was set up (0xba411c59…).
func TestDerivedSelectors(t *testing.T) {
	for got, want := range map[string]string{
		selQuoteBatch: "468f9321", // cast sig "quoteBatch(address,address,uint256[],address)"
		selBalanceOf:  "70a08231", // cast sig "balanceOf(address)"
		selDecimals:   "313ce567", // cast sig "decimals()"
		topicSwap:     "0xba411c599b446f1c30f201a277dc54e610ea484e2c270569168abecce938c2d9",
	} {
		if got != want {
			t.Errorf("derived %s, want %s", got, want)
		}
	}
}

func rat(s string) *big.Rat { r, _ := new(big.Rat).SetString(s); return r }

func TestLevelsAreMarginalAndStopAtAnUnfillableRung(t *testing.T) {
	baseUnit, quoteUnit := pow10(6), pow10(6)
	// Asks: spend 10 and 100 USDC, receive 15,000 and 149,000 cNGN; the third rung cannot fill.
	spend := []*big.Int{big.NewInt(10_000_000), big.NewInt(100_000_000), big.NewInt(500_000_000)}
	received := []*big.Int{big.NewInt(15_000_000_000), big.NewInt(149_000_000_000), big.NewInt(0)}
	asks := levels(received, spend, baseUnit, quoteUnit, true)
	if len(asks) != 2 {
		t.Fatalf("asks = %d levels, want 2", len(asks))
	}
	if asks[0].Price.Cmp(rat("10/15000")) != 0 || asks[0].Size.Cmp(rat("15000")) != 0 {
		t.Errorf("first ask %s x %s", asks[0].Price.FloatString(10), asks[0].Size.FloatString(2))
	}
	// The second slice is 90 USDC for 134,000 cNGN.
	if asks[1].Price.Cmp(rat("90/134000")) != 0 || asks[1].Size.Cmp(rat("134000")) != 0 {
		t.Errorf("second ask %s x %s", asks[1].Price.FloatString(10), asks[1].Size.FloatString(2))
	}
}

func TestLevelsNeverImproveDownTheBook(t *testing.T) {
	baseUnit, quoteUnit := pow10(6), pow10(6)
	// Bids: sell 15,000 then 150,000 cNGN; the second slice would pay more per cNGN than the first.
	sell := []*big.Int{big.NewInt(15_000_000_000), big.NewInt(150_000_000_000)}
	paid := []*big.Int{big.NewInt(9_000_000), big.NewInt(100_000_000)}
	bids := levels(sell, paid, baseUnit, quoteUnit, false)
	if len(bids) != 2 || bids[1].Price.Cmp(bids[0].Price) != 0 {
		t.Fatalf("second bid %v, want clamped to the first %v", bids[1].Price, bids[0].Price)
	}
}

func word(n int64) string { return uintWord(big.NewInt(n)) }

func TestDecodeSwapOrientsToTheBase(t *testing.T) {
	v := New(Config{})
	v.blockTimes[100] = time.Unix(1_700_000_000, 0).UTC()
	// A taker sold 601,984 cNGN for 400.42 USDC: baseIn true.
	data := "0x" + word(1) + word(601_984_000_000) + word(400_420_000) + word(1) + word(0) + word(0)
	tr, err := v.decodeSwap(context.Background(), rpcLog{Data: data, BlockNumber: "0x64", LogIndex: "0x3", TxHash: "0xab"}, 6, 6)
	if err != nil || tr == nil {
		t.Fatalf("decode: %v", err)
	}
	if tr.Buy || tr.Base.Cmp(rat("601984")) != 0 || tr.Quote.Cmp(rat("400.42")) != 0 || tr.ID != 100*100_000+3 {
		t.Fatalf("trade %+v", tr)
	}
	// A taker bought cNGN: baseIn false, amountIn is USDC.
	data = "0x" + word(0) + word(100_000_000) + word(150_000_000_000) + word(1) + word(0) + word(0)
	tr, err = v.decodeSwap(context.Background(), rpcLog{Data: data, BlockNumber: "0x64", LogIndex: "0x4"}, 6, 6)
	if err != nil || !tr.Buy || tr.Base.Cmp(rat("150000")) != 0 || tr.Price.Cmp(rat("100/150000")) != 0 {
		t.Fatalf("buy %+v, %v", tr, err)
	}
}

func TestDecodeUintArray(t *testing.T) {
	// (uint256[] amountsOut, uint256[] fees) with amountsOut = [7, 9] and fees = [1, 1].
	enc := word(64) + word(160) + word(2) + word(7) + word(9) + word(2) + word(1) + word(1)
	data, _ := hex.DecodeString(enc)
	got, err := decodeUintArray(data, 0)
	if err != nil || len(got) != 2 || got[0].Int64() != 7 || got[1].Int64() != 9 {
		t.Fatalf("got %v, %v", got, err)
	}
	if _, err := decodeUintArray(data[:40], 0); err == nil {
		t.Fatal("a truncated return decoded")
	}
}

func TestMatches(t *testing.T) {
	v := New(Config{BaseSymbol: "cNGN", QuoteSymbol: "USDC"})
	for _, id := range []string{"cNGN_USDC", "cngn_usdc", "cNGN-USDC", " CNGN_USDC "} {
		if !v.Matches(id) {
			t.Errorf("%q does not match", id)
		}
	}
	for _, id := range []string{"USDC_cNGN", "cNGN-31DEC26", ""} {
		if v.Matches(id) {
			t.Errorf("%q matches", id)
		}
	}
}

// TestLiveVault reads the real vault when PROPAMM_LIVE_RPC_URL is set (a public endpoint is enough).
func TestLiveVault(t *testing.T) {
	url := strings.TrimSpace(os.Getenv("PROPAMM_LIVE_RPC_URL"))
	if url == "" {
		t.Skip("PROPAMM_LIVE_RPC_URL unset")
	}
	v := New(Config{
		RPCURL: url, Vault: "0x22a87930822ca6abf1cae26b36b638ef8345c47e",
		Base: "0x46c85152bfe9f96829aa94755d9f915f9b10ef5f", Quote: "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913",
		BaseSymbol: "cNGN", QuoteSymbol: "USDC", StartBlock: 64_968_685,
	})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	book, err := v.Book(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(book.Bids) == 0 || len(book.Asks) == 0 || book.Bids[0].Price.Cmp(book.Asks[0].Price) >= 0 {
		t.Fatalf("book %d bids, %d asks", len(book.Bids), len(book.Asks))
	}
	for _, l := range book.Asks {
		t.Logf("ask %s x %s", l.Price.FloatString(10), l.Size.FloatString(2))
	}
	for _, l := range book.Bids {
		t.Logf("bid %s x %s", l.Price.FloatString(10), l.Size.FloatString(2))
	}
	if err := v.catchUp(ctx); err != nil {
		t.Fatal(err)
	}
	trades, _ := v.Trades(0, 3)
	stats, _ := v.Stats24h(time.Now())
	t.Logf("%d trades indexed; newest %d; 24h base %s quote %s", len(v.trades), len(trades), stats.BaseVolume.FloatString(2), stats.QuoteVolume.FloatString(2))
	for _, tr := range trades {
		t.Logf("trade %d buy=%v %s cNGN for %s USDC at %s, %s", tr.ID, tr.Buy, tr.Base.FloatString(2), tr.Quote.FloatString(2), tr.Price.FloatString(10), tr.Timestamp)
	}
}
