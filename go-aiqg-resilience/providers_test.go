package resilience

import (
	"strings"
	"testing"
)

var (
	usHost   = Hosting{Region: "us-east-1", Jurisdiction: "US"}
	cnHost   = Hosting{Region: "cn-beijing", Jurisdiction: "CN"}
	cnIntl   = Hosting{Region: "ap-southeast-1", Jurisdiction: "CN"} // a CN vendor's Singapore endpoint
	selfHost = Hosting{Region: "tas-cluster", Jurisdiction: "SELF"}
)

func TestProviderPolicy_DefaultDenyWithNoPolicy(t *testing.T) {
	var p *ProviderPolicy
	if ok, why := p.Decide("dashscope", "qwen-plus", cnHost); ok || !strings.Contains(why, "jurisdiction CN") {
		t.Fatalf("China-hosted must be denied with no policy: ok=%v why=%q", ok, why)
	}
	if ok, _ := p.Decide("dashscope", "qwen-plus", cnIntl); ok {
		t.Fatal("a CN vendor's international endpoint is still CN jurisdiction (D8)")
	}
	for _, h := range []Hosting{usHost, selfHost, {}} {
		if ok, why := p.Decide("together", "qwen2.5-72b", h); !ok {
			t.Fatalf("hosting %+v must be allowed with no policy: %s", h, why)
		}
	}
}

// The plan's done-when, at the contract level: the same model on a
// China-hosted endpoint is refused while on a US provider it is allowed.
func TestProviderPolicy_SameModelDifferentHost(t *testing.T) {
	p := &ProviderPolicy{Allow: []ProviderEntry{{Model: "qwen*"}}}
	if ok, why := p.Decide("together", "qwen2.5-72b", usHost); !ok {
		t.Fatalf("US-hosted Qwen allowed by model entry: %s", why)
	}
	if ok, _ := p.Decide("dashscope", "qwen2.5-72b", cnHost); ok {
		t.Fatal("a model-only allow entry must not open a China-hosted endpoint")
	}
}

func TestProviderPolicy_ExplicitJurisdictionOpens(t *testing.T) {
	p := &ProviderPolicy{Allow: []ProviderEntry{{Vendor: "dashscope", Jurisdiction: "cn", Model: "qwen*"}}}
	if ok, why := p.Decide("dashscope", "qwen-plus", cnHost); !ok {
		t.Fatalf("explicit CN allow entry must open it: %s", why)
	}
	if ok, _ := p.Decide("dashscope", "glm-4", cnHost); ok {
		t.Fatal("the entry names qwen* only")
	}
	if ok, _ := p.Decide("openai", "gpt-4o-mini", usHost); ok {
		t.Fatal("a non-empty allowlist refuses what it does not list")
	}
}

func TestProviderPolicy_DenyWins(t *testing.T) {
	p := &ProviderPolicy{
		Allow: []ProviderEntry{{Jurisdiction: "CN"}},
		Deny:  []ProviderEntry{{Region: "cn-*"}},
	}
	if ok, why := p.Decide("dashscope", "qwen-plus", cnHost); ok || !strings.Contains(why, "denied by the bundle") {
		t.Fatalf("deny must win: ok=%v why=%q", ok, why)
	}
	if ok, why := p.Decide("dashscope", "qwen-plus", cnIntl); !ok {
		t.Fatalf("ap-southeast-1 is not cn-*, and CN is explicitly allowed: %s", why)
	}
}

func TestProviderPolicy_CaseInsensitive(t *testing.T) {
	p := &ProviderPolicy{Deny: []ProviderEntry{{Vendor: "OpenAI", Model: "GPT-4O*"}}}
	if ok, _ := p.Decide("openai", "gpt-4o-mini", usHost); ok {
		t.Fatal("a deny that capitalisation bypasses is not a deny")
	}
}

func TestProviderPolicy_Validate(t *testing.T) {
	good := &ProviderPolicy{Allow: []ProviderEntry{{Vendor: "together", Model: "qwen*"}, {Jurisdiction: "SELF"}}}
	if err := good.Validate(); err != nil {
		t.Fatal(err)
	}
	for name, p := range map[string]*ProviderPolicy{
		"empty entry":      {Allow: []ProviderEntry{{}}},
		"bad jurisdiction": {Deny: []ProviderEntry{{Jurisdiction: "China"}}},
		"vendor glob":      {Deny: []ProviderEntry{{Vendor: "open*"}}},
		"inner glob":       {Deny: []ProviderEntry{{Model: "q*n"}}},
	} {
		if err := p.Validate(); err == nil {
			t.Errorf("%s: want an error", name)
		}
	}
	long := &ProviderPolicy{}
	for i := 0; i <= MaxProviderEntries; i++ {
		long.Deny = append(long.Deny, ProviderEntry{Vendor: "v"})
	}
	if err := long.Validate(); err == nil {
		t.Error("over-long list must be refused")
	}
}
