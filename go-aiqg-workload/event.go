package workload

import (
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"unicode/utf8"
)

// Event features: the structural vector the gateway stamps on a response
// event, and the one function that turns it back into a class.
//
// # Why this lives here
//
// Two services meet on this shape. The gateway writes it after the response is
// served (model-selection-lab.md §10a, D1), and aiqg-dashboard-be reads it back
// to classify each event at read time. If each side owned a copy, a renamed
// field would silently classify every event as "not classified" and nothing
// would fail. One type, one parser and one classify call, imported by both,
// is the guard.
//
// # Settled, and why it matters
//
// The gateway stamps these after the response exists, so it can see which
// tools were actually called and how long the answer was. That is the settled
// vantage, and it is the one the design uses for every measurement
// (model-fit.md §4.2). An inline (pre-route) vector would classify the same
// request differently for the coding classes and for summarization, so
// ParseEventFeatures refuses anything that is not settled rather than mixing
// the two.
//
// # No text, ever
//
// Every field is a count, a bucket, a flag, a ratio or a TOOL NAME. Prompt and
// response text is read to count retrieval markers and then dropped. Called
// tool names are kept because they are what a reader needs to check a class
// (a "code.modification" with no edit tool in it is a bug you can see); they
// are tenant data, like the tools_offered names the event already carries, and
// must not be pooled across tenants. Offered tools are kept only as a count
// and a family mix: a coding agent offers dozens on every request, and the
// names add bytes without adding evidence.

// EventFeaturesVersion is the wire shape's version. Bump it when a field is
// renamed or its meaning changes; adding an omitempty field is not a bump.
// The vector inside carries its own ExtractorVersion, which is what a reader
// keys stored classifications on.
const EventFeaturesVersion = "ef-1"

// Default caps for ExtractEvent. Both bound the work and the bytes, and both
// are reported on the event when they bite, so a reader can tell a capped
// count from a complete one.
const (
	// DefaultMaxScanBytes is how much message text the retrieval-marker scan
	// reads per request. 64 KiB covers the fenced context of a typical RAG
	// prompt; past it, the count is a lower bound and ScanCapped is set.
	DefaultMaxScanBytes = 64 << 10
	// MaxCalledToolNames caps the distinct called-tool names carried. A turn
	// that calls more distinct tools than this is rare; the count is exact.
	MaxCalledToolNames = 32
	// maxToolNameBytes caps one name, so a hostile or generated name cannot
	// inflate the event.
	maxToolNameBytes = 64
)

// EventFeatures is data.workload_features on a response event.
//
// The embedded Features is flattened into the same JSON object, so the wire is
// one level deep: data.workload_features.message_count, .depth, and so on.
type EventFeatures struct {
	Features

	// WireVersion is EventFeaturesVersion at write time.
	WireVersion string `json:"wire_version"`

	// OfferedToolCount is how many tools the request offered; CalledToolCount
	// how many tool calls the response made (a tool called twice counts twice).
	// The vector's tool_count is the called count when any were made and the
	// offered count otherwise (Extract's rule), so both are kept separately
	// here: they answer different questions.
	OfferedToolCount int `json:"offered_tool_count"`
	CalledToolCount  int `json:"called_tool_count"`
	// CalledTools are the distinct names the response called, sorted, at most
	// MaxCalledToolNames, each at most 64 bytes. Omitted when none.
	CalledTools []string `json:"called_tools,omitempty"`
	// OfferedFamilies is the family mix of the OFFERED tools. Omitted when the
	// request offered none.
	OfferedFamilies map[ToolFamily]int `json:"offered_families,omitempty"`
	// ToolResults is how many tool results (role "tool" messages) the request
	// carried back.
	ToolResults int `json:"tool_results,omitempty"`

	// ScanCapped is set when the retrieval-marker scan stopped at its byte
	// cap, so RetrievalMarkers is a lower bound.
	ScanCapped bool `json:"scan_capped,omitempty"`
}

// EventOptions bounds ExtractEvent.
type EventOptions struct {
	// MaxScanBytes caps the text the marker scan reads. Zero means
	// DefaultMaxScanBytes; negative means no text is scanned at all (markers
	// are then 0 and ScanCapped is set whenever there was text).
	MaxScanBytes int
	// ToolResults is the count of tool results the request carried.
	ToolResults int
}

// DepthOf is the conversation depth the gateway records: the number of
// assistant messages before the request's last message. A first turn (system
// and user only) is 0. Exported so every caller counts it the same way.
func DepthOf(msgs []Message) int {
	d := 0
	for i, m := range msgs {
		if i == len(msgs)-1 {
			break
		}
		if strings.EqualFold(m.Role, "assistant") {
			d++
		}
	}
	return d
}

// ExtractEvent computes the settled vector for one served request plus the
// event-only fields, with the scan capped.
//
// o.Vantage is forced to settled: this is the post-response extractor by
// definition, and a caller that forgot to set it should not produce a vector
// that ParseEventFeatures would later refuse.
func ExtractEvent(o Observation, opt EventOptions) EventFeatures {
	o.Vantage = VantageSettled
	limit := opt.MaxScanBytes
	if limit == 0 {
		limit = DefaultMaxScanBytes
	}

	// Cap the text the regexp will read. The system prompt first (where
	// fenced context usually sits in an assistant product), then messages
	// from the newest back (the latest user turn carries this request's
	// context). Truncation slices strings, so it copies nothing.
	capped := false
	remaining := limit
	if remaining < 0 {
		remaining = 0
	}
	sysLen := len(o.SystemPrompt)
	o.SystemPrompt, remaining, capped = capText(o.SystemPrompt, remaining, capped)
	if len(o.Messages) > 0 {
		msgs := make([]Message, len(o.Messages))
		copy(msgs, o.Messages)
		for i := len(msgs) - 1; i >= 0; i-- {
			msgs[i].Text, remaining, capped = capText(msgs[i].Text, remaining, capped)
		}
		o.Messages = msgs
	}

	f := Extract(o)
	// The bucket describes the WHOLE system prompt, not the scanned head.
	f.SystemBytesBucket = bytesBucket(sysLen)

	ev := EventFeatures{
		Features:         f,
		WireVersion:      EventFeaturesVersion,
		OfferedToolCount: len(o.OfferedTools),
		CalledToolCount:  len(o.CalledTools),
		ToolResults:      opt.ToolResults,
		ScanCapped:       capped,
	}
	if len(o.OfferedTools) > 0 {
		ev.OfferedFamilies = map[ToolFamily]int{}
		for _, n := range o.OfferedTools {
			ev.OfferedFamilies[FamilyOf(n)]++
		}
	}
	ev.CalledTools = calledNames(o.CalledTools)
	// Local is tenant attribution for the learner; it never rides the event
	// (it is json:"-" anyway, and the event carries attribution elsewhere).
	ev.Local = nil
	return ev
}

// capText returns s cut to at most budget bytes at a rune boundary, the
// budget left, and whether anything was cut (sticky).
func capText(s string, budget int, capped bool) (string, int, bool) {
	if len(s) <= budget {
		return s, budget - len(s), capped
	}
	cut := budget
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut], 0, true
}

func calledNames(calls []ToolCall) []string {
	if len(calls) == 0 {
		return nil
	}
	seen := map[string]bool{}
	out := make([]string, 0, len(calls))
	for _, c := range calls {
		n := strings.TrimSpace(c.Name)
		if len(n) > maxToolNameBytes {
			n, _, _ = capText(n, maxToolNameBytes, false)
		}
		if n == "" || seen[n] {
			continue
		}
		seen[n] = true
		out = append(out, n)
	}
	sort.Strings(out)
	if len(out) > MaxCalledToolNames {
		out = out[:MaxCalledToolNames]
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// Errors from ParseEventFeatures. A reader reports which one, because "not
// classified" has different fixes: an old gateway, a newer extractor, or a
// broken write.
var (
	ErrNoEventFeatures      = errors.New("workload: event carries no workload_features")
	ErrEventFeaturesVantage = errors.New("workload: workload_features is not settled")
	ErrEventFeaturesVersion = errors.New("workload: workload_features was written by a different extractor version")
)

// ParseEventFeatures decodes data.workload_features. Empty input or JSON null
// is ErrNoEventFeatures. A vector from another extractor version is refused
// (ErrEventFeaturesVersion) rather than classified under rules written for a
// different meaning: an ExtractorVersion bump means "recompute", and the
// reader cannot recompute from a stored vector.
func ParseEventFeatures(raw []byte) (EventFeatures, error) {
	s := strings.TrimSpace(string(raw))
	if s == "" || s == "null" {
		return EventFeatures{}, ErrNoEventFeatures
	}
	var ev EventFeatures
	if err := json.Unmarshal([]byte(s), &ev); err != nil {
		return EventFeatures{}, fmt.Errorf("workload: decode workload_features: %w", err)
	}
	if ev.Vantage != VantageSettled {
		return EventFeatures{}, ErrEventFeaturesVantage
	}
	if ev.ExtractorVersion != ExtractorVersion {
		return EventFeatures{}, fmt.Errorf("%w: %q, this reader is %q", ErrEventFeaturesVersion, ev.ExtractorVersion, ExtractorVersion)
	}
	if ev.FamilyMix == nil {
		ev.FamilyMix = map[ToolFamily]int{}
	}
	return ev, nil
}

// ClassifyEvent parses data.workload_features and assigns it in space. The
// error is ParseEventFeatures'; on error the Assignment is the zero value and
// the event must be counted as not classified, never placed in a class.
func ClassifyEvent(space Space, raw []byte) (Assignment, error) {
	ev, err := ParseEventFeatures(raw)
	if err != nil {
		return Assignment{}, err
	}
	return space.Assign(ev.Features), nil
}
