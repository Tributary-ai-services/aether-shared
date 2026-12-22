package resilience

import (
	"errors"
	"fmt"
	"strings"
)

// Provider allowlist — Plan #24 2c, decision D8.
//
// # Why (vendor, region, model) and not just vendor
//
// Constraints.DenyVendors answers "may this tenant ever reach vendor X?". That
// cannot say what D8 needs: the same open weights (Qwen, DeepSeek, GLM) are
// acceptable on a US provider or our own GPU and unacceptable on the
// originating vendor's own cloud. The weights are the same; the jurisdiction
// the text lands in is not. So an entry names the vendor, where its endpoint
// is hosted, and the model, and any of the three may be left open.
//
// # Where it lives
//
// On a POLICY BUNDLE (spec.providers), not on the tenant. A route rule already
// picks a bundle per traffic pattern (by labels such as risk), so "allow this
// vendor for informational content only" is an allow entry on the
// informational bundle, and safety-critical traffic — resolving to another
// bundle — can never inherit it.
//
// # Deny by default for some jurisdictions
//
// An endpoint whose declared jurisdiction is in DefaultDeniedJurisdictions is
// refused unless an allow entry names that jurisdiction EXPLICITLY. An allow
// entry that only names a model ("qwen*") does not open a China-hosted
// endpoint serving that model: opening one must be a deliberate act that a
// reviewer can see, never a side effect of an entry written for a US host.
//
// Hosting is declared by the gateway's provider configuration, not by the
// bundle: where an endpoint runs is deployment fact, and a bundle that could
// assert it would be a bundle that could launder it.

// DefaultDeniedJurisdictions are refused unless explicitly allowed (D8).
var DefaultDeniedJurisdictions = []string{"CN"}

// JurisdictionSelf marks an endpoint we host ourselves (own cluster or GPU).
const JurisdictionSelf = "SELF"

// Hosting is where a provider's endpoint runs, as the gateway declares it.
type Hosting struct {
	// Region is the endpoint's location ("us-east-1", "cn-beijing",
	// "tas-cluster"). Free text; matched case-insensitively.
	Region string `json:"region,omitempty" yaml:"region"`
	// Jurisdiction is whose law governs the endpoint: an ISO 3166 alpha-2 code
	// ("US", "CN") or "SELF". This, not Region, is what default-deny reads: a
	// vendor's Singapore endpoint is still the vendor's.
	Jurisdiction string `json:"jurisdiction,omitempty" yaml:"jurisdiction"`
}

// DefaultDenied reports whether this hosting is refused unless explicitly
// allowed.
func (h Hosting) DefaultDenied() bool {
	j := strings.ToUpper(strings.TrimSpace(h.Jurisdiction))
	for _, d := range DefaultDeniedJurisdictions {
		if j == d {
			return true
		}
	}
	return false
}

// ProviderEntry is one allow or deny line. Empty fields match anything; Model
// and Region accept a trailing "*" as a prefix match. At least one field must
// be set.
type ProviderEntry struct {
	Vendor       string `json:"vendor,omitempty"`
	Region       string `json:"region,omitempty"`
	Jurisdiction string `json:"jurisdiction,omitempty"`
	Model        string `json:"model,omitempty"`
}

func (e ProviderEntry) empty() bool {
	return strings.TrimSpace(e.Vendor) == "" && strings.TrimSpace(e.Region) == "" &&
		strings.TrimSpace(e.Jurisdiction) == "" && strings.TrimSpace(e.Model) == ""
}

// String renders an entry for reasons and error messages.
func (e ProviderEntry) String() string {
	var parts []string
	add := func(k, v string) {
		if v = strings.TrimSpace(v); v != "" {
			parts = append(parts, k+"="+v)
		}
	}
	add("vendor", e.Vendor)
	add("jurisdiction", e.Jurisdiction)
	add("region", e.Region)
	add("model", e.Model)
	return "{" + strings.Join(parts, " ") + "}"
}

// Matches reports whether the entry covers a provider serving model at h.
func (e ProviderEntry) Matches(vendor, model string, h Hosting) bool {
	if e.empty() {
		return false
	}
	return fieldMatch(e.Vendor, vendor, false) &&
		fieldMatch(e.Jurisdiction, h.Jurisdiction, false) &&
		fieldMatch(e.Region, h.Region, true) &&
		fieldMatch(e.Model, model, true)
}

// namesJurisdiction reports whether the entry explicitly names j.
func (e ProviderEntry) namesJurisdiction(j string) bool {
	ej := strings.TrimSpace(e.Jurisdiction)
	return ej != "" && strings.EqualFold(ej, strings.TrimSpace(j))
}

func fieldMatch(pattern, value string, glob bool) bool {
	p := strings.ToLower(strings.TrimSpace(pattern))
	if p == "" {
		return true
	}
	v := strings.ToLower(strings.TrimSpace(value))
	if glob && strings.HasSuffix(p, "*") {
		return strings.HasPrefix(v, strings.TrimSuffix(p, "*"))
	}
	return p == v
}

// ProviderPolicy is a bundle's spec.providers block.
//
// Evaluation, first match wins:
//  1. a matching Deny entry refuses;
//  2. a default-denied jurisdiction is refused unless a matching Allow entry
//     names that jurisdiction;
//  3. a non-empty Allow list refuses anything no entry matches;
//  4. otherwise allowed.
//
// A nil or zero policy still applies step 2: default-deny is the gateway's
// rule, not a bundle's, so a bundle that says nothing cannot open anything.
type ProviderPolicy struct {
	Allow []ProviderEntry `json:"allow,omitempty"`
	Deny  []ProviderEntry `json:"deny,omitempty"`
}

// IsZero reports whether the policy has no entries.
func (p *ProviderPolicy) IsZero() bool {
	return p == nil || (len(p.Allow) == 0 && len(p.Deny) == 0)
}

// MaxProviderEntries bounds each list. A list longer than this is a sign the
// policy is being used as a catalogue, which belongs in provider config.
const MaxProviderEntries = 50

// Validate checks shape: no empty entries, bounded length, well-formed
// jurisdiction codes, and "*" only as a trailing prefix wildcard.
func (p *ProviderPolicy) Validate() error {
	if p == nil {
		return nil
	}
	var errs []string
	check := func(list string, es []ProviderEntry) {
		if len(es) > MaxProviderEntries {
			errs = append(errs, fmt.Sprintf("%s has %d entries; at most %d", list, len(es), MaxProviderEntries))
		}
		for i, e := range es {
			where := fmt.Sprintf("%s[%d]", list, i)
			if e.empty() {
				errs = append(errs, where+": an entry must name at least one of vendor, jurisdiction, region or model")
				continue
			}
			if j := strings.TrimSpace(e.Jurisdiction); j != "" && !validJurisdiction(j) {
				errs = append(errs, fmt.Sprintf("%s: jurisdiction %q must be a two-letter country code or %s", where, j, JurisdictionSelf))
			}
			for _, f := range []struct{ name, v string }{{"vendor", e.Vendor}, {"jurisdiction", e.Jurisdiction}, {"region", e.Region}, {"model", e.Model}} {
				v := strings.TrimSpace(f.v)
				star := strings.Index(v, "*")
				if star < 0 {
					continue
				}
				if (f.name != "region" && f.name != "model") || star != len(v)-1 {
					errs = append(errs, fmt.Sprintf("%s: %s %q may use \"*\" only as a trailing wildcard on region or model", where, f.name, v))
				}
			}
		}
	}
	check("allow", p.Allow)
	check("deny", p.Deny)
	if len(errs) > 0 {
		return errors.New("providers: " + strings.Join(errs, "; "))
	}
	return nil
}

func validJurisdiction(j string) bool {
	if strings.EqualFold(j, JurisdictionSelf) {
		return true
	}
	if len(j) != 2 {
		return false
	}
	for _, r := range j {
		if (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') {
			return false
		}
	}
	return true
}

// Decide reports whether vendor may serve model from an endpoint at h, and
// when it may not, why — in words an operator can act on.
func (p *ProviderPolicy) Decide(vendor, model string, h Hosting) (bool, string) {
	var allow, deny []ProviderEntry
	if p != nil {
		allow, deny = p.Allow, p.Deny
	}
	for _, e := range deny {
		if e.Matches(vendor, model, h) {
			return false, fmt.Sprintf("%s/%s is denied by the bundle's provider entry %s", vendor, model, e)
		}
	}
	if h.DefaultDenied() {
		for _, e := range allow {
			if e.Matches(vendor, model, h) && e.namesJurisdiction(h.Jurisdiction) {
				return true, ""
			}
		}
		return false, fmt.Sprintf("%s is hosted in jurisdiction %s, which is denied unless a provider allow entry names it",
			vendor, strings.ToUpper(strings.TrimSpace(h.Jurisdiction)))
	}
	if len(allow) == 0 {
		return true, ""
	}
	for _, e := range allow {
		if e.Matches(vendor, model, h) {
			return true, ""
		}
	}
	return false, fmt.Sprintf("%s/%s is not on the bundle's provider allowlist", vendor, model)
}
