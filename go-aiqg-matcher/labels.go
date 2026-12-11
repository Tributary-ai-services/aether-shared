package matcher

// The labels matcher: select requests by the caller's TAS-Labels.
//
// Stored shape, one list of accepted values per key:
//
//	{"labels": {"locale": ["fr-CA", "es-US", "en-CA"]}}
//	{"labels": {"channel": ["app"], "risk": ["graded", "audited"]}}
//
// Semantics, which follow the rest of this package:
//
//   - OR within a key, AND across keys; a request must carry every listed key
//   - a request WITHOUT a listed key does not match (a label the caller did not
//     send is not a wildcard)
//   - values compare after trimming whitespace, case-insensitively
//   - a key that lists no values is invalid, and a Compiled built from it
//     matches nothing: the author meant a constraint, so it fails closed rather
//     than being read as "no constraint"
//   - keys follow the gateway's TAS-Labels key rule, [a-z][a-z0-9_]{0,39}; a
//     key the gateway would reject on a request can never be present, so a
//     matcher naming one could never match and is rejected at write time
//
// The locale keys. Callers send a locale either as `locale=` or as
// `target_locale=` (both are documented; the dashboard reads target_locale
// first). A matcher key of either name constrains the request's ONE effective
// locale: its target_locale label if present, else its locale label. That is
// the precedence aiqg-dashboard-be's Lab uses to put a live request in a
// locale group (internal/store/model_selection.go), so a cohort built from a
// locale group selects the same requests the group's Live column measured.
// Locale values are also compared with '_' read as '-' (fr_CA is fr-CA), the
// dashboard's rule. Naming both keys in one matcher is rejected: they are the
// same constraint twice.
//
// What this does not do: map a locale to a tier or a group. A group is
// resolved to its member locales by whoever writes the matcher, and the
// members are stored explicitly, so the gateway never needs a tier table and a
// later change to one cannot move a running experiment's cohort.

import (
	"fmt"
	"regexp"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	// LabelLocale and LabelTargetLocale are the two label keys that carry a
	// request's locale. Either, in a matcher, means the effective locale.
	LabelLocale       = "locale"
	LabelTargetLocale = "target_locale"

	// MaxLabelValueLen mirrors the gateway's TAS-Labels value cap: a longer
	// value can never arrive on a request, so it can never match.
	MaxLabelValueLen = 128
)

// labelKeyRe is the gateway's TAS-Labels key rule
// (tas-llm-router internal/middleware/aiqg_labels.go).
var labelKeyRe = regexp.MustCompile(`^[a-z][a-z0-9_]{0,39}$`)

func isLocaleKey(k string) bool { return k == LabelLocale || k == LabelTargetLocale }

// NormalizeLocale is the comparison form of a locale tag: trimmed, '_' read as
// '-', lower-cased. Use it to compare tags, never to display one.
func NormalizeLocale(tag string) string {
	return strings.ToLower(strings.ReplaceAll(strings.TrimSpace(tag), "_", "-"))
}

// EffectiveLocale is the request's locale from its labels: target_locale if
// sent, else locale. ok is false when neither is present (or both are blank).
func EffectiveLocale(labels map[string]string) (string, bool) {
	if v := strings.TrimSpace(labels[LabelTargetLocale]); v != "" {
		return v, true
	}
	if v := strings.TrimSpace(labels[LabelLocale]); v != "" {
		return v, true
	}
	return "", false
}

func normLabelValue(key, v string) string {
	if isLocaleKey(key) {
		return NormalizeLocale(v)
	}
	return strings.ToLower(strings.TrimSpace(v))
}

// labelOf reads the value a matcher key constrains from the request's labels.
func labelOf(labels map[string]string, key string) (string, bool) {
	if isLocaleKey(key) {
		return EffectiveLocale(labels)
	}
	v, ok := labels[key]
	if !ok || strings.TrimSpace(v) == "" {
		return "", false
	}
	return v, true
}

// validateLabels checks a labels matcher at write time. Messages name the key,
// which has passed the key rule before it is echoed.
func validateLabels(labels map[string][]string) error {
	keys := make([]string, 0, len(labels))
	for k := range labels {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	locale := 0
	for _, k := range keys {
		if !labelKeyRe.MatchString(k) {
			return fmt.Errorf("matcher.labels: a key must match [a-z][a-z0-9_]{0,39}, the TAS-Labels key rule; a request can never carry any other")
		}
		if isLocaleKey(k) {
			locale++
		}
		vs := labels[k]
		if len(vs) == 0 {
			return fmt.Errorf("matcher.labels.%s lists no values, so it could never match; omit the key for no constraint", k)
		}
		for _, v := range vs {
			t := strings.TrimSpace(v)
			if t == "" {
				return fmt.Errorf("matcher.labels.%s has an empty value", k)
			}
			if !utf8.ValidString(t) || utf8.RuneCountInString(t) > MaxLabelValueLen {
				return fmt.Errorf("matcher.labels.%s has a value longer than %d characters, which a request can never carry", k, MaxLabelValueLen)
			}
			for _, r := range t {
				if !unicode.IsPrint(r) {
					return fmt.Errorf("matcher.labels.%s has a value with a non-printable character", k)
				}
			}
		}
	}
	if locale > 1 {
		return fmt.Errorf("matcher.labels names both locale and target_locale; both constrain the request's one locale (target_locale first, else locale), so use one")
	}
	return nil
}

// compiledLabels is the normalised accept-set per key.
type compiledLabels map[string]map[string]struct{}

func compileLabels(labels map[string][]string) compiledLabels {
	out := make(compiledLabels, len(labels))
	for k, vs := range labels {
		set := make(map[string]struct{}, len(vs))
		for _, v := range vs {
			set[normLabelValue(k, v)] = struct{}{}
		}
		out[k] = set
	}
	return out
}

func (c compiledLabels) matches(labels map[string]string) bool {
	for k, set := range c {
		v, ok := labelOf(labels, k)
		if !ok {
			return false
		}
		if _, in := set[normLabelValue(k, v)]; !in {
			return false
		}
	}
	return true
}
