package orders

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// BookOrderEventKind is which of OnchainBook v3's order events a BookOrderEvent is.
type BookOrderEventKind string

const (
	BookOrderPosted  BookOrderEventKind = "posted"
	BookOrderFilled  BookOrderEventKind = "filled"
	BookOrderChanged BookOrderEventKind = "changed"
	BookOrderRemoved BookOrderEventKind = "removed"
)

// BookOrderRemovalReasons are OnchainBook.OrderRemoval in declaration order, as book_orders.status.
var BookOrderRemovalReasons = []string{"cancelled", "expired", "self_trade", "nothing_to_reduce", "purged"}

// BookOrderEvent is one order event of an OnchainBook v3, in the venue's units: Price quote per base, Size in the
// series' order units, AmountWei the chain amount (1e18 a contract).
type BookOrderEvent struct {
	Kind        BookOrderEventKind
	TxHash      string
	LogIndex    uint64
	BlockNumber uint64
	BlockTime   time.Time
	MarketID    string
	OrderID     string
	// Empty for changed: OrderChanged carries no account, the stored order's is used.
	SubaccountID string
	AssetAddress string
	SubID        string
	// posted: the size; filled: the fill; changed: the order's size after
	AmountWei string
	Size      string
	// posted and filled
	Price string
	// posted
	Side       Side
	ExpiresAt  *time.Time
	ReduceOnly bool
	// changed: the order's id after, itself when cut in place
	NewOrderID string
	// removed: a BookOrderRemovalReasons entry
	Reason string
}

// BookOrder is a resting order's stored state.
type BookOrder struct {
	BookAddress  string
	MarketID     string
	OrderID      string
	AssetAddress string
	SubID        string
	SubaccountID string
	Side         Side
	Price        string
	Size         string
	Remaining    string
	RemainingWei string
	ExpiresAt    *time.Time
	ReduceOnly   bool
	Status       string
	ReplacedBy   *string
	PostedAt     time.Time
	ClosedAt     *time.Time
}

// ErrBookOrderState is an order event the stored state cannot explain. The range that carries it is not written.
var ErrBookOrderState = errors.New("book order event does not follow from the stored order")

// applyBookOrderEvents writes a range's order events, in block and log order, inside the transaction that writes its
// fills and moves its cursor. Each event is checked against the order as stored; one that does not follow (a fill or
// change of an order that is not open, more than it has left, at another price or for another account; a removal of
// an order not open; a replacement whose new order was not posted) is ErrBookOrderState and fails the range.
func applyBookOrderEvents(ctx context.Context, tx pgx.Tx, book string, events []BookOrderEvent) (int, error) {
	applied := 0
	for _, e := range events {
		if e.Kind == BookOrderChanged {
			// OrderChanged carries no account: the stored order's
			if err := tx.QueryRow(ctx, `select subaccount_id::text from book_orders
where book_address = $1 and market_id = $2::numeric and order_id = $3::numeric`, book, e.MarketID, e.OrderID).
				Scan(&e.SubaccountID); err != nil {
				if errors.Is(err, pgx.ErrNoRows) {
					return 0, fmt.Errorf("%w: %s log %d changes order %s/%s, which was never posted", ErrBookOrderState,
						e.TxHash, e.LogIndex, e.MarketID, e.OrderID)
				}
				return 0, mapPGError(err)
			}
		}
		tag, err := tx.Exec(ctx, `
insert into book_order_events (
  tx_hash, log_index, book_address, market_id, order_id, subaccount_id, kind, amount_wei, size, price, new_order_id,
  reason, block_number, block_time
) values ($1, $2, $3, $4::numeric, $5::numeric, $6::numeric, $7, nullif($8, '')::numeric, nullif($9, ''),
          nullif($10, ''), nullif($11, '')::numeric, nullif($12, ''), $13, $14)
on conflict (tx_hash, log_index) do nothing`,
			strings.ToLower(e.TxHash), int64(e.LogIndex), book, e.MarketID, e.OrderID, e.SubaccountID, string(e.Kind),
			e.AmountWei, e.Size, e.Price, e.NewOrderID, e.Reason, int64(e.BlockNumber), e.BlockTime)
		if err != nil {
			return 0, mapPGError(err)
		}
		if tag.RowsAffected() == 0 {
			continue // applied before
		}
		if err := applyBookOrderEvent(ctx, tx, book, e); err != nil {
			return 0, err
		}
		applied++
	}
	return applied, nil
}

func applyBookOrderEvent(ctx context.Context, tx pgx.Tx, book string, e BookOrderEvent) error {
	where := fmt.Sprintf("%s log %d, order %s/%s", e.TxHash, e.LogIndex, e.MarketID, e.OrderID)
	if e.Kind == BookOrderPosted {
		tag, err := tx.Exec(ctx, `
insert into book_orders (
  book_address, market_id, order_id, asset_address, sub_id, subaccount_id, side, price, size, remaining, remaining_wei,
  expires_at, reduce_only, status, posted_tx_hash, posted_block, posted_at, updated_at
) values ($1, $2::numeric, $3::numeric, $4, $5, $6::numeric, $7, $8, $9, $9, $10::numeric, $11, $12, 'open', $13, $14,
          $15, $15)
on conflict do nothing`,
			book, e.MarketID, e.OrderID, strings.ToLower(e.AssetAddress), e.SubID, e.SubaccountID, e.Side, e.Price, e.Size,
			e.AmountWei, e.ExpiresAt, e.ReduceOnly, strings.ToLower(e.TxHash), int64(e.BlockNumber), e.BlockTime)
		if err != nil {
			return mapPGError(err)
		}
		if tag.RowsAffected() == 0 {
			return fmt.Errorf("%w: %s is posted again", ErrBookOrderState, where)
		}
		return nil
	}

	var o struct {
		account, status, price, remainingWei, assetAddress, subID string
	}
	err := tx.QueryRow(ctx, `select subaccount_id::text, status, price, remaining_wei::text, asset_address, sub_id::text
from book_orders where book_address = $1 and market_id = $2::numeric and order_id = $3::numeric for update`,
		book, e.MarketID, e.OrderID).Scan(&o.account, &o.status, &o.price, &o.remainingWei, &o.assetAddress, &o.subID)
	if errors.Is(err, pgx.ErrNoRows) {
		return fmt.Errorf("%w: %s was never posted", ErrBookOrderState, where)
	}
	if err != nil {
		return mapPGError(err)
	}
	if o.status != "open" {
		return fmt.Errorf("%w: %s is %s", ErrBookOrderState, where, o.status)
	}
	if o.account != e.SubaccountID {
		return fmt.Errorf("%w: %s is account %s's, the event names %s", ErrBookOrderState, where, o.account, e.SubaccountID)
	}
	remaining, ok := new(big.Int).SetString(o.remainingWei, 10)
	if !ok {
		return fmt.Errorf("%s: stored remaining %q", where, o.remainingWei)
	}

	switch e.Kind {
	case BookOrderFilled:
		amount, ok := new(big.Int).SetString(e.AmountWei, 10)
		if !ok || amount.Sign() <= 0 {
			return fmt.Errorf("%w: %s fills %q", ErrBookOrderState, where, e.AmountWei)
		}
		if amount.Cmp(remaining) > 0 {
			return fmt.Errorf("%w: %s fills %s, it has %s left", ErrBookOrderState, where, amount, remaining)
		}
		if e.Price != o.price {
			return fmt.Errorf("%w: %s fills at %s, it rests at %s", ErrBookOrderState, where, e.Price, o.price)
		}
		left := new(big.Int).Sub(remaining, amount)
		return updateRemaining(ctx, tx, book, e, left, left.Sign() == 0, "filled", "")

	case BookOrderChanged:
		amount, ok := new(big.Int).SetString(e.AmountWei, 10)
		if !ok || amount.Sign() <= 0 {
			return fmt.Errorf("%w: %s changes to %q", ErrBookOrderState, where, e.AmountWei)
		}
		if e.NewOrderID == e.OrderID {
			// Cut in place: never larger, the book moves a larger one to the back as a new order
			if amount.Cmp(remaining) > 0 {
				return fmt.Errorf("%w: %s is cut in place to %s, above its %s left", ErrBookOrderState, where, amount, remaining)
			}
			return updateRemaining(ctx, tx, book, e, amount, false, "", "")
		}
		// Replaced: the book posted the new order (OrderPosted) just before this event, in the same transaction
		var newAccount, newStatus, newWei string
		err := tx.QueryRow(ctx, `select subaccount_id::text, status, remaining_wei::text from book_orders
where book_address = $1 and market_id = $2::numeric and order_id = $3::numeric`, book, e.MarketID, e.NewOrderID).
			Scan(&newAccount, &newStatus, &newWei)
		if errors.Is(err, pgx.ErrNoRows) {
			return fmt.Errorf("%w: %s is replaced by %s, which was never posted", ErrBookOrderState, where, e.NewOrderID)
		}
		if err != nil {
			return mapPGError(err)
		}
		if newAccount != o.account || newWei != e.AmountWei {
			return fmt.Errorf("%w: %s is replaced by %s (account %s, %s), the event says %s", ErrBookOrderState, where,
				e.NewOrderID, newAccount, newWei, e.AmountWei)
		}
		return updateRemaining(ctx, tx, book, e, remaining, true, "replaced", e.NewOrderID)

	case BookOrderRemoved:
		known := false
		for _, r := range BookOrderRemovalReasons {
			known = known || r == e.Reason
		}
		if !known {
			return fmt.Errorf("%w: %s removed for %q", ErrBookOrderState, where, e.Reason)
		}
		return updateRemaining(ctx, tx, book, e, remaining, true, e.Reason, "")
	}
	return fmt.Errorf("%s: unknown event kind %q", where, e.Kind)
}

// updateRemaining sets an order's remaining size and, when it closes, its final status. The series' order units are
// derived from the event's own ratio (Size per AmountWei) on a fill or change, so the two columns never drift.
func updateRemaining(ctx context.Context, tx pgx.Tx, book string, e BookOrderEvent, left *big.Int, closes bool,
	status, replacedBy string) error {
	remaining := ""
	switch e.Kind {
	case BookOrderChanged:
		if replacedBy == "" {
			remaining = e.Size
		}
	case BookOrderFilled:
		r, err := scaleLike(left, e.AmountWei, e.Size)
		if err != nil {
			return fmt.Errorf("%s log %d: %w", e.TxHash, e.LogIndex, err)
		}
		remaining = r
	}
	if !closes {
		status = ""
	}
	var closedTx *string
	var closedAt *time.Time
	if closes {
		h := strings.ToLower(e.TxHash)
		closedTx, closedAt = &h, &e.BlockTime
	}
	_, err := tx.Exec(ctx, `
update book_orders set
  remaining_wei = $4::numeric,
  remaining = coalesce(nullif($5, ''), remaining),
  status = coalesce(nullif($6, ''), status),
  replaced_by = nullif($7, '')::numeric,
  closed_tx_hash = $8,
  closed_at = $9,
  updated_at = $10
where book_address = $1 and market_id = $2::numeric and order_id = $3::numeric`,
		book, e.MarketID, e.OrderID, left.String(), remaining, status, replacedBy, closedTx, closedAt, e.BlockTime)
	return mapPGError(err)
}

// scaleLike is `wei` in the units of the pair (refWei, refUnits): refUnits x wei / refWei, an exact decimal.
func scaleLike(wei *big.Int, refWei, refUnits string) (string, error) {
	if wei.Sign() == 0 {
		return "0", nil
	}
	rw, ok := new(big.Int).SetString(refWei, 10)
	if !ok || rw.Sign() <= 0 {
		return "", fmt.Errorf("reference amount %q", refWei)
	}
	ru, ok := new(big.Rat).SetString(refUnits)
	if !ok {
		return "", fmt.Errorf("reference size %q", refUnits)
	}
	r := new(big.Rat).Mul(ru, new(big.Rat).SetFrac(wei, rw))
	for places := 0; places <= 36; places++ {
		scaled := new(big.Rat).Mul(r, new(big.Rat).SetInt(new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(places)), nil)))
		if scaled.IsInt() {
			return r.FloatString(places), nil
		}
	}
	return "", fmt.Errorf("%s has no exact decimal", r)
}

// BookOrderFilter selects book orders. Books is required (the indexed books, lower case); the rest narrow it.
type BookOrderFilter struct {
	Books        []string
	SubaccountID string
	// AssetAddress and SubID: one series; both or neither
	AssetAddress string
	SubID        string
	// "open", "closed" (every other status) or "all"
	Status string
	Limit  int
}

// ListBookOrders are book orders, newest first. An open order past its own expiry is still listed as open: the book
// removes it only when a take reaches it, and `ExpiresAt` says so.
func (r *Repository) ListBookOrders(ctx context.Context, f BookOrderFilter) ([]BookOrder, error) {
	books := make([]string, 0, len(f.Books))
	for _, b := range f.Books {
		books = append(books, strings.ToLower(strings.TrimSpace(b)))
	}
	rows, err := r.pool.Query(ctx, `
select book_address, market_id::text, order_id::text, asset_address, sub_id::text, subaccount_id::text, side, price,
       size, remaining, remaining_wei::text, expires_at, reduce_only, status, replaced_by::text, posted_at, closed_at
from book_orders
where book_address = any($1)
  and ($2 = '' or subaccount_id = nullif($2, '')::numeric)
  and ($3 = '' or (asset_address = $3 and sub_id = nullif($4, '')::numeric))
  and ($5 = 'all' or ($5 = 'open') = (status = 'open'))
order by posted_at desc, order_id desc
limit $6`, books, f.SubaccountID, strings.ToLower(f.AssetAddress), f.SubID, f.Status, f.Limit)
	if err != nil {
		return nil, mapPGError(err)
	}
	defer rows.Close()
	out := []BookOrder{}
	for rows.Next() {
		var o BookOrder
		if err := rows.Scan(&o.BookAddress, &o.MarketID, &o.OrderID, &o.AssetAddress, &o.SubID, &o.SubaccountID, &o.Side,
			&o.Price, &o.Size, &o.Remaining, &o.RemainingWei, &o.ExpiresAt, &o.ReduceOnly, &o.Status, &o.ReplacedBy,
			&o.PostedAt, &o.ClosedAt); err != nil {
			return nil, mapPGError(err)
		}
		out = append(out, o)
	}
	return out, mapPGError(rows.Err())
}

// RestingLevel is the open orders of one series on one book at one price, summed.
type RestingLevel struct {
	Side         Side
	Price        string
	RemainingWei string
	Orders       int
}

// RestingLevels are a series' open orders on a book grouped by price, best first, at most perSide each side: bids
// highest first, asks lowest. Orders past their own expiry at `now` are left out (no take can fill them).
func (r *Repository) RestingLevels(ctx context.Context, book, assetAddress, subID string, now time.Time,
	perSide int) ([]RestingLevel, error) {
	rows, err := r.pool.Query(ctx, `
with levels as (
  select side, price, sum(remaining_wei) as remaining_wei, count(*) as orders,
         row_number() over (partition by side order by case when side = 'buy' then -price::numeric else price::numeric end) as rank
  from book_orders
  where book_address = $1 and asset_address = $2 and sub_id = $3::numeric and status = 'open'
    and (expires_at is null or expires_at >= $4)
  group by side, price
)
select side, price, remaining_wei::text, orders from levels where rank <= $5 order by side, rank`,
		strings.ToLower(strings.TrimSpace(book)), strings.ToLower(assetAddress), subID, now, perSide)
	if err != nil {
		return nil, mapPGError(err)
	}
	defer rows.Close()
	out := []RestingLevel{}
	for rows.Next() {
		var l RestingLevel
		if err := rows.Scan(&l.Side, &l.Price, &l.RemainingWei, &l.Orders); err != nil {
			return nil, mapPGError(err)
		}
		out = append(out, l)
	}
	return out, mapPGError(rows.Err())
}
