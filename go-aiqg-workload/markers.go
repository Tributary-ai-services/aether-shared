package workload

import (
	"regexp"
	"strings"
)

// countRetrievalMarkers counts retrievalMarker matches in s, the same count
// len(retrievalMarker.FindAllStringIndex(s, -1)) gives, without running the
// unanchored regexp over the whole text.
//
// # Why not the regexp
//
// Every match ENDS at a colon and contains no other colon, so the matches are
// exactly the colons whose preceding text matches the pattern anchored at its
// end. Scanning for colons with IndexByte and running the anchored pattern on
// a short window before each one skips the prose in between, which is where
// the unanchored regexp spent its time. Measured on the dev laptop over a
// 64 KiB scan (BenchmarkExtractEvent*): ordinary prose 6.4 ms with the
// regexp, about 6 µs with this; colon-dense code (four colons a line) about
// 0.3 ms, because mayEndCue rejects almost every colon before the regexp
// runs. The gateway stamps these features on every response, so the scan has
// to be cheap.
//
// # The one divergence
//
// The window is markerWindow bytes. A match longer than that, which needs a
// run of about 40 or more whitespace characters between the cue word and its
// colon, is not counted. TestCountRetrievalMarkersMatchesRegexp pins the
// equivalence for everything else.
func countRetrievalMarkers(s string) int {
	n := 0
	for i := 0; i < len(s); {
		j := strings.IndexByte(s[i:], ':')
		if j < 0 {
			break
		}
		p := i + j
		i = p + 1
		if !mayEndCue(s, p) {
			continue
		}
		start := p - markerWindow
		if start < 0 {
			start = 0
		}
		loc := retrievalMarkerAtEnd.FindStringIndex(s[start : p+1])
		if loc == nil {
			continue
		}
		// \b at the window's first byte is a boundary of the WINDOW, not of
		// s: a cue word cut from a longer word ("xdocument") must not count.
		if loc[0] == 0 && start > 0 && isWordByte(s[start-1]) {
			continue
		}
		n++
	}
	return n
}

// markerWindow covers the longest realistic marker ("reference # 12345 :")
// with room to spare.
const markerWindow = 64

var retrievalMarkerAtEnd = regexp.MustCompile(`(?i)\b(document|context|source|chunk|passage|reference)(\s*#?\s*\d+)?\s*:$`)

// mayEndCue is a necessary condition for a match ending at the colon s[p]:
// walking back over the pattern's tail (\s*, then an optional \d+ preceded by
// \s*#?\s*), the text reached must end with a cue word, compared without
// case. Most colons in code and JSON fail this in a few byte compares, which
// is what keeps a colon-dense prompt cheap; the regexp still decides the word
// boundary.
func mayEndCue(s string, p int) bool {
	i := p - 1
	skipSpace := func() {
		for i >= 0 && isSpaceByte(s[i]) {
			i--
		}
	}
	skipSpace()
	if i >= 0 && s[i] >= '0' && s[i] <= '9' {
		for i >= 0 && s[i] >= '0' && s[i] <= '9' {
			i--
		}
		skipSpace()
		if i >= 0 && s[i] == '#' {
			i--
		}
		skipSpace()
	}
	if i < 0 {
		return false
	}
	end := i + 1
	for _, w := range cueWords {
		if end >= len(w) && strings.EqualFold(s[end-len(w):end], w) {
			return true
		}
	}
	// Under (?i) RE2 also folds two non-ASCII runes into the cue words: LONG
	// S (U+017F) for s and KELVIN SIGN (U+212A) for k. Any non-ASCII byte in
	// the reach of the longest cue word leaves the decision to the regexp.
	from := end - len("reference") - 4
	if from < 0 {
		from = 0
	}
	for k := from; k < end; k++ {
		if s[k] >= 0x80 {
			return true
		}
	}
	return false
}

var cueWords = []string{"document", "context", "source", "chunk", "passage", "reference"}

// isSpaceByte is RE2's \s: [\t\n\f\r ].
func isSpaceByte(b byte) bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\f' || b == '\r'
}

func isWordByte(b byte) bool {
	return b == '_' || (b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}
