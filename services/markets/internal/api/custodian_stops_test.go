package api

import (
	"bytes"
	"context"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/numofx/matching-backend/internal/ordersig"
)

// The stop fixture is ordersig's custodian fixture (custodian_test.go): a reduce-only sell of 1 contract on market 2
// of book 0x22b2…0001, limit 0.00065, deadline 1798675200, nonce 7202612345678, signed with viem by anvil's second
// key 0x7099…79c8 for custodian 0x082e…062c on Base.
const (
	stopFixtureCustodian = "0x082e3ad31d198fe4e04bd7ade5320b380dfa062c"
	stopFixtureBook      = "0x22b2c34c00000000000000000000000000000001"
	stopFixtureWallet    = "0x70997970c51812dc3a010c7d01b50e0d17dc79c8"
	stopFixtureSig       = "0x12f5546d3acbf57b5a776dfa44cb8eca11923b4c59cd90ac20f33480e26c09773ca59ca7ae0d4682d244d9eb8892d4b7893ea3b38bc8ffae7264e57ec47910e91b"
	stopFixtureCancelSig = "0x0faf5cacebb73e37806a1ea35984940c1183abf2a2e30575c166675cf849f1174714b6378facf5b1180623ae2bed492957903021c3f9c47a5f8aa6c89a00fd921c"
	// trigger 0.00068 USDC per base: the limit 0.00065 is below it, as a sell stop's must be
	stopFixtureTrigger = "680000000000000"
)

func stopFixtureTake() custodianTake {
	return custodianTake{
		AccountID: "64", Book: "0x22B2c34c00000000000000000000000000000001", MarketID: "2", IsBuy: false,
		Amount: "1000000000000000000", LimitPrice: "650000000000000", MinFill: "1000000000000000000",
		MaxFee: "3000000000000000", Deadline: "1798675200", MaxLevels: 255, ReduceOnly: true, Nonce: "7202612345678",
	}
}

// ownerChain answers BookCustodian.accountOwner with one wallet for every account.
type ownerChain struct{ wallet string }

func (c ownerChain) ethCall(_ context.Context, _ string, data string) (string, error) {
	if !strings.HasPrefix(data, sigCustodianAccountOwner) {
		return "0x", nil
	}
	return "0x" + strings.Repeat("0", 24) + strings.TrimPrefix(c.wallet, "0x"), nil
}

type fakeQuoter struct {
	avg    string
	amount *big.Int // the size last quoted
}

func (q *fakeQuoter) quote(_ context.Context, _ bookMarket, _ bool, amount *big.Int, _ int64) (bookDepthLevel, error) {
	q.amount = amount
	if q.avg == "" {
		return bookDepthLevel{Filled: "0"}, nil
	}
	return bookDepthLevel{Filled: "1", AvgPrice: q.avg}, nil
}

// scriptedSubmitter answers each relay with the next scripted outcome and records what it was sent.
type scriptedSubmitter struct {
	mu       sync.Mutex
	outcomes []func() (json.RawMessage, error)
	sent     []custodianRequest
}

func (s *scriptedSubmitter) Submit(_ context.Context, req custodianRequest) (json.RawMessage, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sent = append(s.sent, req)
	next := s.outcomes[0]
	s.outcomes = s.outcomes[1:]
	return next()
}

func receipt(status string) func() (json.RawMessage, error) {
	return func() (json.RawMessage, error) {
		return json.RawMessage(`{"tx_hash":"0xabc","receipt_status":"` + status + `"}`), nil
	}
}

func revert(name string) func() (json.RawMessage, error) {
	return func() (json.RawMessage, error) {
		return nil, &executorWithdrawError{Status: http.StatusUnprocessableEntity, Message: "take would revert: " + name, Revert: name}
	}
}

// memStopStore is stopStore in memory, with the same conditional transitions as pgStopStore.
type memStopStore struct {
	mu    sync.Mutex
	stops []custodianStop
}

func (m *memStopStore) Insert(_ context.Context, s custodianStop) (custodianStop, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, x := range m.stops {
		if x.Wallet == s.Wallet && x.Take.Nonce == s.Take.Nonce {
			return s, errStopExists
		}
	}
	s.ID, s.Status = int64(len(m.stops)+1), stopArmed
	m.stops = append(m.stops, s)
	return s, nil
}
func (m *memStopStore) ArmedCount(context.Context, string) (int, error) { return 0, nil }
func (m *memStopStore) ArmedTotal(context.Context) (int, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	n := 0
	for _, s := range m.stops {
		if s.Status == stopArmed || s.Status == stopFiring {
			n++
		}
	}
	return n, nil
}
func (m *memStopStore) ListByWallet(context.Context, string, int) ([]custodianStop, error) {
	return m.stops, nil
}
func (m *memStopStore) Armed(context.Context, int) ([]custodianStop, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []custodianStop
	for _, s := range m.stops {
		if s.Status == stopArmed {
			out = append(out, s)
		}
	}
	return out, nil
}
func (m *memStopStore) set(id int64, from []string, f func(*custodianStop)) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := range m.stops {
		if m.stops[i].ID == id {
			for _, st := range from {
				if m.stops[i].Status == st {
					f(&m.stops[i])
					return true
				}
			}
		}
	}
	return false
}
func (m *memStopStore) Claim(_ context.Context, id int64) (bool, error) {
	return m.set(id, []string{stopArmed}, func(s *custodianStop) { s.Status = stopFiring; s.Attempts++ }), nil
}
func (m *memStopStore) Finish(_ context.Context, id int64, status, tx, reason string) error {
	m.set(id, []string{stopArmed, stopFiring}, func(s *custodianStop) {
		s.Status, s.LastError = status, reason
		if tx != "" {
			s.TxHash = tx
		}
	})
	return nil
}
func (m *memStopStore) Rearm(_ context.Context, id int64, reason, tx string) error {
	m.set(id, []string{stopFiring}, func(s *custodianStop) {
		s.Status, s.LastError = stopArmed, reason
		if tx != "" {
			s.TxHash = tx
		}
	})
	return nil
}
func (m *memStopStore) RearmStale(context.Context, time.Duration) (int64, error) { return 0, nil }
func (m *memStopStore) Cancel(context.Context, string, string, string) (custodianStop, string, error) {
	return custodianStop{}, "", nil
}

func watchFixture(t *testing.T, outcomes ...func() (json.RawMessage, error)) (*custodianStopService, *memStopStore, *fakeQuoter, *scriptedSubmitter) {
	t.Helper()
	store := &memStopStore{}
	quoter := &fakeQuoter{}
	submitter := &scriptedSubmitter{outcomes: outcomes}
	trigger, _ := new(big.Int).SetString(stopFixtureTrigger, 10)
	if _, err := store.Insert(context.Background(), custodianStop{Wallet: stopFixtureWallet, Take: normalizedTake(stopFixtureTake()), Signature: stopFixtureSig, TriggerPrice: trigger}); err != nil {
		t.Fatal(err)
	}
	svc := &custodianStopService{
		custodian: &custodianService{address: stopFixtureCustodian, books: []string{stopFixtureBook}, submitter: submitter},
		chainID:   "8453", store: store, quoter: quoter,
		now: func() time.Time { return time.Unix(1764600000, 0) },
	}
	return svc, store, quoter, submitter
}

func TestStopWatcherFiresOnlyOnceTheBookCrossesTheTrigger(t *testing.T) {
	svc, store, quoter, submitter := watchFixture(t, receipt("success"))
	ctx := context.Background()

	quoter.avg = "" // no bids: nothing to fill, nothing fired
	svc.tick(ctx)
	quoter.avg = "0.000681" // above the trigger: not yet
	svc.tick(ctx)
	if len(submitter.sent) != 0 || store.stops[0].Status != stopArmed {
		t.Fatalf("fired before the trigger: sent %d, status %s", len(submitter.sent), store.stops[0].Status)
	}

	quoter.avg = "0.00068" // at the trigger
	svc.tick(ctx)
	if len(submitter.sent) != 1 {
		t.Fatalf("sent %d relays at the trigger, want 1", len(submitter.sent))
	}
	sent := submitter.sent[0]
	if sent.Call != "take" || sent.Signature != stopFixtureSig || !sent.Take.ReduceOnly || sent.Take.LimitPrice != "650000000000000" || sent.Take.Book != stopFixtureBook {
		t.Fatalf("relayed %+v %+v, want the signed take unchanged", sent, sent.Take)
	}
	if s := store.stops[0]; s.Status != stopFilled || s.TxHash != "0xabc" {
		t.Fatalf("after a landed relay: %s %q", s.Status, s.TxHash)
	}
	svc.tick(ctx) // filled: never sent again
	if len(submitter.sent) != 1 {
		t.Fatalf("a filled stop was relayed again")
	}
}

func TestStopWatcherRetriesAThinBookAndStopsOnTerminalReverts(t *testing.T) {
	svc, store, quoter, submitter := watchFixture(t, revert("OB_BelowMinFill"), revert("BC_NotReducing"))
	ctx := context.Background()
	quoter.avg = "0.0006"

	svc.tick(ctx)
	if s := store.stops[0]; s.Status != stopArmed || s.LastError != "OB_BelowMinFill" {
		t.Fatalf("a thin book at the limit must leave the stop armed: %s %q", s.Status, s.LastError)
	}
	svc.tick(ctx)
	if s := store.stops[0]; s.Status != stopClosed {
		t.Fatalf("nothing left to reduce must close the stop, got %s", s.Status)
	}
	svc.tick(ctx)
	if len(submitter.sent) != 2 {
		t.Fatalf("relayed %d times, want 2", len(submitter.sent))
	}
}

func TestStopWatcherRecordsATimedOutRelayAsTheFillWhenItsNonceIsSpent(t *testing.T) {
	svc, store, quoter, _ := watchFixture(t, func() (json.RawMessage, error) {
		return json.RawMessage(`{"tx_hash":"0xsent","receipt_status":"timeout"}`), nil
	}, revert("BC_NonceUsed"))
	ctx := context.Background()
	quoter.avg = "0.0006"

	svc.tick(ctx)
	if s := store.stops[0]; s.Status != stopArmed || s.TxHash != "0xsent" {
		t.Fatalf("an unseen receipt must re-arm with its hash: %s %q", s.Status, s.TxHash)
	}
	svc.tick(ctx)
	if s := store.stops[0]; s.Status != stopFilled || s.TxHash != "0xsent" {
		t.Fatalf("BC_NonceUsed after a sent relay is that relay's fill: %s %q", s.Status, s.TxHash)
	}
}

func TestStopWatcherExpiresAStopPastItsDeadline(t *testing.T) {
	svc, store, quoter, submitter := watchFixture(t)
	svc.now = func() time.Time { return time.Unix(1798675200, 0) }
	quoter.avg = "0.0006"
	svc.tick(context.Background())
	if store.stops[0].Status != stopExpired || len(submitter.sent) != 0 {
		t.Fatalf("status %s, sent %d", store.stops[0].Status, len(submitter.sent))
	}
}

// eoaRPC answers eth_getCode with no code: every signer is an EOA, so a signature that does not recover is invalid.
var eoaRPC = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
	_, _ = w.Write([]byte(`{"jsonrpc":"2.0","id":1,"result":"0x"}`))
}))

func stopServer(store stopStore, now time.Time) *Server {
	svc := &custodianStopService{
		custodian: &custodianService{
			address: stopFixtureCustodian, books: []string{stopFixtureBook}, assets: []string{testCash},
			chain:   ownerChain{wallet: stopFixtureWallet},
			limiter: newWithdrawalLimiter(custodianCallsPerWalletPerMinute), now: func() time.Time { return now },
		},
		chainID: "8453", store: store, verifier: ordersig.NewVerifier("8453", stopFixtureCustodian, eoaRPC.URL), quoter: &fakeQuoter{},
		now: func() time.Time { return now },
	}
	return &Server{custodianStops: svc}
}

func postStop(t *testing.T, server *Server, take custodianTake, trigger, sig string) *httptest.ResponseRecorder {
	t.Helper()
	return postStopRequest(t, server, custodianStopRequest{Take: &take, Signature: sig, TriggerPrice: trigger})
}

func postStopRequest(t *testing.T, server *Server, req custodianStopRequest) *httptest.ResponseRecorder {
	t.Helper()
	body, _ := json.Marshal(req)
	rec := httptest.NewRecorder()
	server.handleCustodianStops(rec, httptest.NewRequest(http.MethodPost, "/custodian/stops", bytes.NewReader(body)))
	return rec
}

func TestPostStopRefusesWhatCouldNotOrShouldNotBeHeld(t *testing.T) {
	// 2026-12-01: the fixture's deadline is 30 days away
	server := stopServer(&memStopStore{}, time.Unix(1796083200, 0))
	cases := map[string]func(*custodianTake, *string, *string){
		"reduce-only":          func(t *custodianTake, _, _ *string) { t.ReduceOnly = false },
		"not traded":           func(t *custodianTake, _, _ *string) { t.Book = "0x00000000000000000000000000000000000000ba" },
		"at or beyond trigger": func(_ *custodianTake, trig, _ *string) { *trig = "640000000000000" },
		"120 days":             func(t *custodianTake, _, _ *string) { t.Deadline = "1806451201" },
		"5m0s":                 func(t *custodianTake, _, _ *string) { t.Deadline = "1796083300" },
		// a field changed after signing: the signature no longer recovers to the wallet
		"wallet's": func(t *custodianTake, _, _ *string) { t.Amount = "2000000000000000000" },
		"hex":      func(_ *custodianTake, _, sig *string) { *sig = "0x1234" },
	}
	for want, mutate := range cases {
		take, trigger, sig := stopFixtureTake(), stopFixtureTrigger, stopFixtureSig
		mutate(&take, &trigger, &sig)
		rec := postStop(t, server, take, trigger, sig)
		if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), want) {
			t.Errorf("%s: %d %s", want, rec.Code, rec.Body.String())
		}
	}
}

func TestPostStopArmsAWalletSignedStop(t *testing.T) {
	store := &memStopStore{}
	server := stopServer(store, time.Unix(1796083200, 0))
	rec := postStop(t, server, stopFixtureTake(), stopFixtureTrigger, stopFixtureSig)
	if rec.Code != http.StatusOK {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	var view stopView
	_ = json.Unmarshal(rec.Body.Bytes(), &view)
	if view.Status != stopArmed || view.TriggerPrice != "0.00068" || view.LimitPrice != "0.00065" || view.Side != "sell" || view.Amount != "1" {
		t.Fatalf("view %+v", view)
	}
	if store.stops[0].Wallet != stopFixtureWallet || store.stops[0].Take.Book != stopFixtureBook {
		t.Fatalf("stored %+v", store.stops[0])
	}
	if strings.Contains(rec.Body.String(), strings.TrimPrefix(stopFixtureSig, "0x")) {
		t.Fatal("the signature was echoed")
	}
	if again := postStop(t, server, stopFixtureTake(), stopFixtureTrigger, stopFixtureSig); again.Code != http.StatusConflict {
		t.Fatalf("the same nonce twice: %d", again.Code)
	}
}

func TestDecimalToWeiInvertsBookWeiToDecimal(t *testing.T) {
	for _, s := range []string{"0.00068", "1", "1460.5", "0.000000000000000001"} {
		w, ok := decimalToWei(s)
		if !ok || bookWeiToDecimal(w) != s {
			t.Errorf("%s -> %v -> %s", s, w, bookWeiToDecimal(w))
		}
	}
}

// The store's transitions against Postgres: a stop is claimed by one watcher only, a cancel takes only an armed stop,
// and the wallet sees its stops.
func TestPgStopStoreTransitions(t *testing.T) {
	pool := openTestPool(t)
	ctx := context.Background()
	wsApplyMigrations(ctx, t, pool)
	if _, err := pool.Exec(ctx, `delete from custodian_stops`); err != nil {
		t.Fatal(err)
	}
	store := &pgStopStore{pool: pool}
	trigger, _ := new(big.Int).SetString(stopFixtureTrigger, 10)
	stop, err := store.Insert(ctx, custodianStop{Wallet: stopFixtureWallet, Take: normalizedTake(stopFixtureTake()), Signature: stopFixtureSig, TriggerPrice: trigger})
	if err != nil {
		t.Fatal(err)
	}
	if stop.Status != stopArmed || stop.TriggerPrice.Cmp(trigger) != 0 || !stop.Take.ReduceOnly || stop.Take.MaxLevels != 255 {
		t.Fatalf("inserted %+v", stop)
	}
	if stop.triggerSource() != stopTriggerBook || stop.KeepArmed {
		t.Fatalf("a stop armed without a source or keep_armed is a book stop that closes when flat: %+v", stop)
	}
	standing, err := store.Insert(ctx, custodianStop{Wallet: stopFixtureWallet, Take: func() custodianTake {
		t := normalizedTake(stopFixtureTake())
		t.Nonce = "7202612345679"
		return t
	}(), Signature: stopFixtureSig, TriggerPrice: trigger, TriggerSource: stopTriggerMark, KeepArmed: true})
	if err != nil || standing.TriggerSource != stopTriggerMark || !standing.KeepArmed {
		t.Fatalf("a mark-triggered standing stop: %+v %v", standing, err)
	}
	if total, err := store.ArmedTotal(ctx); err != nil || total != 2 {
		t.Fatalf("armed total %d %v", total, err)
	}
	if _, err := pool.Exec(ctx, `delete from custodian_stops where id = $1`, standing.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := store.Insert(ctx, custodianStop{Wallet: stopFixtureWallet, Take: normalizedTake(stopFixtureTake()), Signature: stopFixtureSig, TriggerPrice: trigger}); err != errStopExists {
		t.Fatalf("a second stop on one nonce: %v", err)
	}

	var claims sync.WaitGroup
	won := make(chan bool, 8)
	for range 8 {
		claims.Add(1)
		go func() { defer claims.Done(); ok, _ := store.Claim(ctx, stop.ID); won <- ok }()
	}
	claims.Wait()
	close(won)
	winners := 0
	for ok := range won {
		if ok {
			winners++
		}
	}
	if winners != 1 {
		t.Fatalf("%d watchers claimed one stop", winners)
	}
	if _, refusal, err := store.Cancel(ctx, stopFixtureWallet, "64", "7202612345678"); err != nil || !strings.Contains(refusal, "being relayed") {
		t.Fatalf("cancel while firing: %q %v", refusal, err)
	}
	if err := store.Rearm(ctx, stop.ID, "OB_BelowMinFill", "0xsent"); err != nil {
		t.Fatal(err)
	}
	cancelled, refusal, err := store.Cancel(ctx, stopFixtureWallet, "64", "7202612345678")
	if err != nil || refusal != "" || cancelled.Status != stopCancelled || cancelled.TxHash != "0xsent" || cancelled.Attempts != 1 {
		t.Fatalf("cancel when armed: %+v %q %v", cancelled, refusal, err)
	}
	if _, refusal, _ := store.Cancel(ctx, stopFixtureWallet, "64", "7202612345678"); !strings.Contains(refusal, "already cancelled") {
		t.Fatalf("cancelling twice: %q", refusal)
	}
	armed, _ := store.Armed(ctx, 10)
	listed, _ := store.ListByWallet(ctx, stopFixtureWallet, 10)
	if len(armed) != 0 || len(listed) != 1 {
		t.Fatalf("armed %d listed %d", len(armed), len(listed))
	}
}

// The cancel endpoint takes the wallet's signed CancelStop, and refuses anyone else's.
func TestCancelStopNeedsTheWalletsSignature(t *testing.T) {
	pool := openTestPool(t)
	ctx := context.Background()
	wsApplyMigrations(ctx, t, pool)
	if _, err := pool.Exec(ctx, `delete from custodian_stops`); err != nil {
		t.Fatal(err)
	}
	// the cancel fixture's deadline is 1764600000; its take's 1798675200 is past 120 days from then, so the stop
	// is inserted directly
	store := &pgStopStore{pool: pool}
	trigger, _ := new(big.Int).SetString(stopFixtureTrigger, 10)
	if _, err := store.Insert(ctx, custodianStop{Wallet: stopFixtureWallet, Take: normalizedTake(stopFixtureTake()), Signature: stopFixtureSig, TriggerPrice: trigger}); err != nil {
		t.Fatal(err)
	}
	server := stopServer(store, time.Unix(1764600000-60, 0))
	cancel := func(sig string) *httptest.ResponseRecorder {
		body, _ := json.Marshal(custodianStopCancelRequest{AccountID: "64", Nonce: "7202612345678", Deadline: "1764600000", Signature: sig})
		rec := httptest.NewRecorder()
		server.handleCustodianStopCancel(rec, httptest.NewRequest(http.MethodPost, "/custodian/stops/cancel", bytes.NewReader(body)))
		return rec
	}
	if rec := cancel(stopFixtureSig); rec.Code != http.StatusBadRequest { // the take's signature, not a cancel's
		t.Fatalf("a signature over another message cancelled the stop: %d %s", rec.Code, rec.Body.String())
	}
	if rec := cancel(stopFixtureCancelSig); rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"status":"cancelled"`) {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
}

// The act stop fixture: the same reduce-only sell of 1 contract at limit 0.00065 as stopFixtureTake, as an act on the
// book (a FillOrKill PlaceOrder, self-trade CancelResting), granting only the fee in cash, nonce 7202612345679,
// signed with viem by anvil's second key.
const (
	stopFixtureActData = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000000000001e000000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000de0b6b3a764000000000000000000000000000000000000000000000000000000024f2beb1aa000000000000000000000000000000000000000000000000000000000000000000300000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000aa87bee538000000000000000000000000000000000000000000000000000000000006b359b0000000000000000000000000000000000000000000000000000000000000000ff000000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000001a00000000000000000000000000000000000000000000000000000000000000000"
	stopFixtureActSig  = "0xd88f675a25676e941e2c494bda64c16b33198ab320f126cab397525103edd4713254714d7c92d79e8c9cbf80cfa1b4283ca941550e88bca4d7ddcccdc880384c1c"
)

func stopFixtureAct() custodianAct {
	return custodianAct{
		AccountID: "64", Module: "0x22B2c34c00000000000000000000000000000001", Data: stopFixtureActData,
		Grants:  []custodianGrant{{Asset: "0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272", SubID: "0", Positive: "0", Negative: "3000000000000000"}},
		Persist: true, Nonce: "7202612345679", Deadline: "1798675200",
	}
}

func postActStop(t *testing.T, server *Server, act custodianAct, sig string) *httptest.ResponseRecorder {
	t.Helper()
	body, _ := json.Marshal(custodianStopRequest{Action: &act, Signature: sig, TriggerPrice: stopFixtureTrigger})
	rec := httptest.NewRecorder()
	server.handleCustodianStops(rec, httptest.NewRequest(http.MethodPost, "/custodian/stops", bytes.NewReader(body)))
	return rec
}

func TestDecodeBookPlaceReadsTheSignedOrder(t *testing.T) {
	o, err := decodeBookPlace(stopFixtureActData)
	if err != nil {
		t.Fatal(err)
	}
	if o.MarketID.String() != "2" || o.AccountID.String() != "64" || o.IsBuy || o.Amount.String() != "1000000000000000000" ||
		o.Price.String() != "650000000000000" || o.OrderType != bookOrderFillOrKill || !o.ReduceOnly ||
		o.MaxFee.String() != "3000000000000000" || o.Deadline.String() != "1798675200" || o.MaxLevels != 255 {
		t.Fatalf("decoded %+v", o)
	}
	for _, bad := range []string{"0x", "0x12", stopFixtureActData[:200], "0x" + strings.Repeat("0", 63) + "1" + stopFixtureActData[66:]} {
		if _, err := decodeBookPlace(bad); err == nil {
			t.Errorf("decoded %.20s…", bad)
		}
	}
}

// A stop held as an act is armed like a take, stored with its act, and relayed as the act, unchanged.
func TestAnActStopIsArmedAndRelayedAsTheAct(t *testing.T) {
	store := &memStopStore{}
	server := stopServer(store, time.Unix(1796083200, 0))
	rec := postActStop(t, server, stopFixtureAct(), stopFixtureActSig)
	if rec.Code != http.StatusOK {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	var view stopView
	_ = json.Unmarshal(rec.Body.Bytes(), &view)
	if view.Side != "sell" || view.Amount != "1" || view.LimitPrice != "0.00065" || view.TriggerPrice != "0.00068" {
		t.Fatalf("view %+v", view)
	}
	stored := store.stops[0]
	if stored.Act == nil || stored.Act.Data != stopFixtureActData || stored.Take.Nonce != "7202612345679" || stored.Take.Book != stopFixtureBook {
		t.Fatalf("stored %+v", stored)
	}

	// fired: the act goes to the executor as signed
	svc := server.custodianStops
	sub := &scriptedSubmitter{outcomes: []func() (json.RawMessage, error){receipt("success")}}
	svc.custodian.submitter = sub
	svc.quoter = &fakeQuoter{avg: "0.00067"}
	svc.tick(context.Background())
	if len(sub.sent) != 1 {
		t.Fatalf("relayed %d", len(sub.sent))
	}
	sent := sub.sent[0]
	if sent.Call != "act" || sent.Take != nil || sent.Action == nil || sent.Action.Data != stopFixtureActData ||
		!sent.Action.Persist || len(sent.Action.Grants) != 1 || sent.Signature != stopFixtureActSig {
		t.Fatalf("relayed %+v", sent)
	}
	digest, _ := ordersig.CustodianActDigest("8453", stopFixtureCustodian, sent.Action.typed())
	want, _ := ordersig.CustodianActDigest("8453", stopFixtureCustodian, stopFixtureAct().typed())
	if !bytes.Equal(digest, want) {
		t.Fatal("the relayed act is not the act the wallet signed")
	}
}

func TestAnActStopThatCouldCoverOrWipeTheSeriesIsRefused(t *testing.T) {
	server := stopServer(&memStopStore{}, time.Unix(1796083200, 0))
	cases := map[string]func(*custodianAct, *string){
		// a grant on the series future would replace resting orders' cover
		"deposit assets": func(a *custodianAct, _ *string) {
			a.Grants = append(a.Grants, custodianGrant{Asset: "0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75", SubID: "1798725600", Positive: "0", Negative: "1"})
		},
		"must persist":      func(a *custodianAct, _ *string) { a.Persist = false },
		"not a book traded": func(a *custodianAct, _ *string) { a.Module = "0x00000000000000000000000000000000000000ba" },
		"account":           func(a *custodianAct, _ *string) { a.AccountID = "65" },
		"book Place":        func(a *custodianAct, _ *string) { a.Data = "0x" + strings.Repeat("0", 63) + "1" + a.Data[66:] },
		"wallet's":          func(a *custodianAct, _ *string) { a.Nonce = "1" },
		"not both":          nil,
	}
	for want, mutate := range cases {
		act, sig := stopFixtureAct(), stopFixtureActSig
		var rec *httptest.ResponseRecorder
		if mutate == nil {
			take := stopFixtureTake()
			body, _ := json.Marshal(custodianStopRequest{Take: &take, Action: &act, Signature: sig, TriggerPrice: stopFixtureTrigger})
			rec = httptest.NewRecorder()
			server.handleCustodianStops(rec, httptest.NewRequest(http.MethodPost, "/custodian/stops", bytes.NewReader(body)))
		} else {
			mutate(&act, &sig)
			rec = postActStop(t, server, act, sig)
		}
		if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), want) {
			t.Errorf("%s: %d %s", want, rec.Code, rec.Body.String())
		}
	}
}

// An act stop survives the store: its data and grants come back as signed, so the relay sends the signed act.
func TestPgStopStoreKeepsAnActStopsAct(t *testing.T) {
	pool := openTestPool(t)
	ctx := context.Background()
	wsApplyMigrations(ctx, t, pool)
	if _, err := pool.Exec(ctx, `delete from custodian_stops`); err != nil {
		t.Fatal(err)
	}
	store := &pgStopStore{pool: pool}
	trigger, _ := new(big.Int).SetString(stopFixtureTrigger, 10)
	act := stopFixtureAct()
	server := stopServer(store, time.Unix(1796083200, 0))
	take, err := server.custodianStops.validateAct(&act)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := store.Insert(ctx, custodianStop{Wallet: stopFixtureWallet, Take: normalizedTake(take), Act: &act, Signature: stopFixtureActSig, TriggerPrice: trigger}); err != nil {
		t.Fatal(err)
	}
	armed, err := store.Armed(ctx, 10)
	if err != nil || len(armed) != 1 || armed[0].Act == nil {
		t.Fatalf("armed %+v %v", armed, err)
	}
	got, _ := ordersig.CustodianActDigest("8453", stopFixtureCustodian, armed[0].Act.typed())
	want, _ := ordersig.CustodianActDigest("8453", stopFixtureCustodian, act.typed())
	if !bytes.Equal(got, want) {
		t.Fatalf("stored act %+v is not the signed one", armed[0].Act)
	}
	// a take stop reads back with no act
	if _, err := store.Insert(ctx, custodianStop{Wallet: stopFixtureWallet, Take: normalizedTake(stopFixtureTake()), Signature: stopFixtureSig, TriggerPrice: trigger}); err != nil {
		t.Fatal(err)
	}
	all, _ := store.Armed(ctx, 10)
	if len(all) != 2 || all[1].Act != nil {
		t.Fatalf("the take stop gained an act: %+v", all[1])
	}
}

// fakeSeries is stopSeries with a scripted position and index and mark.
type fakeSeries struct {
	pos, index, mark *big.Int
	err              error
}

func (f *fakeSeries) position(context.Context, bookMarket, *big.Int) (*big.Int, error) {
	if f.err != nil {
		return nil, f.err
	}
	return new(big.Int).Set(f.pos), nil
}

func (f *fakeSeries) reference(_ context.Context, _ bookMarket, source string) (*big.Int, error) {
	if source == stopTriggerIndex {
		return f.index, nil
	}
	return f.mark, nil
}

func wei(s string) *big.Int { n, _ := decimalToWei(s); return n }

// seriesFixture is watchFixture with a series reader and the stop's trigger source and keep_armed set.
func seriesFixture(t *testing.T, source string, keepArmed bool, series *fakeSeries, outcomes ...func() (json.RawMessage, error)) (*custodianStopService, *memStopStore, *fakeQuoter, *scriptedSubmitter) {
	t.Helper()
	svc, store, quoter, submitter := watchFixture(t, outcomes...)
	svc.series = series
	store.stops[0].TriggerSource, store.stops[0].KeepArmed = source, keepArmed
	return svc, store, quoter, submitter
}

func TestAnIndexOrMarkStopFiresOnItsReferenceAndIgnoresTheBook(t *testing.T) {
	for _, source := range []string{stopTriggerIndex, stopTriggerMark} {
		series := &fakeSeries{pos: wei("1"), index: wei("0.0007"), mark: wei("0.0007")}
		svc, store, quoter, submitter := seriesFixture(t, source, false, series, receipt("success"))
		ctx := context.Background()

		quoter.avg = "0.0005" // one print far through the trigger: a book stop would fire here
		svc.tick(ctx)
		if len(submitter.sent) != 0 {
			t.Fatalf("%s: fired on the book", source)
		}
		other := map[string]**big.Int{stopTriggerIndex: &series.mark, stopTriggerMark: &series.index}[source]
		*other = wei("0.0006") // the other reference crossing does not fire it
		svc.tick(ctx)
		if len(submitter.sent) != 0 {
			t.Fatalf("%s: fired on the other reference", source)
		}
		own := map[string]**big.Int{stopTriggerIndex: &series.index, stopTriggerMark: &series.mark}[source]
		*own = wei("0.00068") // at the trigger
		svc.tick(ctx)
		if len(submitter.sent) != 1 || store.stops[0].Status != stopFilled {
			t.Fatalf("%s: sent %d, status %s", source, len(submitter.sent), store.stops[0].Status)
		}
	}
}

func TestABookStopIsQuotedOnWhatItWouldCloseNow(t *testing.T) {
	// signed for 1 contract; the position is 0.25 long, so the book is read for 0.25
	svc, _, quoter, _ := seriesFixture(t, stopTriggerBook, false, &fakeSeries{pos: wei("0.25")})
	quoter.avg = "0.000681"
	svc.tick(context.Background())
	if quoter.amount == nil || quoter.amount.Cmp(wei("0.25")) != 0 {
		t.Fatalf("quoted %v, want the position 0.25", quoter.amount)
	}
}

func TestAStandingStopWaitsWhileFlatAndFiresOnceThereIsAPosition(t *testing.T) {
	series := &fakeSeries{pos: new(big.Int), mark: wei("0.0006")}
	svc, store, _, submitter := seriesFixture(t, stopTriggerMark, true, series,
		revert("BC_NotReducing"), receipt("success"))
	ctx := context.Background()

	svc.tick(ctx) // flat, the trigger crossed: nothing to close, nothing sent, still armed
	series.pos = new(big.Int).Neg(wei("2"))
	svc.tick(ctx) // short: a sell stop has nothing to close either
	if len(submitter.sent) != 0 || store.stops[0].Status != stopArmed {
		t.Fatalf("a standing stop with nothing on its side: sent %d, status %s", len(submitter.sent), store.stops[0].Status)
	}

	series.pos = wei("3") // long, larger than the 1 signed: the chain cuts it, and the stop still fires
	svc.tick(ctx)         // the position closed under the relay: BC_NotReducing keeps a standing stop armed
	if s := store.stops[0]; s.Status != stopArmed || s.LastError != "BC_NotReducing" {
		t.Fatalf("a standing stop that raced a close must stay armed: %s %q", s.Status, s.LastError)
	}
	svc.tick(ctx)
	if len(submitter.sent) != 2 || store.stops[0].Status != stopFilled {
		t.Fatalf("sent %d, status %s", len(submitter.sent), store.stops[0].Status)
	}
	if sent := submitter.sent[1]; sent.Signature != stopFixtureSig || sent.Take.Amount != "1000000000000000000" {
		t.Fatalf("relayed %+v: the signed stop must go out unchanged", sent.Take)
	}
}

func TestAStopThatIsNotStandingStillClosesOnlyOnTheChainsWord(t *testing.T) {
	// a flat read is not trusted (a node behind the chain): the stop fires at its trigger and BC_NotReducing closes it
	svc, store, quoter, submitter := seriesFixture(t, stopTriggerBook, false, &fakeSeries{pos: new(big.Int)}, revert("BC_NotReducing"))
	quoter.avg = "0.0006"
	svc.tick(context.Background())
	if len(submitter.sent) != 1 || store.stops[0].Status != stopClosed {
		t.Fatalf("sent %d, status %s", len(submitter.sent), store.stops[0].Status)
	}
	if quoter.amount.Cmp(wei("1")) != 0 {
		t.Fatalf("quoted %v, want the signed 1 when flat", quoter.amount)
	}
}

func TestAStopWhosePositionCannotBeReadIsLeftForTheNextTick(t *testing.T) {
	svc, store, quoter, submitter := seriesFixture(t, stopTriggerBook, true, &fakeSeries{err: errIndexUnreadable})
	quoter.avg = "0.0006"
	svc.tick(context.Background())
	if len(submitter.sent) != 0 || store.stops[0].Status != stopArmed {
		t.Fatalf("sent %d, status %s", len(submitter.sent), store.stops[0].Status)
	}
}

var errIndexUnreadable = &executorWithdrawError{Message: "rpc down"}

func TestPostStopTakesATriggerSourceAndKeepArmed(t *testing.T) {
	store := &memStopStore{}
	server := stopServer(store, time.Unix(1796083200, 0))
	take := stopFixtureTake()
	if rec := postStopRequest(t, server, custodianStopRequest{Take: &take, Signature: stopFixtureSig, TriggerPrice: stopFixtureTrigger, TriggerSource: "last"}); rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "trigger_source") {
		t.Fatalf("an unknown source: %d %s", rec.Code, rec.Body.String())
	}
	if rec := postStopRequest(t, server, custodianStopRequest{Take: &take, Signature: stopFixtureSig, TriggerPrice: stopFixtureTrigger, TriggerSource: "index"}); rec.Code != http.StatusBadRequest {
		t.Fatalf("an index stop with no series reader must be refused: %d", rec.Code)
	}
	server.custodianStops.series = &fakeSeries{}
	rec := postStopRequest(t, server, custodianStopRequest{Take: &take, Signature: stopFixtureSig, TriggerPrice: stopFixtureTrigger, TriggerSource: "Mark", KeepArmed: true})
	if rec.Code != http.StatusOK {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	var view stopView
	_ = json.Unmarshal(rec.Body.Bytes(), &view)
	if view.TriggerSource != stopTriggerMark || !view.KeepArmed || store.stops[0].TriggerSource != stopTriggerMark || !store.stops[0].KeepArmed {
		t.Fatalf("view %+v stored %+v", view, store.stops[0])
	}
}

func TestStopsHealthIsOkOnlyWhileTheWatcherCompletesPasses(t *testing.T) {
	now := time.Unix(1796083200, 0)
	store := &memStopStore{}
	server := stopServer(store, now)
	read := func() (int, stopHealth) { return readStopsHealth(t, server) }
	if code, h := read(); code != http.StatusServiceUnavailable || h.Status != "stale" {
		t.Fatalf("before any pass: %d %+v", code, h)
	}
	server.custodianStops.tick(context.Background())
	if code, h := read(); code != http.StatusOK || h.Status != "ok" || h.Armed == nil || *h.Armed != 0 || h.LastTickAt == nil {
		t.Fatalf("after a pass: %d %+v", code, h)
	}
	server.custodianStops.now = func() time.Time { return now.Add(stopHealthStaleAfter + time.Second) }
	if code, h := read(); code != http.StatusServiceUnavailable || h.Status != "stale" {
		t.Fatalf("a pass older than %s: %d %+v", stopHealthStaleAfter, code, h)
	}
	if code, h := readStopsHealth(t, &Server{}); code != http.StatusServiceUnavailable || h.Status != "off" {
		t.Fatalf("stops off: %d %+v", code, h)
	}
}

func readStopsHealth(t *testing.T, server *Server) (int, stopHealth) {
	t.Helper()
	rec := httptest.NewRecorder()
	server.handleCustodianStopsHealth(rec, httptest.NewRequest(http.MethodGet, "/custodian/stops/health", nil))
	var h stopHealth
	_ = json.Unmarshal(rec.Body.Bytes(), &h)
	return rec.Code, h
}
