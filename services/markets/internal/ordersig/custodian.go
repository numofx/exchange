package ordersig

import (
	"context"
	"encoding/hex"
	"fmt"
	"math/big"
	"strings"

	"golang.org/x/crypto/sha3"
)

// BookCustodian's typed data (contracts/risk-core/src/periphery/BookCustodian.sol): EIP712("NumoBookCustodian", "1")
// and TAKE_TYPEHASH, byte for byte. A stop loss is a Take the wallet signed in advance; the venue checks its signature
// when it is registered so a stop that could never be relayed is refused then, not discovered at its trigger.
const (
	custodianDomainName    = "NumoBookCustodian"
	custodianDomainVersion = "1"

	custodianTakeTypeString = "Take(uint256 accountId,address book,uint256 marketId,bool isBuy,uint256 amount," +
		"uint256 limitPrice,uint256 minFill,uint256 maxFee,uint64 deadline,uint16 maxLevels,bool reduceOnly,uint256 nonce)"

	// cancelStopTypeString is this venue's own type, never a contract's: the wallet's off-chain cancel of a stop the
	// venue holds, by the stop take's nonce. Signed against the custodian's domain, it binds to one chain and one
	// custodian; BookCustodian has no CancelStop typehash, so it can authorize nothing on chain. Burning the nonce
	// on chain (BookCustodian.cancelNonce) is the cancel that does not rely on the venue.
	cancelStopTypeString = "CancelStop(uint256 accountId,uint256 nonce,uint64 deadline)"
)

// CustodianTake mirrors BookCustodian.Take. Numbers are base-10 strings, addresses hex.
type CustodianTake struct {
	AccountID  string
	Book       string
	MarketID   string
	IsBuy      bool
	Amount     string
	LimitPrice string
	MinFill    string
	MaxFee     string
	Deadline   string
	MaxLevels  int
	ReduceOnly bool
	Nonce      string
}

// CancelStop is the wallet's cancel of a held stop.
type CancelStop struct {
	AccountID string
	Nonce     string
	Deadline  string
}

// CustodianTakeDigest is the digest BookCustodian._verify checks a Take's signature against.
func CustodianTakeDigest(chainID, custodian string, t CustodianTake) ([]byte, error) {
	words := make([][]byte, 0, 13)
	words = append(words, keccak([]byte(custodianTakeTypeString)))
	for _, f := range []struct {
		name, value string
		address     bool
	}{
		{"accountId", t.AccountID, false}, {"book", t.Book, true}, {"marketId", t.MarketID, false},
	} {
		w, err := encodeField(f.value, f.address)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", f.name, err)
		}
		words = append(words, w)
	}
	words = append(words, encodeBool(t.IsBuy))
	for _, f := range []struct{ name, value string }{
		{"amount", t.Amount}, {"limitPrice", t.LimitPrice}, {"minFill", t.MinFill}, {"maxFee", t.MaxFee},
		{"deadline", t.Deadline}, {"maxLevels", fmt.Sprint(t.MaxLevels)},
	} {
		w, err := encodeUint(f.value)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", f.name, err)
		}
		words = append(words, w)
	}
	words = append(words, encodeBool(t.ReduceOnly))
	nonce, err := encodeUint(t.Nonce)
	if err != nil {
		return nil, fmt.Errorf("nonce: %w", err)
	}
	words = append(words, nonce)
	if err := fitsBits(t.Deadline, 64); err != nil {
		return nil, fmt.Errorf("deadline: %w", err)
	}
	if t.MaxLevels < 0 || t.MaxLevels > 65535 {
		return nil, fmt.Errorf("maxLevels %d does not fit uint16", t.MaxLevels)
	}
	return custodianDigest(chainID, custodian, keccakConcat(words))
}

// CancelStopDigest is the digest a wallet signs to cancel a held stop.
func CancelStopDigest(chainID, custodian string, c CancelStop) ([]byte, error) {
	account, err := encodeUint(c.AccountID)
	if err != nil {
		return nil, fmt.Errorf("accountId: %w", err)
	}
	nonce, err := encodeUint(c.Nonce)
	if err != nil {
		return nil, fmt.Errorf("nonce: %w", err)
	}
	if err := fitsBits(c.Deadline, 64); err != nil {
		return nil, fmt.Errorf("deadline: %w", err)
	}
	deadline, err := encodeUint(c.Deadline)
	if err != nil {
		return nil, fmt.Errorf("deadline: %w", err)
	}
	return custodianDigest(chainID, custodian, keccakConcat([][]byte{keccak([]byte(cancelStopTypeString)), account, nonce, deadline}))
}

// VerifyDigest reports whether signature authorizes digest for signerAddress: recovered locally, or by ERC-1271 for
// a contract wallet, as BookCustodian's SignatureChecker does.
func (v *Verifier) VerifyDigest(ctx context.Context, digest []byte, signature, signerAddress string) (SignaturePath, error) {
	return v.verifyDigest(ctx, digest, signature, signerAddress)
}

func custodianDigest(chainID, custodian string, structHash []byte) ([]byte, error) {
	chain, err := encodeUint(chainID)
	if err != nil {
		return nil, fmt.Errorf("chain id: %w", err)
	}
	verifying, err := encodeAddress(custodian)
	if err != nil {
		return nil, fmt.Errorf("custodian: %w", err)
	}
	separator := keccakConcat([][]byte{
		keccak([]byte(domainTypeString)), keccak([]byte(custodianDomainName)), keccak([]byte(custodianDomainVersion)),
		chain, verifying,
	})
	return keccakConcat([][]byte{{0x19, 0x01}, separator, structHash}), nil
}

func encodeField(value string, address bool) ([]byte, error) {
	if address {
		return encodeAddress(value)
	}
	return encodeUint(value)
}

func encodeBool(b bool) []byte {
	out := make([]byte, 32)
	if b {
		out[31] = 1
	}
	return out
}

func fitsBits(s string, bits int) error {
	n, ok := new(big.Int).SetString(strings.TrimSpace(s), 10)
	if !ok || n.Sign() < 0 || n.BitLen() > bits {
		return fmt.Errorf("%q does not fit uint%d", s, bits)
	}
	return nil
}

func keccakConcat(parts [][]byte) []byte {
	h := sha3.NewLegacyKeccak256()
	for _, p := range parts {
		h.Write(p)
	}
	return h.Sum(nil)
}

// BookCustodian.ACT_TYPEHASH: Act with its Grant[] member type appended, as EIP-712 encodes a referenced type.
const (
	custodianGrantTypeString = "Grant(address asset,uint256 subId,uint256 positive,uint256 negative)"
	custodianActTypeString   = "Act(uint256 accountId,address module,bytes data,Grant[] grants,bool persist,uint256 nonce," +
		"uint64 deadline)" + custodianGrantTypeString
)

// CustodianGrant mirrors BookCustodian.Grant.
type CustodianGrant struct {
	Asset    string
	SubID    string
	Positive string
	Negative string
}

// CustodianAct mirrors BookCustodian.Action. Data is hex.
type CustodianAct struct {
	AccountID string
	Module    string
	Data      string
	Grants    []CustodianGrant
	Persist   bool
	Nonce     string
	Deadline  string
}

// CustodianActDigest is the digest BookCustodian._verify checks an Act's signature against (BookCustodian._actHash):
// bytes as their keccak, Grant[] as the keccak of its members' struct hashes.
func CustodianActDigest(chainID, custodian string, a CustodianAct) ([]byte, error) {
	data, err := decodeHex(a.Data)
	if err != nil {
		return nil, fmt.Errorf("data: %w", err)
	}
	grantHashes := make([][]byte, 0, len(a.Grants))
	for i, g := range a.Grants {
		words := [][]byte{keccak([]byte(custodianGrantTypeString))}
		asset, err := encodeAddress(g.Asset)
		if err != nil {
			return nil, fmt.Errorf("grants[%d].asset: %w", i, err)
		}
		words = append(words, asset)
		for _, f := range []struct{ name, value string }{{"subId", g.SubID}, {"positive", g.Positive}, {"negative", g.Negative}} {
			w, err := encodeUint(f.value)
			if err != nil {
				return nil, fmt.Errorf("grants[%d].%s: %w", i, f.name, err)
			}
			words = append(words, w)
		}
		grantHashes = append(grantHashes, keccakConcat(words))
	}
	account, err := encodeUint(a.AccountID)
	if err != nil {
		return nil, fmt.Errorf("accountId: %w", err)
	}
	module, err := encodeAddress(a.Module)
	if err != nil {
		return nil, fmt.Errorf("module: %w", err)
	}
	nonce, err := encodeUint(a.Nonce)
	if err != nil {
		return nil, fmt.Errorf("nonce: %w", err)
	}
	if err := fitsBits(a.Deadline, 64); err != nil {
		return nil, fmt.Errorf("deadline: %w", err)
	}
	deadline, err := encodeUint(a.Deadline)
	if err != nil {
		return nil, fmt.Errorf("deadline: %w", err)
	}
	return custodianDigest(chainID, custodian, keccakConcat([][]byte{
		keccak([]byte(custodianActTypeString)), account, module, keccak(data), keccakConcat(grantHashes),
		encodeBool(a.Persist), nonce, deadline,
	}))
}

func decodeHex(s string) ([]byte, error) {
	return hex.DecodeString(strings.TrimPrefix(strings.TrimSpace(s), "0x"))
}
