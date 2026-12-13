package matcher

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestLabelsKeyValueMatch(t *testing.T) {
	m := Matcher{Labels: map[string][]string{"channel": {"app"}}}
	if !m.Matches(Attrs{Labels: map[string]string{"channel": "app", "risk": "graded"}}) {
		t.Fatal("channel=app should match a request carrying channel=app")
	}
	if m.Matches(Attrs{Labels: map[string]string{"channel": "web"}}) {
		t.Fatal("channel=app matched channel=web")
	}
}

func TestLabelsListOfValuesIsOR(t *testing.T) {
	m := Matcher{Labels: map[string][]string{"locale": {"fr-CA", "es-US", "en-CA"}}}
	for _, l := range []string{"fr-CA", "es-US", "en-CA"} {
		if !m.Matches(Attrs{Labels: map[string]string{"locale": l}}) {
			t.Fatalf("locale=%s should match a list containing it", l)
		}
	}
	if m.Matches(Attrs{Labels: map[string]string{"locale": "ko-US"}}) {
		t.Fatal("ko-US matched a list that does not contain it")
	}
}

func TestLabelsKeysAreAND(t *testing.T) {
	m := Matcher{Labels: map[string][]string{"locale": {"fr-CA"}, "channel": {"app"}}}
	if m.Matches(Attrs{Labels: map[string]string{"locale": "fr-CA"}}) {
		t.Fatal("matched with only one of two required keys")
	}
	if !m.Matches(Attrs{Labels: map[string]string{"locale": "fr-CA", "channel": "app"}}) {
		t.Fatal("both keys present should match")
	}
}

func TestLabelsMissingNeverMatches(t *testing.T) {
	m := Matcher{Labels: map[string][]string{"locale": {"de-DE"}}}
	for name, a := range map[string]Attrs{
		"nil labels":      {},
		"empty labels":    {Labels: map[string]string{}},
		"other key only":  {Labels: map[string]string{"channel": "app"}},
		"blank value":     {Labels: map[string]string{"locale": "  "}},
		"with other attr": {Model: "gpt-4o", Labels: nil},
	} {
		if m.Matches(a) {
			t.Fatalf("%s: a request without the label must not match", name)
		}
	}
}

// A malformed TAS-Labels header is a 400 at the gateway, so the request never
// reaches the matcher; if a call site nevertheless hands over no labels, the
// label constraint fails closed. And a malformed matcher is inert, never
// universal.
func TestLabelsMalformedFailsClosed(t *testing.T) {
	for name, raw := range map[string]string{
		"empty list":       `{"labels":{"locale":[]}}`,
		"bad key":          `{"labels":{"Locale":["fr-CA"]}}`,
		"key with dash":    `{"labels":{"target-locale":["fr-CA"]}}`,
		"empty value":      `{"labels":{"locale":["  "]}}`,
		"both locale keys": `{"labels":{"locale":["fr-CA"],"target_locale":["fr-CA"]}}`,
		"control char":     `{"labels":{"channel":["a\u0007b"]}}`,
		"too long":         `{"labels":{"channel":["` + strings.Repeat("x", MaxLabelValueLen+1) + `"]}}`,
	} {
		m, err := Parse(json.RawMessage(raw))
		if err != nil {
			t.Fatalf("%s: parse: %v", name, err)
		}
		if m.Validate() == nil {
			t.Fatalf("%s: Validate accepted a malformed labels matcher", name)
		}
		if m.Compile().Matches(Attrs{Labels: map[string]string{"locale": "fr-CA", "Locale": "fr-CA", "channel": "a\u0007b"}}) {
			t.Fatalf("%s: a malformed labels matcher matched; it must match nothing", name)
		}
	}
	// The wrong JSON type is a parse error, not a silent zero value.
	if _, err := Parse(json.RawMessage(`{"labels":{"locale":"fr-CA"}}`)); err == nil {
		t.Fatal("labels value as a bare string must be a parse error")
	}
	if _, err := Parse(json.RawMessage(`{"label":{"locale":["fr-CA"]}}`)); err == nil {
		t.Fatal("typo'd field label must be rejected, not decoded to match-all")
	}
}

func TestLabelsLocaleCaseAndWhitespace(t *testing.T) {
	m := Matcher{Labels: map[string][]string{"locale": {" fr-CA ", "ZH-hant"}}}
	if err := m.Validate(); err != nil {
		t.Fatal(err)
	}
	for _, sent := range []string{"fr-CA", "fr-ca", "FR-CA", " fr-CA", "fr_CA", "fr_ca", "zh-Hant", "zh_hant"} {
		if !m.Matches(Attrs{Labels: map[string]string{"locale": sent}}) {
			t.Fatalf("locale %q should match after case/whitespace/underscore normalisation", sent)
		}
	}
	if m.Matches(Attrs{Labels: map[string]string{"locale": "fr"}}) {
		t.Fatal("a language prefix is not the locale: fr must not match fr-CA")
	}
	// Non-locale values are case-insensitive and trimmed, but '_' is literal.
	n := Matcher{Labels: map[string][]string{"content_type": {"course_text"}}}
	if !n.Matches(Attrs{Labels: map[string]string{"content_type": " Course_Text "}}) {
		t.Fatal("non-locale label value should match case-insensitively after trimming")
	}
	if n.Matches(Attrs{Labels: map[string]string{"content_type": "course-text"}}) {
		t.Fatal("'_' is only read as '-' for locale keys")
	}
}

// locale and target_locale both mean the request's effective locale, with the
// dashboard's precedence: target_locale first.
func TestLabelsLocaleKeysShareOneMeaning(t *testing.T) {
	byLocale := Matcher{Labels: map[string][]string{"locale": {"de-DE"}}}
	byTarget := Matcher{Labels: map[string][]string{"target_locale": {"de-DE"}}}
	for _, m := range []Matcher{byLocale, byTarget} {
		if !m.Matches(Attrs{Labels: map[string]string{"locale": "de-DE"}}) {
			t.Fatal("locale=de-DE should match")
		}
		if !m.Matches(Attrs{Labels: map[string]string{"target_locale": "de-DE"}}) {
			t.Fatal("target_locale=de-DE should match")
		}
		// target_locale wins: this request's locale is fr-CA, not de-DE.
		if m.Matches(Attrs{Labels: map[string]string{"target_locale": "fr-CA", "locale": "de-DE"}}) {
			t.Fatal("target_locale must take precedence over locale")
		}
	}
}

func TestLabelsParseRoundTripAndFields(t *testing.T) {
	m, err := Parse(json.RawMessage(`{"workflow_type":["translation"],"labels":{"locale":["ko-US","vi-US"]}}`))
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(m.Fields(), ","); got != "workflow_type,labels" {
		t.Fatalf("Fields = %q", got)
	}
	if m.IsEmpty() {
		t.Fatal("a labels matcher is not empty")
	}
	if (Matcher{Labels: map[string][]string{}}).IsEmpty() == false {
		t.Fatal(`labels: {} constrains nothing`)
	}
	out, _ := json.Marshal(m)
	if !strings.Contains(string(out), `"labels":{"locale":["ko-US","vi-US"]}`) {
		t.Fatalf("round trip lost labels: %s", out)
	}
}

// Both gateway call sites supply labels since router 5.133.0: the cohort
// matcher in the gateway, and the dashboard's policy resolver, which receives
// the parsed TAS-Labels on each resolve.
func TestLabelsCapability(t *testing.T) {
	m := Matcher{Labels: map[string][]string{"locale": {"fr-CA"}}}
	if err := m.ValidateFor(GatewayResolve); err != nil {
		t.Fatalf("route-rule capability must accept labels: %v", err)
	}
	if err := m.ValidateFor(GatewayCohort); err != nil {
		t.Fatalf("cohort capability must accept labels: %v", err)
	}
	for name, c := range map[string]Capability{"resolve": GatewayResolve, "cohort": GatewayCohort} {
		if got := (Matcher{Vendor: []string{"openai"}}).ValidateFor(c); got == nil {
			t.Fatalf("%s capability must still reject vendor, which the gateway never supplies", name)
		}
	}
	if bad := m.Unsupported(Full); len(bad) != 0 {
		t.Fatalf("Full supports everything, got %v", bad)
	}
}

// The fail-safe an older caller relies on: a caller that sends no labels can
// never be matched by a labels-constrained matcher, whatever else matches. A
// labels rule is narrower than its other fields, never wider.
func TestLabelsMatcherNeverMatchesWithoutLabels(t *testing.T) {
	m := Matcher{Model: []string{"gpt-4o"}, Labels: map[string][]string{"locale": {"fr-CA"}}}
	c := m.Compile()
	for name, labels := range map[string]map[string]string{
		"nil":          nil,
		"empty":        {},
		"other key":    {"channel": "app"},
		"blank locale": {"locale": "  "},
	} {
		if c.Matches(Attrs{Model: "gpt-4o", Labels: labels}) {
			t.Fatalf("%s: a labels matcher matched a request without the label", name)
		}
	}
	if !c.Matches(Attrs{Model: "gpt-4o", Labels: map[string]string{"locale": "fr_ca"}}) {
		t.Fatal("fr_ca is fr-CA")
	}
}

func TestNormalizeAndEffectiveLocale(t *testing.T) {
	if NormalizeLocale(" fr_CA ") != "fr-ca" {
		t.Fatal(NormalizeLocale(" fr_CA "))
	}
	if l, ok := EffectiveLocale(map[string]string{"locale": "x", "target_locale": "y"}); !ok || l != "y" {
		t.Fatal("target_locale first")
	}
	if _, ok := EffectiveLocale(nil); ok {
		t.Fatal("nil labels have no locale")
	}
}
