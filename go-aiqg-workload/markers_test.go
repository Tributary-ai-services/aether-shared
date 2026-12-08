package workload

import (
	"math/rand"
	"strings"
	"testing"
)

func TestCountRetrievalMarkersMatchesRegexp(t *testing.T) {
	fixed := []string{
		"", ":", "Document 1: a", "document:x", "DOCUMENT #3 : y", "xdocument: no", "my_context: no",
		"Context:Context:Context:", "source 12: chunk 3: passage: reference # 9 :", "a:b:c", "ſource: kelvin",
		"Document 1:Document 2:", "the context is: here", "chunk\t#\t7\t:", "document 1 2:", "doc: no",
		"é" + "document: yes", "1document: no", "-passage: yes", "chun\u212a: kelvin k", "document\f1\v:", "x # 1 :",
	}
	toks := []string{"Document", "document", "CONTEXT", "source", "chunk", "Passage", "reference", "x", "ab",
		"_", " ", "  ", "\t", "\n", "\f", "\v", "\r", "#", "1", "42", ":", ": ", "é", "-", ".", "docu", "ment", "chun\u212a", "ſ", "\"a\""}
	r := rand.New(rand.NewSource(7))
	cases := append([]string(nil), fixed...)
	for i := 0; i < 20000; i++ {
		var b strings.Builder
		for k := r.Intn(30); k > 0; k-- {
			b.WriteString(toks[r.Intn(len(toks))])
		}
		cases = append(cases, b.String())
	}
	for _, s := range cases {
		want := len(retrievalMarker.FindAllStringIndex(s, -1))
		if got := countRetrievalMarkers(s); got != want {
			t.Fatalf("%q: got %d, regexp %d", s, got, want)
		}
	}
}

func TestCountRetrievalMarkersWindowDivergence(t *testing.T) {
	// The documented divergence: a cue word separated from its colon by more
	// whitespace than the window holds.
	s := "document" + strings.Repeat(" ", 80) + ":"
	if got := countRetrievalMarkers(s); got != 0 {
		t.Fatalf("got %d", got)
	}
}
