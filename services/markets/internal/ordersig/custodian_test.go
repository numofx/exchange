package ordersig

import (
	"encoding/hex"
	"strings"
	"testing"
)

// Pinned against viem's hashTypedData and signTypedData (the app's signer, whose takes BookCustodian v3 accepts on
// Base), for anvil's second key, 0x70997970C51812dc3A010C7d01b50e0d17dc79C8.
const (
	custodianFixtureChain   = "8453"
	custodianFixtureAddress = "0x082e3Ad31D198fE4e04bD7ade5320B380DFA062C"
	custodianFixtureSigner  = "0x70997970c51812dc3a010c7d01b50e0d17dc79c8"
)

var custodianFixtureTake = CustodianTake{
	AccountID: "64", Book: "0x22B2c34c00000000000000000000000000000001", MarketID: "2", IsBuy: false,
	Amount: "1000000000000000000", LimitPrice: "650000000000000", MinFill: "1000000000000000000",
	MaxFee: "3000000000000000", Deadline: "1798675200", MaxLevels: 255, ReduceOnly: true, Nonce: "7202612345678",
}

func TestCustodianTakeDigestMatchesViem(t *testing.T) {
	digest, err := CustodianTakeDigest(custodianFixtureChain, custodianFixtureAddress, custodianFixtureTake)
	if err != nil {
		t.Fatal(err)
	}
	if got := "0x" + hex.EncodeToString(digest); got != "0x658dfa44a0865ce1886070df63166cdd866d250db3897edbeffead63f7d98487" {
		t.Fatalf("take digest %s", got)
	}
	sig, _ := DecodeSignature("0x12f5546d3acbf57b5a776dfa44cb8eca11923b4c59cd90ac20f33480e26c09773ca59ca7ae0d4682d244d9eb8892d4b7893ea3b38bc8ffae7264e57ec47910e91b")
	if signer, err := Recover(digest, sig); err != nil || signer != custodianFixtureSigner {
		t.Fatalf("recovered %s, %v", signer, err)
	}

	// every field is in the digest: flipping one changes it
	flipped := custodianFixtureTake
	flipped.ReduceOnly = false
	other, _ := CustodianTakeDigest(custodianFixtureChain, custodianFixtureAddress, flipped)
	if hex.EncodeToString(other) == hex.EncodeToString(digest) {
		t.Fatal("reduceOnly is not in the digest")
	}
}

func TestCancelStopDigestMatchesViem(t *testing.T) {
	digest, err := CancelStopDigest(custodianFixtureChain, custodianFixtureAddress,
		CancelStop{AccountID: "64", Nonce: "7202612345678", Deadline: "1764600000"})
	if err != nil {
		t.Fatal(err)
	}
	if got := "0x" + hex.EncodeToString(digest); got != "0x3138568567758c4c8fb9a4db1564a745c37b6b00801917b7cf2b8ebdf6ccea08" {
		t.Fatalf("cancel digest %s", got)
	}
	sig, _ := DecodeSignature("0x0faf5cacebb73e37806a1ea35984940c1183abf2a2e30575c166675cf849f1174714b6378facf5b1180623ae2bed492957903021c3f9c47a5f8aa6c89a00fd921c")
	if signer, err := Recover(digest, sig); err != nil || signer != custodianFixtureSigner {
		t.Fatalf("recovered %s, %v", signer, err)
	}
}

func TestCustodianTakeDigestRefusesOversizedFields(t *testing.T) {
	tooLate := custodianFixtureTake
	tooLate.Deadline = "18446744073709551616" // 2^64
	if _, err := CustodianTakeDigest(custodianFixtureChain, custodianFixtureAddress, tooLate); err == nil || !strings.Contains(err.Error(), "uint64") {
		t.Fatalf("a deadline past uint64 was accepted: %v", err)
	}
}
