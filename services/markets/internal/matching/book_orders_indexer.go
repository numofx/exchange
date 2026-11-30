package matching

import (
	"context"
	"fmt"
	"math/big"
	"sort"
	"strings"
	"time"

	"github.com/numofx/matching-backend/internal/orders"
)

// orderLog is a decoded OnchainBook v3 order event, before its series and block time are resolved.
type orderLog struct {
	kind        orders.BookOrderEventKind
	txHash      string
	logIndex    uint64
	blockNumber uint64
	marketID    *big.Int
	orderID     *big.Int
	account     *big.Int // all but changed
	isBid       bool     // posted
	price       *big.Int // posted, filled
	amount      *big.Int // posted, filled, changed
	expiry      uint64   // posted, changed; 0 none
	reduceOnly  bool     // posted
	newOrderID  *big.Int // changed
	reason      uint64   // removed
}

// decodeOrderLogs reads the four order events in block then log order, skipping removed (reorged) entries and every
// other event. A malformed one (topic count, data length, a bool or reason out of range, an expiry past uint64) is an
// error: the range is not written.
func decodeOrderLogs(logs []rawBookLog) ([]orderLog, error) {
	out := make([]orderLog, 0)
	for _, entry := range logs {
		if entry.Removed || len(entry.Topics) == 0 {
			continue
		}
		var l orderLog
		var topics, words int
		switch strings.ToLower(entry.Topics[0]) {
		case bookOrderPostedTopic:
			l.kind, topics, words = orders.BookOrderPosted, 4, 5
		case bookOrderChangedTopic:
			l.kind, topics, words = orders.BookOrderChanged, 3, 3
		case bookOrderRemovedTopic:
			l.kind, topics, words = orders.BookOrderRemoved, 4, 1
		case bookOrderFilledTopic:
			l.kind, topics, words = orders.BookOrderFilled, 4, 2
		default:
			continue
		}
		var err error
		if l.blockNumber, err = parseHexUint(entry.BlockNumber); err != nil {
			return nil, fmt.Errorf("block number: %w", err)
		}
		if l.logIndex, err = parseHexUint(entry.LogIndex); err != nil {
			return nil, fmt.Errorf("log index: %w", err)
		}
		l.txHash = strings.ToLower(entry.TransactionHash)
		where := fmt.Sprintf("order %s in %s log %d", l.kind, l.txHash, l.logIndex)
		if len(entry.Topics) != topics {
			return nil, fmt.Errorf("%s has %d topics", where, len(entry.Topics))
		}
		if len(strings.TrimPrefix(entry.Data, "0x")) != words*64 {
			return nil, fmt.Errorf("%s: data is not %d words", where, words)
		}
		if l.marketID, err = wordAt(entry.Topics[1], 0); err != nil {
			return nil, err
		}
		if l.orderID, err = wordAt(entry.Topics[2], 0); err != nil {
			return nil, err
		}
		if topics == 4 {
			if l.account, err = wordAt(entry.Topics[3], 0); err != nil {
				return nil, err
			}
		}
		word := func(i int) *big.Int { w, _ := wordAt(entry.Data, i); return w }
		boolAt := func(i int) (bool, error) {
			switch w := word(i); {
			case w.Sign() == 0:
				return false, nil
			case w.Cmp(big.NewInt(1)) == 0:
				return true, nil
			}
			return false, fmt.Errorf("%s: word %d is not a bool", where, i)
		}
		uint64At := func(i int) (uint64, error) {
			w := word(i)
			if !w.IsUint64() {
				return 0, fmt.Errorf("%s: word %d is not a uint64", where, i)
			}
			return w.Uint64(), nil
		}
		switch l.kind {
		case orders.BookOrderPosted:
			if l.isBid, err = boolAt(0); err != nil {
				return nil, err
			}
			l.price, l.amount = word(1), word(2)
			if l.expiry, err = uint64At(3); err != nil {
				return nil, err
			}
			if l.reduceOnly, err = boolAt(4); err != nil {
				return nil, err
			}
		case orders.BookOrderChanged:
			l.newOrderID, l.amount = word(0), word(1)
			if l.expiry, err = uint64At(2); err != nil {
				return nil, err
			}
		case orders.BookOrderRemoved:
			if l.reason, err = uint64At(0); err != nil {
				return nil, err
			}
			if l.reason >= uint64(len(orders.BookOrderRemovalReasons)) {
				return nil, fmt.Errorf("%s: reason %d is not one the book has", where, l.reason)
			}
		case orders.BookOrderFilled:
			l.amount, l.price = word(0), word(1)
		}
		out = append(out, l)
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].blockNumber != out[j].blockNumber {
			return out[i].blockNumber < out[j].blockNumber
		}
		return out[i].logIndex < out[j].logIndex
	})
	return out, nil
}

// checkOrderFills holds each resting account's OrderFilled events to the take's Fill for it: in one transaction and
// market, the OrderFilled amounts of an account sum to the Fill amounts naming it as maker. (A resting account is
// never a spline maker in its market, so the two cannot mix.) A difference is an error: the range is not written.
func checkOrderFills(fills []bookLog, orderLogs []orderLog) error {
	type key struct{ tx, market, account string }
	ordered := map[key]*big.Int{}
	for _, l := range orderLogs {
		if l.kind != orders.BookOrderFilled {
			continue
		}
		k := key{l.txHash, l.marketID.String(), l.account.String()}
		if ordered[k] == nil {
			ordered[k] = new(big.Int)
		}
		ordered[k].Add(ordered[k], l.amount)
	}
	if len(ordered) == 0 {
		return nil
	}
	filled := map[key]*big.Int{}
	for _, l := range fills {
		if l.isTake {
			continue
		}
		k := key{l.txHash, l.marketID.String(), l.maker.String()}
		if _, resting := ordered[k]; !resting {
			continue
		}
		if filled[k] == nil {
			filled[k] = new(big.Int)
		}
		filled[k].Add(filled[k], l.amount)
	}
	for k, want := range ordered {
		got := filled[k]
		if got == nil || got.Cmp(want) != 0 {
			return fmt.Errorf("in %s, market %s: account %s's resting orders filled %s, its Fills say %v", k.tx, k.market,
				k.account, want, got)
		}
	}
	return nil
}

// orderEvents resolves decoded order events to their series and block times, in the venue's units.
func (b *bookIndexer) orderEvents(ctx context.Context, logs []orderLog, times map[uint64]time.Time) ([]orders.BookOrderEvent, error) {
	out := make([]orders.BookOrderEvent, 0, len(logs))
	for _, l := range logs {
		instrument, err := b.market(ctx, l.marketID)
		if err != nil {
			return nil, err
		}
		at, ok := times[l.blockNumber]
		if !ok {
			if at, err = b.blockTime(ctx, l.blockNumber); err != nil {
				return nil, fmt.Errorf("block %d time: %w", l.blockNumber, err)
			}
			times[l.blockNumber] = at
		}
		e := orders.BookOrderEvent{
			Kind: l.kind, TxHash: l.txHash, LogIndex: l.logIndex, BlockNumber: l.blockNumber, BlockTime: at,
			MarketID: l.marketID.String(), OrderID: l.orderID.String(),
			AssetAddress: instrument.AssetAddress, SubID: instrument.SubID,
		}
		if l.account != nil {
			e.SubaccountID = l.account.String()
		}
		if l.amount != nil {
			e.AmountWei = l.amount.String()
			if e.Size, err = bookSize(l.amount, instrument); err != nil {
				return nil, fmt.Errorf("%s log %d: %w", l.txHash, l.logIndex, err)
			}
		}
		if l.price != nil {
			e.Price = weiToDecimal(l.price)
		}
		switch l.kind {
		case orders.BookOrderPosted:
			e.Side = orders.SideSell
			if l.isBid {
				e.Side = orders.SideBuy
			}
			e.ReduceOnly = l.reduceOnly
			if l.expiry != 0 {
				t := time.Unix(int64(l.expiry), 0).UTC()
				e.ExpiresAt = &t
			}
		case orders.BookOrderChanged:
			e.NewOrderID = l.newOrderID.String()
		case orders.BookOrderRemoved:
			e.Reason = orders.BookOrderRemovalReasons[l.reason]
		}
		out = append(out, e)
	}
	return out, nil
}
