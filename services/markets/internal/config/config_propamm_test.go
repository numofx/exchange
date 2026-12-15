package config

import "testing"

func TestPropAMMIsAllOrNone(t *testing.T) {
	const (
		vault = "0x22a87930822ca6abf1cae26b36b638ef8345c47e"
		base  = "0x46c85152bfe9f96829aa94755d9f915f9b10ef5f"
		quote = "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"
	)
	for _, c := range []struct {
		name               string
		vault, base, quote string
		start, rpc         string
		ok, enabled        bool
	}{
		{"none", "", "", "", "", "", true, false},
		{"all", vault, base, quote, "64968685", "https://rpc", true, true},
		{"checksummed is read lower case", "0x22A87930822ca6abF1Cae26b36b638Ef8345c47E", base, quote, "64968685", "https://rpc", true, true},
		{"no base", vault, "", quote, "64968685", "https://rpc", false, false},
		{"no start block", vault, base, quote, "", "https://rpc", false, false},
		{"zero start block", vault, base, quote, "0", "https://rpc", false, false},
		{"bad address", "0x123", base, quote, "1", "https://rpc", false, false},
		{"no rpc", vault, base, quote, "64968685", "", false, false},
		{"only a start block", "", "", "", "64968685", "https://rpc", false, false},
	} {
		cfg := Config{ChainRPCURL: c.rpc}
		env := map[string]string{"PROPAMM_VAULT_ADDRESS": c.vault, "PROPAMM_BASE_ADDRESS": c.base,
			"PROPAMM_QUOTE_ADDRESS": c.quote, "PROPAMM_START_BLOCK": c.start}
		err := cfg.loadPropAMM(func(k string) string { return env[k] })
		if (err == nil) != c.ok || (cfg.PropAMM != nil) != c.enabled {
			t.Errorf("%s: err %v, loaded %+v", c.name, err, cfg.PropAMM)
			continue
		}
		if c.enabled && (cfg.PropAMM.Vault != vault || cfg.PropAMM.BaseSymbol != "cNGN" || cfg.PropAMM.QuoteSymbol != "USDC" ||
			cfg.PropAMM.StartBlock != 64968685) {
			t.Errorf("%s: loaded %+v", c.name, cfg.PropAMM)
		}
	}
}
