package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math/big"
	"net/http"
	"strings"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/numofx/matching-backend/internal/ordersig"
)

// Stop losses on BookCustodian accounts (migration 000027). A stop is a reduce-only Take the wallet signed when it
// opened the position, with a far deadline; the venue holds it and relays it, through execution-service like any
// custodian take, once the book's price for closing the stop's size crosses its trigger.
//
// What the venue can and cannot do with a held stop: the chain checks the signature, spends the nonce once, cuts the
// amount to the position (BC_NotReducing on none) and holds the fill to the signed limit price. So relaying it late,
// early or twice can at most close what the wallet signed to close, at no worse than its limit. Not relaying it is
// the failure the venue owns: a stop is only as good as this watcher being up.
//
// Firing is all or nothing: min_fill is the signed amount, so a book too thin at the limit reverts in simulation,
// nothing is sent, the nonce stays unspent, and the stop is tried again next tick. A gap through the limit leaves
// the stop armed and unfilled; it never fills worse than the limit.
//
// The trigger is read against the stop's trigger_source (migration 000029): the book's average for the size the
// stop would close now (its signed amount cut to the position on its side), the series' index, or its mark. A
// keep_armed stop is a standing stop on a net position: signed oversized, it stays armed while there is nothing on
// its side to reduce, and the chain cuts its fill to the position when it fires, so inventory can move under it.

const (
	stopArmed     = "armed"
	stopFiring    = "firing"
	stopFilled    = "filled"
	stopCancelled = "cancelled"
	stopExpired   = "expired"
	stopSpent     = "spent"
	stopClosed    = "closed"

	stopTriggerBook  = "book"
	stopTriggerIndex = "index"
	stopTriggerMark  = "mark"

	stopWatchPeriod = 5 * time.Second
	// A stop claimed longer ago than this by a watcher that never finished it (a restart mid-relay) is re-armed.
	// Re-sending its signature is safe: the nonce is spent once, and a landed relay then reads BC_NonceUsed.
	stopFiringStale = 2 * time.Minute
	// The furthest a stop's deadline may be: execution-service's MAX_REDUCE_ONLY_DEADLINE_SECONDS.
	stopMaxDeadline = 120 * 24 * time.Hour
	// A stop must live long enough to be worth holding.
	stopMinDeadline        = 5 * time.Minute
	stopCancelMaxAhead     = 600
	stopMaxArmedPerWallet  = 20
	stopsListedPerWallet   = 50
	stopWatchBatch         = 200
	stopQuoteDeadlineAhead = 60
	// GET /custodian/stops/health reports the watcher stale once its last completed pass is this old.
	stopHealthStaleAfter = 3 * stopWatchPeriod
)

type custodianStopRequest struct {
	Take *custodianTake `json:"take"`
	// Action is a stop as an act on the book (custodian_stop_act.go), in place of Take: it leaves resting orders' cover
	Action       *custodianAct `json:"action"`
	Signature    string        `json:"signature"`
	TriggerPrice string        `json:"trigger_price"`
	// TriggerSource is what trigger_price is compared with: "book" (the default), "index" or "mark".
	TriggerSource string `json:"trigger_source"`
	// KeepArmed keeps the stop armed while there is nothing on its side to reduce (a standing stop on a position).
	KeepArmed bool `json:"keep_armed"`
}

type custodianStopCancelRequest struct {
	AccountID string `json:"account_id"`
	Nonce     string `json:"nonce"`
	Deadline  string `json:"deadline"`
	Signature string `json:"signature"`
}

type custodianStop struct {
	ID     int64
	Wallet string
	Take   custodianTake
	// Act is set for a stop held as an act: relayed as one, with Take its decoded order (for the quote and the row)
	Act           *custodianAct
	Signature     string
	TriggerPrice  *big.Int
	TriggerSource string
	KeepArmed     bool
	Status        string
	Attempts      int
	LastError     string
	TxHash        string
	TriggeredAt   *time.Time
	CreatedAt     time.Time
	UpdatedAt     time.Time
}

// stopView is a stop as GET /custodian/stops presents it: prices quote per base and amounts in contracts, as
// /book-depth; the signature is not echoed.
type stopView struct {
	ID            int64      `json:"id"`
	AccountID     string     `json:"account_id"`
	Book          string     `json:"book"`
	MarketID      string     `json:"market_id"`
	Side          string     `json:"side"`
	Amount        string     `json:"amount"`
	TriggerPrice  string     `json:"trigger_price"`
	TriggerSource string     `json:"trigger_source"`
	KeepArmed     bool       `json:"keep_armed"`
	LimitPrice    string     `json:"limit_price"`
	Deadline      string     `json:"deadline"`
	Nonce         string     `json:"nonce"`
	Status        string     `json:"status"`
	Attempts      int        `json:"attempts"`
	LastError     string     `json:"last_error,omitempty"`
	TxHash        string     `json:"tx_hash,omitempty"`
	TriggeredAt   *time.Time `json:"triggered_at,omitempty"`
	CreatedAt     time.Time  `json:"created_at"`
}

func (s custodianStop) view() stopView {
	side := "sell"
	if s.Take.IsBuy {
		side = "buy"
	}
	dec := func(v string) string {
		n, ok := new(big.Int).SetString(v, 10)
		if !ok {
			return v
		}
		return bookWeiToDecimal(n)
	}
	return stopView{
		ID: s.ID, AccountID: s.Take.AccountID, Book: s.Take.Book, MarketID: s.Take.MarketID, Side: side,
		Amount: dec(s.Take.Amount), TriggerPrice: bookWeiToDecimal(s.TriggerPrice), TriggerSource: s.triggerSource(),
		KeepArmed: s.KeepArmed, LimitPrice: dec(s.Take.LimitPrice),
		Deadline: s.Take.Deadline, Nonce: s.Take.Nonce, Status: s.Status, Attempts: s.Attempts, LastError: s.LastError,
		TxHash: s.TxHash, TriggeredAt: s.TriggeredAt, CreatedAt: s.CreatedAt,
	}
}

// triggerSource is the stop's trigger source; a stop stored before migration 000029 is read against the book.
func (s custodianStop) triggerSource() string {
	if s.TriggerSource == "" {
		return stopTriggerBook
	}
	return s.TriggerSource
}

// stopStore persists stops. Claim is the only way a stop leaves `armed` for a relay, and it is a conditional
// update: of several watchers (API tasks across a rollout), exactly one relays a stop.
type stopStore interface {
	Insert(ctx context.Context, stop custodianStop) (custodianStop, error)
	ArmedCount(ctx context.Context, wallet string) (int, error)
	ArmedTotal(ctx context.Context) (int, error)
	ListByWallet(ctx context.Context, wallet string, limit int) ([]custodianStop, error)
	Armed(ctx context.Context, limit int) ([]custodianStop, error)
	Claim(ctx context.Context, id int64) (bool, error)
	Finish(ctx context.Context, id int64, status, txHash, lastError string) error
	Rearm(ctx context.Context, id int64, lastError, txHash string) error
	RearmStale(ctx context.Context, olderThan time.Duration) (int64, error)
	Cancel(ctx context.Context, wallet, accountID, nonce string) (custodianStop, string, error)
}

var errStopExists = errors.New("a stop with this nonce is already held for this wallet")

type stopTradingChecker interface {
	VerifyDigest(ctx context.Context, digest []byte, signature, signerAddress string) (ordersig.SignaturePath, error)
}

type stopQuoter interface {
	quote(ctx context.Context, at bookMarket, isBuy bool, amount *big.Int, deadline int64) (bookDepthLevel, error)
}

// stopSeries reads the series a book market trades: an account's position in it (signed, the ledger's units, as a
// take's amount) and its index or mark (quote per base, 1e18, as the book's prices).
type stopSeries interface {
	position(ctx context.Context, at bookMarket, account *big.Int) (*big.Int, error)
	reference(ctx context.Context, at bookMarket, source string) (*big.Int, error)
}

type custodianStopService struct {
	custodian *custodianService
	chainID   string
	store     stopStore
	verifier  stopTradingChecker
	quoter    stopQuoter
	// series reads positions, the index and the mark. Nil only in tests of the book trigger alone: then a stop is
	// quoted at its signed amount and only book triggers are accepted.
	series stopSeries
	now    func() time.Time
	// lastTick is when the watcher last completed a pass over the armed stops (unix nanoseconds), for /health
	lastTick atomic.Int64
}

func newCustodianStopService(custodian *custodianService, chainID, rpcURL, matching string, pool *pgxpool.Pool, quoter *bookDepthService, series stopSeries) *custodianStopService {
	if custodian == nil || pool == nil || quoter == nil || series == nil || strings.TrimSpace(chainID) == "" {
		return nil
	}
	verifier := ordersig.NewVerifier(chainID, matching, rpcURL)
	if verifier == nil {
		return nil
	}
	return &custodianStopService{
		custodian: custodian, chainID: strings.TrimSpace(chainID), store: &pgStopStore{pool: pool},
		verifier: verifier, quoter: quoter, series: series, now: time.Now,
	}
}

// handleCustodianStops serves POST /custodian/stops: hold a signed reduce-only take until its trigger. Refused (400)
// unless it is reduce-only on a listed book, its limit is on the far side of its trigger, its deadline is between
// five minutes and 120 days away, the custodian holds its account, and its wallet signed it.
func (s *Server) handleCustodianStops(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	svc := s.custodianStops
	if svc == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "stop losses are not enabled"})
		return
	}
	var req custodianStopRequest
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, withdrawalMaxBodyBytes))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
		return
	}
	trigger, err := svc.validate(req)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, errorBody(err))
		return
	}
	take, digest := req.Take, func() ([]byte, error) {
		return ordersig.CustodianTakeDigest(svc.chainID, svc.custodian.address, req.Take.typed())
	}
	if req.Action != nil {
		decoded, _ := svc.validateAct(req.Action) // validated above
		take, digest = &decoded, func() ([]byte, error) {
			return ordersig.CustodianActDigest(svc.chainID, svc.custodian.address, req.Action.typed())
		}
	}
	wallet, status, err := svc.authorize(r.Context(), take.AccountID, digest, req.Signature)
	if err != nil {
		writeJSON(w, status, errorBody(err))
		return
	}
	if !svc.custodian.limiter.acquire(wallet, svc.now()) {
		writeJSON(w, http.StatusTooManyRequests, map[string]string{"error": "too many requests for this wallet; retry shortly"})
		return
	}
	defer svc.custodian.limiter.release(wallet)
	armed, err := svc.store.ArmedCount(r.Context(), wallet)
	if err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "stops could not be read; retry shortly"})
		return
	}
	if armed >= stopMaxArmedPerWallet {
		writeJSON(w, http.StatusConflict, map[string]string{"error": fmt.Sprintf("this wallet already has %d stops armed", armed)})
		return
	}
	stop, err := svc.store.Insert(r.Context(), custodianStop{Wallet: wallet, Take: normalizedTake(*take), Act: req.Action,
		Signature: strings.TrimSpace(req.Signature), TriggerPrice: trigger, TriggerSource: triggerSourceOf(req), KeepArmed: req.KeepArmed})
	if errors.Is(err, errStopExists) {
		writeJSON(w, http.StatusConflict, map[string]string{"error": err.Error()})
		return
	}
	if err != nil {
		slog.Error("custodian_stop_insert_failed", "wallet", wallet, "error", err)
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "the stop could not be saved; retry shortly"})
		return
	}
	slog.Info("custodian_stop_armed", "id", stop.ID, "wallet", wallet, "account_id", stop.Take.AccountID,
		"market_id", stop.Take.MarketID, "trigger_price", stop.TriggerPrice.String(), "trigger_source", stop.triggerSource(),
		"keep_armed", stop.KeepArmed, "limit_price", stop.Take.LimitPrice)
	writeJSON(w, http.StatusOK, stop.view())
}

// handleCustodianStopsList serves GET /custodian/stops?wallet=: the wallet's stops, newest first, every status.
func (s *Server) handleCustodianStopsList(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	svc := s.custodianStops
	if svc == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "stop losses are not enabled"})
		return
	}
	wallet := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("wallet")))
	if !isHexAddress(wallet) {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "wallet must be an address"})
		return
	}
	stops, err := svc.store.ListByWallet(r.Context(), wallet, stopsListedPerWallet)
	if err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "stops could not be read; retry shortly"})
		return
	}
	views := make([]stopView, 0, len(stops))
	for _, stop := range stops {
		views = append(views, stop.view())
	}
	writeJSON(w, http.StatusOK, map[string]any{"wallet": wallet, "stops": views})
}

// handleCustodianStopCancel serves POST /custodian/stops/cancel: the wallet's signed CancelStop takes an armed stop
// off the watcher. 409 while it is being relayed. The venue then never sends it; the signature itself stays valid
// on chain until its deadline unless the wallet burns the nonce (BookCustodian.cancelNonce).
func (s *Server) handleCustodianStopCancel(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	svc := s.custodianStops
	if svc == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "stop losses are not enabled"})
		return
	}
	var req custodianStopCancelRequest
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, withdrawalMaxBodyBytes))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
		return
	}
	now := svc.now().Unix()
	deadline, err := parseUint256Decimal("deadline", req.Deadline)
	if err == nil && (deadline.Cmp(big.NewInt(now)) < 0 || deadline.Cmp(big.NewInt(now+stopCancelMaxAhead)) > 0) {
		err = fmt.Errorf("deadline must be within the next %ds", stopCancelMaxAhead)
	}
	if err == nil {
		_, err = parseUint256Decimal("nonce", req.Nonce)
	}
	if err != nil {
		writeJSON(w, http.StatusBadRequest, errorBody(err))
		return
	}
	cancel := ordersig.CancelStop{AccountID: strings.TrimSpace(req.AccountID), Nonce: strings.TrimSpace(req.Nonce), Deadline: deadline.String()}
	wallet, status, err := svc.authorize(r.Context(), req.AccountID, func() ([]byte, error) {
		return ordersig.CancelStopDigest(svc.chainID, svc.custodian.address, cancel)
	}, req.Signature)
	if err != nil {
		writeJSON(w, status, errorBody(err))
		return
	}
	nonce, _ := parseUint256Decimal("nonce", req.Nonce)
	accountID, _ := parseUint256Decimal("account_id", req.AccountID)
	stop, refusal, err := svc.store.Cancel(r.Context(), wallet, accountID.String(), nonce.String())
	switch {
	case err != nil:
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "the stop could not be cancelled; retry shortly"})
	case refusal != "":
		writeJSON(w, http.StatusConflict, map[string]string{"error": refusal})
	default:
		slog.Info("custodian_stop_cancelled", "id", stop.ID, "wallet", wallet, "account_id", stop.Take.AccountID)
		writeJSON(w, http.StatusOK, stop.view())
	}
}

// validate checks the stop's shape and policy and returns its trigger price.
func (svc *custodianStopService) validate(req custodianStopRequest) (*big.Int, error) {
	t := req.Take
	if req.Action != nil {
		if t != nil {
			return nil, errors.New("send a take or an action, not both")
		}
		decoded, err := svc.validateAct(req.Action)
		if err != nil {
			return nil, err
		}
		t = &decoded
	}
	if t == nil {
		return nil, errors.New("take or action is required")
	}
	if !t.ReduceOnly {
		return nil, errors.New("a stop must be reduce-only")
	}
	if !containsFold(svc.custodian.books, strings.TrimSpace(t.Book)) {
		return nil, fmt.Errorf("book %s is not traded through the custodian", t.Book)
	}
	for _, f := range []struct{ name, value string }{{"take.market_id", t.MarketID}, {"take.min_fill", t.MinFill}, {"take.max_fee", t.MaxFee}, {"take.nonce", t.Nonce}} {
		if _, err := parseUint256Decimal(f.name, f.value); err != nil {
			return nil, err
		}
	}
	positive := func(name, value string) (*big.Int, error) {
		v, err := parseUint256Decimal(name, value)
		if err != nil {
			return nil, err
		}
		if v.Sign() == 0 {
			return nil, fmt.Errorf("%s must be greater than 0", name)
		}
		return v, nil
	}
	if _, err := positive("take.account_id", t.AccountID); err != nil {
		return nil, err
	}
	if _, err := positive("take.amount", t.Amount); err != nil {
		return nil, err
	}
	limit, err := positive("take.limit_price", t.LimitPrice)
	if err != nil {
		return nil, err
	}
	trigger, err := positive("trigger_price", req.TriggerPrice)
	if err != nil {
		return nil, err
	}
	switch source := triggerSourceOf(req); source {
	case stopTriggerBook:
	case stopTriggerIndex, stopTriggerMark:
		if svc.series == nil {
			return nil, fmt.Errorf("trigger_source %s is not available", source)
		}
	default:
		return nil, errors.New(`trigger_source must be "book", "index" or "mark"`)
	}
	// A sell stop fires as the price falls to the trigger and may fill down to its limit; a buy stop the reverse.
	if (!t.IsBuy && limit.Cmp(trigger) > 0) || (t.IsBuy && limit.Cmp(trigger) < 0) {
		return nil, errors.New("take.limit_price must be at or beyond trigger_price: it bounds the fill once the stop fires")
	}
	if t.MaxLevels < 1 || t.MaxLevels > 65535 {
		return nil, errors.New("take.max_levels must be 1 to 65535")
	}
	deadline, err := parseUint256Decimal("take.deadline", t.Deadline)
	if err != nil {
		return nil, err
	}
	now := svc.now()
	if deadline.Cmp(big.NewInt(now.Add(stopMinDeadline).Unix())) < 0 {
		return nil, fmt.Errorf("take.deadline must be at least %s away", stopMinDeadline)
	}
	if deadline.Cmp(big.NewInt(now.Add(stopMaxDeadline).Unix())) > 0 {
		return nil, fmt.Errorf("take.deadline must be within %d days", int(stopMaxDeadline.Hours()/24))
	}
	if len(strings.TrimPrefix(strings.TrimSpace(req.Signature), "0x")) < 130 || !isHex(req.Signature) {
		return nil, errors.New("signature must be hex of at least 65 bytes")
	}
	return trigger, nil
}

// authorize finds the account's wallet on chain and checks it signed the digest. Only the wallet: a trading key may
// sign takes on chain, but a stop is held for weeks, past any key's validity the venue could rely on.
func (svc *custodianStopService) authorize(ctx context.Context, account string, digest func() ([]byte, error), signature string) (string, int, error) {
	id, err := parseUint256Decimal("account_id", account)
	if err != nil || id.Sign() == 0 {
		return "", http.StatusBadRequest, errors.New("account_id must be a non-zero integer")
	}
	wallet, err := svc.custodian.accountWallet(ctx, id.String())
	if err != nil {
		slog.Warn("custodian_owner_unreadable", "account_id", id.String(), "error", err)
		return "", http.StatusServiceUnavailable, errors.New("the account's owner could not be read from the chain; retry shortly")
	}
	if wallet == zeroAddress {
		return "", http.StatusBadRequest, fmt.Errorf("account %s is not held by the custodian", id.String())
	}
	d, err := digest()
	if err != nil {
		return "", http.StatusBadRequest, err
	}
	if _, err := svc.verifier.VerifyDigest(ctx, d, signature, wallet); err != nil {
		if errors.Is(err, ordersig.ErrInvalidSignature) {
			return "", http.StatusBadRequest, errors.New("the signature is not the account's wallet's")
		}
		return "", http.StatusServiceUnavailable, errors.New("the signature could not be checked; retry shortly")
	}
	return wallet, 0, nil
}

// run watches armed stops until ctx ends.
func (svc *custodianStopService) run(ctx context.Context) {
	ticker := time.NewTicker(stopWatchPeriod)
	defer ticker.Stop()
	for {
		svc.tick(ctx)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (svc *custodianStopService) tick(ctx context.Context) {
	if n, err := svc.store.RearmStale(ctx, stopFiringStale); err != nil {
		slog.Warn("custodian_stops_rearm_failed", "error", err)
	} else if n > 0 {
		slog.Warn("custodian_stops_rearmed_stale", "count", n)
	}
	stops, err := svc.store.Armed(ctx, stopWatchBatch)
	if err != nil {
		slog.Warn("custodian_stops_unreadable", "error", err)
		return
	}
	now := svc.now().Unix()
	for _, stop := range stops {
		if ctx.Err() != nil {
			return
		}
		svc.check(ctx, stop, now)
	}
	svc.lastTick.Store(svc.now().UnixNano())
}

// check fires one stop if its trigger is crossed: the book's average for the stop's size, the side that closes it.
func (svc *custodianStopService) check(ctx context.Context, stop custodianStop, now int64) {
	if deadline, ok := new(big.Int).SetString(stop.Take.Deadline, 10); !ok || deadline.Int64() <= now {
		svc.finish(ctx, stop, stopExpired, "", "deadline passed")
		return
	}
	market, _ := new(big.Int).SetString(stop.Take.MarketID, 10)
	at := bookMarket{book: strings.ToLower(stop.Take.Book), market: market.Uint64()}
	size, ok := svc.closingSize(ctx, stop, at)
	if !ok {
		return
	}
	if size.Sign() == 0 {
		if stop.KeepArmed {
			return // a standing stop waits for a position on its side
		}
		// Not closed on this read: a node behind the chain can show no position seconds after the one the stop was
		// armed for opened. It is quoted at its signed amount, and only the chain's own BC_NotReducing at firing
		// closes it, as before.
		size, _ = new(big.Int).SetString(stop.Take.Amount, 10)
	}
	price, ok := svc.triggerReading(ctx, stop, at, size, now)
	if !ok {
		return
	}
	crossed := (!stop.Take.IsBuy && price.Cmp(stop.TriggerPrice) <= 0) || (stop.Take.IsBuy && price.Cmp(stop.TriggerPrice) >= 0)
	if !crossed {
		return
	}
	claimed, err := svc.store.Claim(ctx, stop.ID)
	if err != nil || !claimed {
		return
	}
	slog.Info("custodian_stop_triggered", "id", stop.ID, "wallet", stop.Wallet, "account_id", stop.Take.AccountID,
		"trigger_source", stop.triggerSource(), "reading", price.String(), "trigger_price", stop.TriggerPrice.String(),
		"size", size.String(), "attempt", stop.Attempts+1)
	request := custodianRequest{Call: "take", Signature: stop.Signature}
	if stop.Act != nil {
		request.Call, request.Action = "act", stop.Act
	} else {
		take := stop.Take
		request.Take = &take
	}
	body, err := svc.custodian.submitter.Submit(ctx, request)
	if err != nil {
		var rejected *executorWithdrawError
		if errors.As(err, &rejected) {
			if rejected.Revert == "BC_NonceUsed" && stop.TxHash != "" {
				// an earlier relay whose receipt was not seen spent it
				svc.finish(ctx, stop, stopFilled, stop.TxHash, "filled by an earlier relay")
				return
			}
			if status, terminal := stopTerminalRevert[rejected.Revert]; terminal && !(stop.KeepArmed && status == stopClosed && rejected.Revert != "BC_NotHeld") {
				svc.finish(ctx, stop, status, "", nonEmpty(rejected.Revert, rejected.Message))
				return
			}
			svc.rearm(ctx, stop, nonEmpty(rejected.Revert, rejected.Message), "")
			return
		}
		// Possibly broadcast: re-armed, and the next relay of the same signature either lands or reads BC_NonceUsed.
		svc.rearm(ctx, stop, "relay outcome unknown: "+err.Error(), "")
		return
	}
	var receipt struct {
		TxHash        string `json:"tx_hash"`
		ReceiptStatus string `json:"receipt_status"`
	}
	_ = json.Unmarshal(body, &receipt)
	switch receipt.ReceiptStatus {
	case "reverted":
		// A reverted transaction spends no nonce.
		svc.rearm(ctx, stop, "reverted on chain: "+receipt.TxHash, "")
		return
	case "timeout":
		// Sent, outcome not seen. Re-armed with its hash: if it landed, the next relay reads BC_NonceUsed and the
		// stop is recorded filled by this transaction.
		svc.rearm(ctx, stop, "receipt not seen: "+receipt.TxHash, receipt.TxHash)
		return
	}
	svc.finish(ctx, stop, stopFilled, receipt.TxHash, "")
}

// closingSize is what the stop would close now: its signed amount, cut to the account's position on its side (a sell
// stop closes a long, a buy stop a short), as the chain cuts a reduce-only fill. Without a series reader it is the
// signed amount. ok is false when the position could not be read: the stop is left for the next tick.
func (svc *custodianStopService) closingSize(ctx context.Context, stop custodianStop, at bookMarket) (*big.Int, bool) {
	amount, _ := new(big.Int).SetString(stop.Take.Amount, 10)
	if svc.series == nil {
		return amount, true
	}
	account, _ := new(big.Int).SetString(stop.Take.AccountID, 10)
	position, err := svc.series.position(ctx, at, account)
	if err != nil {
		slog.Warn("custodian_stop_position_failed", "id", stop.ID, "error", err)
		return nil, false
	}
	room := new(big.Int).Set(position)
	if stop.Take.IsBuy {
		room.Neg(room)
	}
	if room.Sign() <= 0 {
		return new(big.Int), true
	}
	if room.Cmp(amount) < 0 {
		return room, true
	}
	return amount, true
}

// triggerReading is the price the trigger is compared with: the book's average for closing size, the index or the
// mark. ok is false when there is nothing to read (an empty closing side, a stale index): nothing fires.
func (svc *custodianStopService) triggerReading(ctx context.Context, stop custodianStop, at bookMarket, size *big.Int, now int64) (*big.Int, bool) {
	source := stop.triggerSource()
	if source != stopTriggerBook {
		if svc.series == nil {
			return nil, false
		}
		price, err := svc.series.reference(ctx, at, source)
		if err != nil || price == nil || price.Sign() <= 0 {
			slog.Warn("custodian_stop_reference_failed", "id", stop.ID, "source", source, "error", err)
			return nil, false
		}
		return price, true
	}
	level, err := svc.quoter.quote(ctx, at, stop.Take.IsBuy, size, now+stopQuoteDeadlineAhead)
	if err != nil {
		slog.Warn("custodian_stop_quote_failed", "id", stop.ID, "error", err)
		return nil, false
	}
	if level.AvgPrice == "" {
		return nil, false // nothing on the closing side: nothing to fill, so nothing to fire
	}
	return decimalToWei(level.AvgPrice)
}

func triggerSourceOf(req custodianStopRequest) string {
	source := strings.ToLower(strings.TrimSpace(req.TriggerSource))
	if source == "" {
		return stopTriggerBook
	}
	return source
}

// stopHealth is GET /custodian/stops/health.
type stopHealth struct {
	Status             string     `json:"status"`
	LastTickAt         *time.Time `json:"last_tick_at"`
	LastTickAgeSeconds *float64   `json:"last_tick_age_seconds"`
	Armed              *int       `json:"armed"`
	WatchPeriodSeconds float64    `json:"watch_period_seconds"`
}

// handleCustodianStopsHealth serves GET /custodian/stops/health: whether this task's watcher completed a pass over
// the armed stops in the last three periods. 200 "ok", else 503 "stale" (or "off" when stop losses are not enabled),
// so a health checker needs only the status code. Every API task runs a watcher; a load balancer answers from one.
func (s *Server) handleCustodianStopsHealth(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	svc := s.custodianStops
	out := stopHealth{Status: "off", WatchPeriodSeconds: stopWatchPeriod.Seconds()}
	if svc == nil {
		writeJSON(w, http.StatusServiceUnavailable, out)
		return
	}
	out.Status = "stale"
	if last := svc.lastTick.Load(); last != 0 {
		at := time.Unix(0, last).UTC()
		age := svc.now().Sub(at)
		ageSeconds := age.Seconds()
		out.LastTickAt, out.LastTickAgeSeconds = &at, &ageSeconds
		if age <= stopHealthStaleAfter {
			out.Status = "ok"
		}
	}
	if armed, err := svc.store.ArmedTotal(r.Context()); err == nil {
		out.Armed = &armed
	} else {
		out.Status = "stale"
	}
	code := http.StatusOK
	if out.Status != "ok" {
		code = http.StatusServiceUnavailable
	}
	writeJSON(w, code, out)
}

// stopTerminalRevert maps the reverts after which the signature can never fill to the stop's final status. Every
// other revert (OB_BelowMinFill: the book too thin at the limit; OB_FeeTooHigh; BC_Paused; OB_MarketDisabled) leaves
// it armed, to be tried again.
var stopTerminalRevert = map[string]string{
	"BC_NotReducing":   stopClosed,
	"OB_NotReducing":   stopClosed,
	"BC_NotHeld":       stopClosed,
	"BC_NonceUsed":     stopSpent,
	"BC_Expired":       stopExpired,
	"OB_TradingClosed": stopExpired,
	"BC_BadSignature":  stopCancelled,
}

func (svc *custodianStopService) finish(ctx context.Context, stop custodianStop, status, txHash, reason string) {
	if err := svc.store.Finish(ctx, stop.ID, status, txHash, reason); err != nil {
		slog.Error("custodian_stop_finish_failed", "id", stop.ID, "status", status, "error", err)
		return
	}
	slog.Info("custodian_stop_"+status, "id", stop.ID, "wallet", stop.Wallet, "account_id", stop.Take.AccountID, "tx_hash", txHash, "reason", reason)
}

func (svc *custodianStopService) rearm(ctx context.Context, stop custodianStop, reason, txHash string) {
	if err := svc.store.Rearm(ctx, stop.ID, reason, txHash); err != nil {
		slog.Error("custodian_stop_rearm_failed", "id", stop.ID, "error", err)
		return
	}
	slog.Warn("custodian_stop_not_filled", "id", stop.ID, "wallet", stop.Wallet, "attempt", stop.Attempts+1, "reason", reason)
}

func (t custodianTake) typed() ordersig.CustodianTake {
	return ordersig.CustodianTake{
		AccountID: t.AccountID, Book: t.Book, MarketID: t.MarketID, IsBuy: t.IsBuy, Amount: t.Amount,
		LimitPrice: t.LimitPrice, MinFill: t.MinFill, MaxFee: t.MaxFee, Deadline: t.Deadline, MaxLevels: t.MaxLevels,
		ReduceOnly: t.ReduceOnly, Nonce: t.Nonce,
	}
}

// normalizedTake is the take as stored and relayed: canonical integers, a lowercased book.
func normalizedTake(t custodianTake) custodianTake {
	canon := func(v string) string {
		n, ok := new(big.Int).SetString(strings.TrimSpace(v), 10)
		if !ok {
			return v
		}
		return n.String()
	}
	t.AccountID, t.MarketID, t.Amount, t.LimitPrice = canon(t.AccountID), canon(t.MarketID), canon(t.Amount), canon(t.LimitPrice)
	t.MinFill, t.MaxFee, t.Deadline, t.Nonce = canon(t.MinFill), canon(t.MaxFee), canon(t.Deadline), canon(t.Nonce)
	t.Book = strings.ToLower(strings.TrimSpace(t.Book))
	return t
}

// decimalToWei parses a non-negative decimal into 18-decimal fixed point, the inverse of bookWeiToDecimal.
func decimalToWei(s string) (*big.Int, bool) {
	whole, fraction, _ := strings.Cut(strings.TrimSpace(s), ".")
	if whole == "" {
		whole = "0"
	}
	if len(fraction) > 18 {
		fraction = fraction[:18]
	}
	n, ok := new(big.Int).SetString(whole+fraction+strings.Repeat("0", 18-len(fraction)), 10)
	if !ok || n.Sign() < 0 {
		return nil, false
	}
	return n, true
}

// pgStopStore is stopStore on custodian_stops.
type pgStopStore struct{ pool *pgxpool.Pool }

const stopColumns = `id, wallet, account_id::text, book, market_id::text, is_buy, amount::text, limit_price::text,
	min_fill::text, max_fee::text, deadline::text, max_levels, nonce::text, signature, trigger_price::text, status,
	attempts, coalesce(last_error, ''), coalesce(tx_hash, ''), triggered_at, created_at, updated_at, act_data,
	coalesce(act_grants, '[]'::jsonb), trigger_source, keep_armed`

func scanStop(row pgx.Row) (custodianStop, error) {
	var s custodianStop
	var trigger string
	var actData *string
	var actGrants []custodianGrant
	err := row.Scan(&s.ID, &s.Wallet, &s.Take.AccountID, &s.Take.Book, &s.Take.MarketID, &s.Take.IsBuy, &s.Take.Amount,
		&s.Take.LimitPrice, &s.Take.MinFill, &s.Take.MaxFee, &s.Take.Deadline, &s.Take.MaxLevels, &s.Take.Nonce,
		&s.Signature, &trigger, &s.Status, &s.Attempts, &s.LastError, &s.TxHash, &s.TriggeredAt, &s.CreatedAt, &s.UpdatedAt,
		&actData, &actGrants, &s.TriggerSource, &s.KeepArmed)
	if err != nil {
		return s, err
	}
	s.Take.ReduceOnly = true
	if actData != nil {
		// the act as signed: its account, module, nonce and deadline are the row's own columns
		s.Act = &custodianAct{AccountID: s.Take.AccountID, Module: s.Take.Book, Data: *actData, Grants: actGrants,
			Persist: true, Nonce: s.Take.Nonce, Deadline: s.Take.Deadline}
	}
	s.TriggerPrice, _ = new(big.Int).SetString(trigger, 10)
	return s, nil
}

func (p *pgStopStore) Insert(ctx context.Context, s custodianStop) (custodianStop, error) {
	t := s.Take
	var actData *string
	var actGrants []custodianGrant
	if s.Act != nil {
		data := strings.ToLower(strings.TrimSpace(s.Act.Data))
		actData, actGrants = &data, s.Act.Grants
	}
	row := p.pool.QueryRow(ctx, `insert into custodian_stops (wallet, account_id, book, market_id, is_buy, amount,
		limit_price, min_fill, max_fee, deadline, max_levels, nonce, signature, trigger_price, act_data, act_grants,
		trigger_source, keep_armed)
		values ($1, $2::numeric, $3, $4::numeric, $5, $6::numeric, $7::numeric, $8::numeric, $9::numeric, $10::bigint,
		$11, $12::numeric, $13, $14::numeric, $15, $16::jsonb, $17, $18) returning `+stopColumns,
		s.Wallet, t.AccountID, t.Book, t.MarketID, t.IsBuy, t.Amount, t.LimitPrice, t.MinFill, t.MaxFee, t.Deadline,
		t.MaxLevels, t.Nonce, s.Signature, s.TriggerPrice.String(), actData, actGrants, s.triggerSource(), s.KeepArmed)
	stop, err := scanStop(row)
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) && pgErr.Code == "23505" {
		return stop, errStopExists
	}
	return stop, err
}

func (p *pgStopStore) ArmedCount(ctx context.Context, wallet string) (int, error) {
	var n int
	err := p.pool.QueryRow(ctx, `select count(*) from custodian_stops where wallet = $1 and status in ('armed', 'firing')`, wallet).Scan(&n)
	return n, err
}

func (p *pgStopStore) ArmedTotal(ctx context.Context) (int, error) {
	var n int
	err := p.pool.QueryRow(ctx, `select count(*) from custodian_stops where status in ('armed', 'firing')`).Scan(&n)
	return n, err
}

func (p *pgStopStore) list(ctx context.Context, query string, args ...any) ([]custodianStop, error) {
	rows, err := p.pool.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []custodianStop
	for rows.Next() {
		stop, err := scanStop(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, stop)
	}
	return out, rows.Err()
}

func (p *pgStopStore) ListByWallet(ctx context.Context, wallet string, limit int) ([]custodianStop, error) {
	return p.list(ctx, `select `+stopColumns+` from custodian_stops where wallet = $1 order by created_at desc, id desc limit $2`, wallet, limit)
}

func (p *pgStopStore) Armed(ctx context.Context, limit int) ([]custodianStop, error) {
	return p.list(ctx, `select `+stopColumns+` from custodian_stops where status = 'armed' order by id limit $1`, limit)
}

func (p *pgStopStore) Claim(ctx context.Context, id int64) (bool, error) {
	tag, err := p.pool.Exec(ctx, `update custodian_stops set status = 'firing', attempts = attempts + 1,
		triggered_at = coalesce(triggered_at, now()), updated_at = now() where id = $1 and status = 'armed'`, id)
	return tag.RowsAffected() == 1, err
}

func (p *pgStopStore) Finish(ctx context.Context, id int64, status, txHash, lastError string) error {
	_, err := p.pool.Exec(ctx, `update custodian_stops set status = $2, tx_hash = coalesce(nullif($3, ''), tx_hash),
		last_error = nullif($4, ''), updated_at = now() where id = $1 and status in ('armed', 'firing')`, id, status, txHash, lastError)
	return err
}

func (p *pgStopStore) Rearm(ctx context.Context, id int64, lastError, txHash string) error {
	_, err := p.pool.Exec(ctx, `update custodian_stops set status = 'armed', last_error = $2,
		tx_hash = coalesce(nullif($3, ''), tx_hash), updated_at = now() where id = $1 and status = 'firing'`, id, lastError, txHash)
	return err
}

func (p *pgStopStore) RearmStale(ctx context.Context, olderThan time.Duration) (int64, error) {
	tag, err := p.pool.Exec(ctx, `update custodian_stops set status = 'armed', last_error = 'relay interrupted',
		updated_at = now() where status = 'firing' and updated_at < now() - $1::interval`, fmt.Sprintf("%d seconds", int(olderThan.Seconds())))
	return tag.RowsAffected(), err
}

// Cancel cancels the wallet's armed stop on (account, nonce). The refusal says why not when one exists but is not
// armed.
func (p *pgStopStore) Cancel(ctx context.Context, wallet, accountID, nonce string) (custodianStop, string, error) {
	stop, err := scanStop(p.pool.QueryRow(ctx, `update custodian_stops set status = 'cancelled', updated_at = now()
		where wallet = $1 and account_id = $2::numeric and nonce = $3::numeric and status = 'armed' returning `+stopColumns,
		wallet, accountID, nonce))
	if err == nil {
		return stop, "", nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return stop, "", err
	}
	var status string
	err = p.pool.QueryRow(ctx, `select status from custodian_stops where wallet = $1 and account_id = $2::numeric and nonce = $3::numeric`,
		wallet, accountID, nonce).Scan(&status)
	if errors.Is(err, pgx.ErrNoRows) {
		return stop, "no stop is held for this account and nonce", nil
	}
	if err != nil {
		return stop, "", err
	}
	if status == stopFiring {
		return stop, "the stop has triggered and is being relayed", nil
	}
	return stop, "the stop is already " + status, nil
}
