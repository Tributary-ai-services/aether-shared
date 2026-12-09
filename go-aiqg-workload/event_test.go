package workload

import (
	"encoding/json"
	"errors"
	"reflect"
	"strings"
	"testing"
)

func TestDepthOf(t *testing.T) {
	cases := []struct {
		msgs []Message
		want int
	}{
		{nil, 0},
		{[]Message{{Role: "user"}}, 0},
		{[]Message{{Role: "system"}, {Role: "user"}}, 0},
		{[]Message{{Role: "user"}, {Role: "assistant"}, {Role: "user"}}, 1},
		{[]Message{{Role: "user"}, {Role: "assistant"}, {Role: "tool"}, {Role: "assistant"}, {Role: "user"}}, 2},
		// The last message is the one being answered, whatever its role.
		{[]Message{{Role: "user"}, {Role: "assistant"}}, 0},
	}
	for i, c := range cases {
		if got := DepthOf(c.msgs); got != c.want {
			t.Errorf("case %d: DepthOf = %d, want %d", i, got, c.want)
		}
	}
}

func TestExtractEventRoundTripsAndClassifies(t *testing.T) {
	o := Observation{
		Vantage:      VantageInline, // forced to settled
		Messages:     []Message{{Role: "user", Text: "Fix the bug in main.go"}, {Role: "assistant"}, {Role: "user", Text: "go on"}},
		SystemPrompt: strings.Repeat("s", 2000),
		Depth:        1,
		OfferedTools: []string{"Read", "Edit", "Bash", "Grep"},
		CalledTools:  []ToolCall{{Name: "Edit"}, {Name: "Edit"}, {Name: "Read"}},
		InputTokens:  5000, OutputTokens: 200,
		FinishReason: "tool_use",
	}
	ev := ExtractEvent(o, EventOptions{ToolResults: 2})
	if ev.Vantage != VantageSettled || ev.WireVersion != EventFeaturesVersion || ev.ExtractorVersion != ExtractorVersion {
		t.Fatalf("stamps: %+v", ev)
	}
	if ev.MessageCount != 3 || ev.Depth != 1 || ev.OfferedToolCount != 4 || ev.CalledToolCount != 3 || ev.ToolResults != 2 {
		t.Fatalf("counts: %+v", ev)
	}
	if !reflect.DeepEqual(ev.CalledTools, []string{"Edit", "Read"}) {
		t.Fatalf("called names: %v", ev.CalledTools)
	}
	if ev.OfferedFamilies[FamilyEdit] != 1 || ev.OfferedFamilies[FamilyExec] != 1 {
		t.Fatalf("offered families: %v", ev.OfferedFamilies)
	}
	if ev.SystemBytesBucket != 2 {
		t.Fatalf("system bucket = %d, want 2", ev.SystemBytesBucket)
	}

	raw, err := json.Marshal(ev)
	if err != nil {
		t.Fatal(err)
	}
	// One level deep: the vector's fields sit beside the event-only ones.
	var flat map[string]any
	_ = json.Unmarshal(raw, &flat)
	for _, k := range []string{"message_count", "depth", "retrieval_markers", "has_tools", "family_mix",
		"offered_tool_count", "called_tool_count", "called_tools", "wire_version", "extractor_version", "vantage"} {
		if _, ok := flat[k]; !ok {
			t.Errorf("wire is missing %q: %s", k, raw)
		}
	}
	a, err := ClassifyEvent(SeedSpace(), raw)
	if err != nil {
		t.Fatal(err)
	}
	if a.ClassID != "code.modification" {
		t.Fatalf("class = %q (%s), want code.modification", a.ClassID, a.Reason)
	}
}

func TestExtractEventCarriesNoText(t *testing.T) {
	secret := "SECRET-PROMPT-TEXT"
	ev := ExtractEvent(Observation{
		Messages:     []Message{{Role: "user", Text: secret + " Document 1: a Document 2: b Document 3: c"}},
		SystemPrompt: secret,
	}, EventOptions{})
	raw, _ := json.Marshal(ev)
	if strings.Contains(string(raw), secret) {
		t.Fatalf("text leaked into the event: %s", raw)
	}
	if ev.RetrievalMarkers != 3 {
		t.Fatalf("markers = %d, want 3", ev.RetrievalMarkers)
	}
}

func TestExtractEventCapsTheScan(t *testing.T) {
	block := "Document 1: x. "
	long := strings.Repeat(block, 1000) // 15 KB, 1000 markers
	ev := ExtractEvent(Observation{Messages: []Message{{Role: "user", Text: long}}}, EventOptions{MaxScanBytes: 1500})
	if !ev.ScanCapped {
		t.Fatal("ScanCapped not set")
	}
	if ev.RetrievalMarkers < 90 || ev.RetrievalMarkers > 100 {
		t.Fatalf("markers = %d, want about 100 (a lower bound from 1.5 KB)", ev.RetrievalMarkers)
	}
	// The cap counts the newest message first.
	ev = ExtractEvent(Observation{Messages: []Message{
		{Role: "user", Text: long}, {Role: "assistant", Text: "ok"}, {Role: "user", Text: "Document 1: a Document 2: b Document 3: c"},
	}}, EventOptions{MaxScanBytes: 50})
	if ev.RetrievalMarkers != 3 || !ev.ScanCapped {
		t.Fatalf("newest-first: markers=%d capped=%v", ev.RetrievalMarkers, ev.ScanCapped)
	}
	// Negative: no scan.
	ev = ExtractEvent(Observation{Messages: []Message{{Role: "user", Text: long}}}, EventOptions{MaxScanBytes: -1})
	if ev.RetrievalMarkers != 0 || !ev.ScanCapped {
		t.Fatalf("no-scan: markers=%d capped=%v", ev.RetrievalMarkers, ev.ScanCapped)
	}
	// A cut never splits a rune.
	s, _, capped := capText("ééé", 3, false)
	if s != "é" || !capped {
		t.Fatalf("capText = %q %v", s, capped)
	}
}

func TestExtractEventBoundsCalledNames(t *testing.T) {
	var calls []ToolCall
	for i := 0; i < 50; i++ {
		calls = append(calls, ToolCall{Name: "tool_" + strings.Repeat("x", i) + "_" + string(rune('a'+i%26))})
	}
	calls = append(calls, ToolCall{Name: strings.Repeat("n", 200)}, ToolCall{Name: "  "})
	ev := ExtractEvent(Observation{CalledTools: calls}, EventOptions{})
	if len(ev.CalledTools) != MaxCalledToolNames {
		t.Fatalf("names = %d, want %d", len(ev.CalledTools), MaxCalledToolNames)
	}
	for _, n := range ev.CalledTools {
		if len(n) > maxToolNameBytes || n == "" {
			t.Fatalf("bad name %q", n)
		}
	}
	if ev.CalledToolCount != 52 {
		t.Fatalf("count = %d, want 52 (exact, not capped)", ev.CalledToolCount)
	}
}

func TestParseEventFeaturesRefusals(t *testing.T) {
	for _, raw := range []string{"", "null", "  "} {
		if _, err := ParseEventFeatures([]byte(raw)); !errors.Is(err, ErrNoEventFeatures) {
			t.Errorf("%q: err = %v", raw, err)
		}
	}
	if _, err := ParseEventFeatures([]byte(`{"vantage":"inline","extractor_version":"fx-1"}`)); !errors.Is(err, ErrEventFeaturesVantage) {
		t.Errorf("inline: err = %v", err)
	}
	if _, err := ParseEventFeatures([]byte(`{"vantage":"settled","extractor_version":"fx-0"}`)); !errors.Is(err, ErrEventFeaturesVersion) {
		t.Errorf("version: err = %v", err)
	}
	if _, err := ParseEventFeatures([]byte(`{`)); err == nil {
		t.Error("broken JSON accepted")
	}
	// A minimal settled vector parses, and an absent family mix is not nil.
	ev, err := ParseEventFeatures([]byte(`{"vantage":"settled","extractor_version":"fx-1","message_count":2}`))
	if err != nil || ev.FamilyMix == nil || ev.MessageCount != 2 {
		t.Fatalf("minimal: %+v %v", ev, err)
	}
	if a, err := ClassifyEvent(SeedSpace(), nil); err == nil || a.ClassID != "" {
		t.Fatalf("absent features must not classify: %+v %v", a, err)
	}
}

// Each seed class is reachable from a gateway-shaped vector. This pins the
// features the gateway must stamp for the seed rules to be evaluable at all.
func TestSeedClassesReachableFromEventFeatures(t *testing.T) {
	user := func(s string) Message { return Message{Role: "user", Text: s} }
	cases := map[string]Observation{
		"code.modification":     {CalledTools: []ToolCall{{Name: "Edit"}}, InputTokens: 9000, OutputTokens: 100},
		"code.discovery":        {CalledTools: []ToolCall{{Name: "Grep"}, {Name: "Read"}}, InputTokens: 9000, OutputTokens: 100},
		"code.execution":        {CalledTools: []ToolCall{{Name: "Bash"}}, InputTokens: 9000, OutputTokens: 100},
		"code.orchestration":    {CalledTools: []ToolCall{{Name: "TodoWrite"}}, InputTokens: 9000, OutputTokens: 100},
		"extraction.structured": {Messages: []Message{user("extract")}, JSONSchemaOut: true, InputTokens: 900, OutputTokens: 100},
		"rag.qa":                {Messages: []Message{user("Document 1: a Document 2: b Document 3: c. Q?")}, InputTokens: 2000, OutputTokens: 300},
		"summarization":         {Messages: []Message{user("summarise this")}, InputTokens: 6000, OutputTokens: 200},
		"conversation":          {Messages: []Message{user("hi"), {Role: "assistant"}, user("and?")}, Depth: 1, InputTokens: 800, OutputTokens: 300},
		"single_turn_qa":        {Messages: []Message{{Role: "system"}, user("what is 2+2?")}, InputTokens: 50, OutputTokens: 30},
	}
	for want, o := range cases {
		ev := ExtractEvent(o, EventOptions{})
		raw, _ := json.Marshal(ev)
		a, err := ClassifyEvent(SeedSpace(), raw)
		if err != nil {
			t.Fatalf("%s: %v", want, err)
		}
		if a.ClassID != want {
			t.Errorf("%s: got %q (%s)", want, a.ClassID, a.Reason)
		}
	}
}

func BenchmarkExtractEvent(b *testing.B) {
	ctx := strings.Repeat("Some ordinary prose about the codebase and the task at hand. ", 600) // ~36 KiB
	o := Observation{
		Messages:     []Message{{Role: "system", Text: ctx}, {Role: "user", Text: ctx}, {Role: "assistant", Text: "ok"}, {Role: "user", Text: "next"}},
		SystemPrompt: ctx,
		Depth:        1,
		OfferedTools: []string{"Read", "Edit", "Bash", "Grep", "Glob", "TodoWrite", "WebFetch", "Task"},
		CalledTools:  []ToolCall{{Name: "Edit"}, {Name: "Read"}},
		InputTokens:  20000, OutputTokens: 400,
	}
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		_ = ExtractEvent(o, EventOptions{})
	}
}

// Colon-dense text (code, JSON, logs) is the scan's worst case: one anchored
// match per colon.
func BenchmarkExtractEventColonDense(b *testing.B) {
	code := strings.Repeat(`x := map[string]int{"a": 1, "b": 2} // note: ok`+"\n", 1400) // ~66 KiB, ~4 colons per line
	o := Observation{Messages: []Message{{Role: "user", Text: code}}, InputTokens: 20000, OutputTokens: 400}
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		_ = ExtractEvent(o, EventOptions{})
	}
}
