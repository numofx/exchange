// Package propamm reads a BaiBai PropVault (src/v2/PropVault.sol) that quotes one base token against one quote
// token: its price at a ladder of sizes, from quoteBatch, and its fills, from its Swap events. The integrations
// endpoints serve these as a spot pair, because spot no longer trades on the off-chain book: it trades against
// this vault, routed by aggregators.
//
// The vault is external (not compiled in either contract tree), so selectors and the event topic are derived here
// from their signatures; TestDerivedSelectors pins them to `cast sig` / `cast keccak`.
package propamm

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/big"
	"net/http"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/sha3"
)

const (
	// bookTTL bounds the RPC cost of the book: two eth_calls (one quoteBatch a side) per refresh at most.
	bookTTL = 30 * time.Second
	// pollPeriod is how often the swap index reads new blocks: an eth_blockNumber and one eth_getLogs.
	pollPeriod = 15 * time.Second
	// logChunk is the widest eth_getLogs range asked for; the custodian index reads at the same width.
	logChunk = 25_000
	// maxTrades bounds the tape kept in memory; the oldest are dropped first.
	maxTrades = 20_000
	// quoteTaker is the taker the vault prices for: none in particular (its per-taker surcharges do not apply).
	quoteTaker = "0x000000000000000000000000000000000000dead"
)

// ladderUSD is the book's sizes, in quote-token units (USDC): what a taker spends buying the base, and roughly what
// a taker sells. Sizes the vault cannot fill quote 0 and end the side.
var ladderUSD = []int64{10, 100, 500, 1_000, 2_500, 5_000, 10_000}

var (
	selQuoteBatch = selector("quoteBatch(address,address,uint256[],address)")
	selBalanceOf  = selector("balanceOf(address)")
	selDecimals   = selector("decimals()")
	topicSwap     = topic("Swap(address,address,address,bool,uint256,uint256,uint256,uint256,int128)")
)

func keccak(s string) []byte {
	h := sha3.NewLegacyKeccak256()
	h.Write([]byte(s))
	return h.Sum(nil)
}

func selector(signature string) string { return hex.EncodeToString(keccak(signature)[:4]) }
func topic(signature string) string    { return "0x" + hex.EncodeToString(keccak(signature)) }

// Config names the vault and its pair. All addresses are lower case.
type Config struct {
	RPCURL      string
	Vault       string
	Base        string
	Quote       string
	BaseSymbol  string
	QuoteSymbol string
	// StartBlock is the vault's deploy block: the swap index reads from here.
	StartBlock uint64
}

// Level is one marginal slice of the book: its price in quote per base, and its size in base.
type Level struct {
	Price *big.Rat
	Size  *big.Rat
}

// Book is the vault's price ladder, best first on each side.
type Book struct {
	Bids []Level
	Asks []Level
	At   time.Time
}

// Trade is one Swap, oriented to the base: Buy means the taker acquired the base.
type Trade struct {
	ID          int64
	Price       *big.Rat
	Base        *big.Rat
	Quote       *big.Rat
	Buy         bool
	Timestamp   time.Time
	TxHash      string
	BlockNumber uint64
}

// Stats are the last 24 hours of the tape.
type Stats struct {
	BaseVolume  *big.Rat
	QuoteVolume *big.Rat
	High, Low   *big.Rat
	Last        *big.Rat
}

// ErrNotSynced is returned while the swap index has not reached the chain head once.
var ErrNotSynced = errors.New("the vault's swap history is still being indexed")

// Vault is the reader. Run must be running for the tape; the book works without it.
type Vault struct {
	cfg  Config
	http *http.Client

	decMu         sync.Mutex
	baseDecimals  int
	quoteDecimals int

	bookMu sync.Mutex
	book   *Book

	tapeMu     sync.RWMutex
	trades     []Trade // ascending by ID
	next       uint64
	synced     bool
	blockTimes map[uint64]time.Time
}

func New(cfg Config) *Vault {
	return &Vault{
		cfg:        cfg,
		http:       &http.Client{Timeout: 15 * time.Second},
		next:       cfg.StartBlock,
		blockTimes: map[uint64]time.Time{},
	}
}

// Matches reports whether a ticker id names this pair: BASE_QUOTE or BASE-QUOTE, in any case.
func (v *Vault) Matches(tickerID string) bool {
	id := strings.ToLower(strings.TrimSpace(tickerID))
	base, quote := strings.ToLower(v.cfg.BaseSymbol), strings.ToLower(v.cfg.QuoteSymbol)
	return id == base+"_"+quote || id == base+"-"+quote
}

func (v *Vault) TickerID() string    { return v.cfg.BaseSymbol + "_" + v.cfg.QuoteSymbol }
func (v *Vault) BaseSymbol() string  { return v.cfg.BaseSymbol }
func (v *Vault) QuoteSymbol() string { return v.cfg.QuoteSymbol }

// Decimals are the base's and quote's token decimals, read once from the chain.
func (v *Vault) Decimals(ctx context.Context) (base, quote int, err error) {
	v.decMu.Lock()
	defer v.decMu.Unlock()
	if v.baseDecimals > 0 && v.quoteDecimals > 0 {
		return v.baseDecimals, v.quoteDecimals, nil
	}
	b, err := v.uintCall(ctx, v.cfg.Base, "0x"+selDecimals)
	if err != nil {
		return 0, 0, fmt.Errorf("base decimals: %w", err)
	}
	q, err := v.uintCall(ctx, v.cfg.Quote, "0x"+selDecimals)
	if err != nil {
		return 0, 0, fmt.Errorf("quote decimals: %w", err)
	}
	if !b.IsInt64() || !q.IsInt64() || b.Int64() > 36 || q.Int64() > 36 {
		return 0, 0, fmt.Errorf("implausible decimals %s/%s", b, q)
	}
	v.baseDecimals, v.quoteDecimals = int(b.Int64()), int(q.Int64())
	return v.baseDecimals, v.quoteDecimals, nil
}

// Book is the vault's ladder now, cached for bookTTL.
func (v *Vault) Book(ctx context.Context) (Book, error) {
	v.bookMu.Lock()
	defer v.bookMu.Unlock()
	if v.book != nil && time.Since(v.book.At) < bookTTL {
		return *v.book, nil
	}
	bd, qd, err := v.Decimals(ctx)
	if err != nil {
		return Book{}, err
	}
	baseUnit, quoteUnit := pow10(bd), pow10(qd)

	// Asks: a taker spends quote and receives base.
	spend := make([]*big.Int, len(ladderUSD))
	for i, usd := range ladderUSD {
		spend[i] = new(big.Int).Mul(big.NewInt(usd), quoteUnit)
	}
	received, err := v.quoteBatch(ctx, v.cfg.Quote, spend)
	if err != nil {
		return Book{}, fmt.Errorf("asks: %w", err)
	}
	asks := levels(received, spend, baseUnit, quoteUnit, true)

	// Bids: a taker sells base for quote, at the same sizes in quote terms, converted at the ask's first rate.
	rate := new(big.Rat).SetInt64(fallbackBasePerQuote)
	if len(received) > 0 && received[0].Sign() > 0 {
		rate = new(big.Rat).SetFrac(new(big.Int).Mul(received[0], quoteUnit), new(big.Int).Mul(spend[0], baseUnit))
	}
	sell := make([]*big.Int, len(ladderUSD))
	for i, usd := range ladderUSD {
		r := new(big.Rat).Mul(new(big.Rat).SetInt64(usd), rate)
		r.Mul(r, new(big.Rat).SetInt(baseUnit))
		sell[i] = new(big.Int).Quo(r.Num(), r.Denom())
	}
	paid, err := v.quoteBatch(ctx, v.cfg.Base, sell)
	if err != nil {
		return Book{}, fmt.Errorf("bids: %w", err)
	}
	bids := levels(sell, paid, baseUnit, quoteUnit, false)

	v.book = &Book{Bids: bids, Asks: asks, At: time.Now()}
	return *v.book, nil
}

// fallbackBasePerQuote converts the bid ladder's sizes when the vault quotes no ask: about cNGN per USDC.
const fallbackBasePerQuote = 1_500

// levels turns cumulative (base, quote) amounts at each rung into marginal levels. An unfillable rung (0), or one
// that adds nothing, ends the side.
func levels(baseAmounts, quoteAmounts []*big.Int, baseUnit, quoteUnit *big.Int, ask bool) []Level {
	out := []Level{}
	prevBase, prevQuote := new(big.Int), new(big.Int)
	for i := range baseAmounts {
		if i >= len(quoteAmounts) || baseAmounts[i].Sign() <= 0 || quoteAmounts[i].Sign() <= 0 {
			break
		}
		dBase := new(big.Int).Sub(baseAmounts[i], prevBase)
		dQuote := new(big.Int).Sub(quoteAmounts[i], prevQuote)
		if dBase.Sign() <= 0 || dQuote.Sign() <= 0 {
			break
		}
		price := new(big.Rat).SetFrac(new(big.Int).Mul(dQuote, baseUnit), new(big.Int).Mul(dBase, quoteUnit))
		size := new(big.Rat).SetFrac(dBase, baseUnit)
		// A ladder is marginal, so a later slice can only be worse; one that is better is a quoting artefact.
		if n := len(out); n > 0 && ((ask && price.Cmp(out[n-1].Price) < 0) || (!ask && price.Cmp(out[n-1].Price) > 0)) {
			price = new(big.Rat).Set(out[n-1].Price)
		}
		out = append(out, Level{Price: price, Size: size})
		prevBase, prevQuote = baseAmounts[i], quoteAmounts[i]
	}
	return out
}

// Run indexes the vault's swaps until ctx ends: from the deploy block to the head, then every pollPeriod.
func (v *Vault) Run(ctx context.Context) {
	slog.Info("propamm_index_started", "vault", v.cfg.Vault, "base", v.cfg.Base, "start_block", v.cfg.StartBlock)
	for {
		if err := v.catchUp(ctx); err != nil && !errors.Is(err, context.Canceled) {
			slog.Warn("propamm_index_failed", "vault", v.cfg.Vault, "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(pollPeriod):
		}
	}
}

func (v *Vault) catchUp(ctx context.Context) error {
	bd, qd, err := v.Decimals(ctx)
	if err != nil {
		return err
	}
	head, err := v.blockNumber(ctx)
	if err != nil {
		return err
	}
	for {
		v.tapeMu.RLock()
		from, synced := v.next, v.synced
		v.tapeMu.RUnlock()
		if from > head {
			if !synced {
				v.tapeMu.Lock()
				v.synced = true
				n := len(v.trades)
				v.tapeMu.Unlock()
				slog.Info("propamm_index_synced", "vault", v.cfg.Vault, "head", head, "trades", n)
			}
			return nil
		}
		to := min(from+logChunk-1, head)
		logs, err := v.swapLogs(ctx, from, to)
		if err != nil {
			return fmt.Errorf("logs %d..%d: %w", from, to, err)
		}
		fresh := make([]Trade, 0, len(logs))
		for _, l := range logs {
			t, err := v.decodeSwap(ctx, l, bd, qd)
			if err != nil {
				return fmt.Errorf("swap %s: %w", l.TxHash, err)
			}
			if t != nil {
				fresh = append(fresh, *t)
			}
		}
		v.tapeMu.Lock()
		v.trades = append(v.trades, fresh...)
		sort.Slice(v.trades, func(i, j int) bool { return v.trades[i].ID < v.trades[j].ID })
		if len(v.trades) > maxTrades {
			v.trades = slices.Clone(v.trades[len(v.trades)-maxTrades:])
		}
		v.next = to + 1
		v.tapeMu.Unlock()
	}
}

type rpcLog struct {
	Topics      []string `json:"topics"`
	Data        string   `json:"data"`
	BlockNumber string   `json:"blockNumber"`
	LogIndex    string   `json:"logIndex"`
	TxHash      string   `json:"transactionHash"`
	Removed     bool     `json:"removed"`
}

func (v *Vault) swapLogs(ctx context.Context, from, to uint64) ([]rpcLog, error) {
	raw, err := v.call(ctx, "eth_getLogs", []any{map[string]any{
		"address":   v.cfg.Vault,
		"fromBlock": fmt.Sprintf("0x%x", from),
		"toBlock":   fmt.Sprintf("0x%x", to),
		"topics":    []any{topicSwap, "0x" + strings.Repeat("0", 24) + strings.TrimPrefix(v.cfg.Base, "0x")},
	}})
	if err != nil {
		return nil, err
	}
	var logs []rpcLog
	if err := json.Unmarshal(raw, &logs); err != nil {
		return nil, fmt.Errorf("decode logs: %w", err)
	}
	return logs, nil
}

// decodeSwap reads Swap(base, taker, to, baseIn, amountIn, amountOut, fee, protocolFee, cumAtoms): the data words
// are baseIn, amountIn, amountOut, fee, protocolFee, cumAtoms. amountIn and amountOut are what moved.
func (v *Vault) decodeSwap(ctx context.Context, l rpcLog, baseDecimals, quoteDecimals int) (*Trade, error) {
	if l.Removed {
		return nil, nil
	}
	data, err := hex.DecodeString(strings.TrimPrefix(l.Data, "0x"))
	if err != nil || len(data) < 6*32 {
		return nil, fmt.Errorf("data is %d bytes, want 192", len(data))
	}
	word := func(i int) *big.Int { return new(big.Int).SetBytes(data[i*32 : (i+1)*32]) }
	baseIn := word(0).Sign() != 0
	amountIn, amountOut := word(1), word(2)
	if amountIn.Sign() <= 0 || amountOut.Sign() <= 0 {
		return nil, nil
	}
	block, err := parseHexUint(l.BlockNumber)
	if err != nil {
		return nil, err
	}
	index, err := parseHexUint(l.LogIndex)
	if err != nil {
		return nil, err
	}
	at, err := v.blockTime(ctx, block)
	if err != nil {
		return nil, err
	}
	baseRaw, quoteRaw := amountOut, amountIn
	if baseIn {
		baseRaw, quoteRaw = amountIn, amountOut
	}
	base := new(big.Rat).SetFrac(baseRaw, pow10(baseDecimals))
	quote := new(big.Rat).SetFrac(quoteRaw, pow10(quoteDecimals))
	return &Trade{
		// Unique and increasing: a block holds far fewer than 100,000 logs.
		ID:          int64(block)*100_000 + int64(index),
		Price:       new(big.Rat).Quo(quote, base),
		Base:        base,
		Quote:       quote,
		Buy:         !baseIn,
		Timestamp:   at,
		TxHash:      l.TxHash,
		BlockNumber: block,
	}, nil
}

func (v *Vault) blockTime(ctx context.Context, block uint64) (time.Time, error) {
	v.tapeMu.RLock()
	at, ok := v.blockTimes[block]
	v.tapeMu.RUnlock()
	if ok {
		return at, nil
	}
	raw, err := v.call(ctx, "eth_getBlockByNumber", []any{fmt.Sprintf("0x%x", block), false})
	if err != nil {
		return time.Time{}, err
	}
	var header struct {
		Timestamp string `json:"timestamp"`
	}
	if err := json.Unmarshal(raw, &header); err != nil {
		return time.Time{}, err
	}
	seconds, err := parseHexUint(header.Timestamp)
	if err != nil {
		return time.Time{}, err
	}
	at = time.Unix(int64(seconds), 0).UTC()
	v.tapeMu.Lock()
	v.blockTimes[block] = at
	v.tapeMu.Unlock()
	return at, nil
}

// Trades are the newest fills first: those with ID below before (0: from the newest), at most limit.
func (v *Vault) Trades(before int64, limit int) ([]Trade, error) {
	v.tapeMu.RLock()
	defer v.tapeMu.RUnlock()
	if !v.synced {
		return nil, ErrNotSynced
	}
	out := []Trade{}
	for i := len(v.trades) - 1; i >= 0 && len(out) < limit; i-- {
		if before > 0 && v.trades[i].ID >= before {
			continue
		}
		out = append(out, v.trades[i])
	}
	return out, nil
}

// Stats24h sums the fills since now-24h; Last is the latest fill ever.
func (v *Vault) Stats24h(now time.Time) (Stats, error) {
	v.tapeMu.RLock()
	defer v.tapeMu.RUnlock()
	if !v.synced {
		return Stats{}, ErrNotSynced
	}
	stats := Stats{BaseVolume: new(big.Rat), QuoteVolume: new(big.Rat)}
	if n := len(v.trades); n > 0 {
		stats.Last = v.trades[n-1].Price
	}
	since := now.Add(-24 * time.Hour)
	for i := len(v.trades) - 1; i >= 0 && !v.trades[i].Timestamp.Before(since); i-- {
		t := v.trades[i]
		stats.BaseVolume.Add(stats.BaseVolume, t.Base)
		stats.QuoteVolume.Add(stats.QuoteVolume, t.Quote)
		if stats.High == nil || t.Price.Cmp(stats.High) > 0 {
			stats.High = t.Price
		}
		if stats.Low == nil || t.Price.Cmp(stats.Low) < 0 {
			stats.Low = t.Price
		}
	}
	return stats, nil
}

// quoteBatch is the vault's amountsOut for each amount in of tokenIn; a size it cannot fill is 0.
func (v *Vault) quoteBatch(ctx context.Context, tokenIn string, amounts []*big.Int) ([]*big.Int, error) {
	var b strings.Builder
	b.WriteString("0x" + selQuoteBatch)
	b.WriteString(addressWord(v.cfg.Base))
	b.WriteString(addressWord(tokenIn))
	b.WriteString(uintWord(big.NewInt(4 * 32))) // offset of amountsIn: after the four head words
	b.WriteString(addressWord(quoteTaker))
	b.WriteString(uintWord(big.NewInt(int64(len(amounts)))))
	for _, a := range amounts {
		b.WriteString(uintWord(a))
	}
	out, err := v.ethCall(ctx, v.cfg.Vault, b.String())
	if err != nil {
		return nil, err
	}
	amountsOut, err := decodeUintArray(out, 0)
	if err != nil {
		return nil, fmt.Errorf("decode amountsOut: %w", err)
	}
	if len(amountsOut) != len(amounts) {
		return nil, fmt.Errorf("quoteBatch returned %d amounts for %d", len(amountsOut), len(amounts))
	}
	return amountsOut, nil
}

// decodeUintArray reads the uint256[] whose offset is in head word `slot` of an ABI-encoded return.
func decodeUintArray(data []byte, slot int) ([]*big.Int, error) {
	if len(data) < (slot+1)*32 {
		return nil, errors.New("short return")
	}
	offset := new(big.Int).SetBytes(data[slot*32 : (slot+1)*32])
	if !offset.IsInt64() || offset.Int64()+32 > int64(len(data)) {
		return nil, errors.New("bad offset")
	}
	start := int(offset.Int64())
	length := new(big.Int).SetBytes(data[start : start+32])
	if !length.IsInt64() || int64(start)+32+length.Int64()*32 > int64(len(data)) {
		return nil, errors.New("bad length")
	}
	out := make([]*big.Int, length.Int64())
	for i := range out {
		at := start + 32 + i*32
		out[i] = new(big.Int).SetBytes(data[at : at+32])
	}
	return out, nil
}

func (v *Vault) uintCall(ctx context.Context, to, data string) (*big.Int, error) {
	out, err := v.ethCall(ctx, to, data)
	if err != nil {
		return nil, err
	}
	if len(out) < 32 {
		return nil, errors.New("short return")
	}
	return new(big.Int).SetBytes(out[:32]), nil
}

func (v *Vault) ethCall(ctx context.Context, to, data string) ([]byte, error) {
	raw, err := v.call(ctx, "eth_call", []any{map[string]string{"to": to, "data": data}, "latest"})
	if err != nil {
		return nil, err
	}
	var hexOut string
	if err := json.Unmarshal(raw, &hexOut); err != nil {
		return nil, err
	}
	return hex.DecodeString(strings.TrimPrefix(hexOut, "0x"))
}

func (v *Vault) blockNumber(ctx context.Context) (uint64, error) {
	raw, err := v.call(ctx, "eth_blockNumber", []any{})
	if err != nil {
		return 0, err
	}
	var h string
	if err := json.Unmarshal(raw, &h); err != nil {
		return 0, err
	}
	return parseHexUint(h)
}

func (v *Vault) call(ctx context.Context, method string, params []any) (json.RawMessage, error) {
	body, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, v.cfg.RPCURL, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("content-type", "application/json")
	resp, err := v.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("%s: http %d", method, resp.StatusCode)
	}
	var out struct {
		Result json.RawMessage `json:"result"`
		Error  *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, err
	}
	if out.Error != nil {
		return nil, fmt.Errorf("%s: %s", method, out.Error.Message)
	}
	return out.Result, nil
}

func addressWord(addr string) string {
	return strings.Repeat("0", 24) + strings.ToLower(strings.TrimPrefix(addr, "0x"))
}

func uintWord(n *big.Int) string {
	s := n.Text(16)
	return strings.Repeat("0", 64-len(s)) + s
}

func parseHexUint(h string) (uint64, error) {
	return strconv.ParseUint(strings.TrimPrefix(h, "0x"), 16, 64)
}

func pow10(n int) *big.Int { return new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(n)), nil) }
