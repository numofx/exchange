package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/numofx/matching-backend/internal/config"
)

// OFFCHAIN_ORDERS_CLOSED refuses a new order through the router before anything reads it, and leaves the other
// routes alone. Off, the same request reaches the order handler (which refuses the body on its own terms).
func TestOffchainOrdersClosedRefusesNewOrders(t *testing.T) {
	post := func(closed bool) *httptest.ResponseRecorder {
		server := &Server{cfg: config.Config{OffchainOrdersClosed: closed}}
		rec := httptest.NewRecorder()
		server.handleCreateOrder(rec, httptest.NewRequest(http.MethodPost, "/orders", strings.NewReader("not json")))
		return rec
	}
	rec := post(true)
	if rec.Code != http.StatusGone || !strings.Contains(rec.Body.String(), "offchain_orders_closed") || !strings.Contains(rec.Body.String(), "onchain-book") {
		t.Fatalf("closed: %d %s, want 410 offchain_orders_closed", rec.Code, rec.Body.String())
	}
	if rec := post(false); rec.Code != http.StatusBadRequest {
		t.Fatalf("open: %d %s, want the handler's own 400 for a bad body", rec.Code, rec.Body.String())
	}
}
