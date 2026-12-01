package api

import (
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"strings"

	"github.com/numofx/matching-backend/internal/ordersig"
)

// A stop as an `act` on a book: a reduce-only FillOrKill PlaceOrder the wallet signed when it opened the position.
// Unlike a custodian Take, an act leaves the book's grant on the series alone when it grants nothing there, so a
// stop that fires never wipes the cover of the account's resting orders. The series allowance the stop takes on is
// reserved when the position is opened (the app grants the opening size plus the stop's size on the closing side);
// the stop itself may grant only on deposit assets (the fee in cash), never on the series.

const (
	bookActionPlace     = 0
	bookOrderFillOrKill = 3
)

// bookPlaceOrder is OnchainBook.PlaceOrder, decoded from an act's data.
type bookPlaceOrder struct {
	MarketID   *big.Int
	AccountID  *big.Int
	IsBuy      bool
	Amount     *big.Int
	Price      *big.Int
	OrderType  uint64
	ReduceOnly bool
	MaxFee     *big.Int
	Deadline   *big.Int
	MaxLevels  uint64
}

// decodeBookPlace reads `abi.encode(uint8 action, bytes args)` with action Place and args `abi.encode(PlaceOrder)`,
// the layout OnchainBookOrders.onAct decodes. Anything else is refused.
func decodeBookPlace(data string) (bookPlaceOrder, error) {
	raw, err := hex.DecodeString(strings.TrimPrefix(strings.TrimSpace(data), "0x"))
	if err != nil {
		return bookPlaceOrder{}, errors.New("action.data must be hex")
	}
	word := func(b []byte, i int) (*big.Int, bool) {
		if len(b) < (i+1)*32 {
			return nil, false
		}
		return new(big.Int).SetBytes(b[i*32 : (i+1)*32]), true
	}
	action, ok := word(raw, 0)
	if !ok || action.Sign() != bookActionPlace {
		return bookPlaceOrder{}, errors.New("action.data must be a book Place")
	}
	offset, ok := word(raw, 1)
	if !ok || !offset.IsInt64() || offset.Int64()+32 > int64(len(raw)) {
		return bookPlaceOrder{}, errors.New("action.data: malformed")
	}
	length, ok := word(raw[offset.Int64():], 0)
	start := offset.Int64() + 32
	if !ok || !length.IsInt64() || start+length.Int64() > int64(len(raw)) {
		return bookPlaceOrder{}, errors.New("action.data: malformed")
	}
	args := raw[start : start+length.Int64()]
	// a tuple with a dynamic member (managerData) is encoded behind an offset
	tupleOffset, ok := word(args, 0)
	if !ok || !tupleOffset.IsInt64() || tupleOffset.Int64()+13*32 > int64(len(args)) {
		return bookPlaceOrder{}, errors.New("action.data: malformed PlaceOrder")
	}
	t := args[tupleOffset.Int64():]
	f := make([]*big.Int, 12)
	for i := range f {
		f[i], _ = word(t, i)
	}
	small := func(v *big.Int, bits int) (uint64, bool) { return v.Uint64(), v.BitLen() <= bits }
	orderType, okType := small(f[5], 8)
	maxLevels, okLevels := small(f[10], 16)
	if !okType || !okLevels || f[2].BitLen() > 1 || f[6].BitLen() > 1 || f[9].BitLen() > 64 {
		return bookPlaceOrder{}, errors.New("action.data: malformed PlaceOrder")
	}
	return bookPlaceOrder{
		MarketID: f[0], AccountID: f[1], IsBuy: f[2].Sign() == 1, Amount: f[3], Price: f[4], OrderType: orderType,
		ReduceOnly: f[6].Sign() == 1, MaxFee: f[8], Deadline: f[9], MaxLevels: maxLevels,
	}, nil
}

// validateAct checks an act stop: a reduce-only FillOrKill Place on a listed book for the signed account, granting
// nothing on the series, persisted, and returns the take-shaped row the watcher quotes and the store keeps.
func (svc *custodianStopService) validateAct(x *custodianAct) (custodianTake, error) {
	if !containsFold(svc.custodian.books, strings.TrimSpace(x.Module)) {
		return custodianTake{}, fmt.Errorf("module %s is not a book traded through the custodian", x.Module)
	}
	if len(strings.TrimPrefix(x.Data, "0x")) > 2*custodianActMaxDataBytes {
		return custodianTake{}, fmt.Errorf("action.data must be at most %d bytes", custodianActMaxDataBytes)
	}
	order, err := decodeBookPlace(x.Data)
	if err != nil {
		return custodianTake{}, err
	}
	account, err := parseUint256Decimal("action.account_id", x.AccountID)
	if err != nil {
		return custodianTake{}, err
	}
	if order.AccountID.Cmp(account) != 0 {
		return custodianTake{}, errors.New("the order's account is not the action's")
	}
	if !order.ReduceOnly || order.OrderType != bookOrderFillOrKill {
		return custodianTake{}, errors.New("a stop must be a reduce-only FillOrKill order")
	}
	if !x.Persist {
		return custodianTake{}, errors.New("a stop's act must persist: a call-only grant is refused on a persisted key")
	}
	if len(x.Grants) > custodianActMaxGrants {
		return custodianTake{}, fmt.Errorf("action.grants: at most %d", custodianActMaxGrants)
	}
	for _, g := range x.Grants {
		// a grant on the series would replace the cover of resting orders placed after the stop was signed
		if !containsFold(svc.custodian.assets, strings.TrimSpace(g.Asset)) {
			return custodianTake{}, fmt.Errorf("a stop may grant only on deposit assets (the fee), not %s", g.Asset)
		}
		for _, v := range []string{g.SubID, g.Positive, g.Negative} {
			if _, err := parseUint256Decimal("action.grants", v); err != nil {
				return custodianTake{}, err
			}
		}
	}
	deadline, err := parseUint256Decimal("action.deadline", x.Deadline)
	if err != nil {
		return custodianTake{}, err
	}
	if order.Deadline.Cmp(deadline) < 0 {
		return custodianTake{}, errors.New("the order's deadline must not end before the action's")
	}
	return custodianTake{
		AccountID: account.String(), Book: x.Module, MarketID: order.MarketID.String(), IsBuy: order.IsBuy,
		Amount: order.Amount.String(), LimitPrice: order.Price.String(), MinFill: order.Amount.String(),
		MaxFee: order.MaxFee.String(), Deadline: deadline.String(), MaxLevels: int(order.MaxLevels),
		ReduceOnly: true, Nonce: x.Nonce,
	}, nil
}

func (x custodianAct) typed() ordersig.CustodianAct {
	grants := make([]ordersig.CustodianGrant, 0, len(x.Grants))
	for _, g := range x.Grants {
		grants = append(grants, ordersig.CustodianGrant{Asset: g.Asset, SubID: g.SubID, Positive: g.Positive, Negative: g.Negative})
	}
	return ordersig.CustodianAct{
		AccountID: x.AccountID, Module: x.Module, Data: x.Data, Grants: grants, Persist: x.Persist, Nonce: x.Nonce,
		Deadline: x.Deadline,
	}
}
