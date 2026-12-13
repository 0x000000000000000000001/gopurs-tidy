package printer

import (
	"sync"
	"testing"
)

func buildBuffer(parts ...string) *TextBuffer {
	b := EmptyBuffer
	for _, part := range parts {
		b = AppendText(part, b)
	}
	return b
}

// referenceConcat matches gopurs-prelude Data.Semigroup.ConcatString.
func referenceConcat(left, right string) string {
	n := len(left)
	if n >= 3 && len(right) >= 3 &&
		left[n-3] == 0xed && left[n-2]&0xf0 == 0xa0 && left[n-1]&0xc0 == 0x80 &&
		right[0] == 0xed && right[1]&0xf0 == 0xb0 && right[2]&0xc0 == 0x80 {
		high := rune(left[n-2]&0x0f)<<6 | rune(left[n-1]&0x3f)
		low := rune(right[1]&0x0f)<<6 | rune(right[2]&0x3f)
		return left[:n-3] + string(0x10000+(high<<10)+low) + right[3:]
	}
	return left + right
}

func TestEmptyAndSingleFragment(t *testing.T) {
	if got := FlushBuffer(EmptyBuffer); got != "" {
		t.Fatalf("empty buffer: got %q, want empty", got)
	}
	if b := AppendText("", EmptyBuffer); b != EmptyBuffer {
		t.Fatalf("appending empty text to empty buffer changed pointer")
	}

	single := AppendText("hello", EmptyBuffer)
	if got := FlushBuffer(single); got != "hello" {
		t.Fatalf("single fragment: got %q, want %q", got, "hello")
	}
	if same := AppendText("", single); same != single {
		t.Fatalf("appending empty text to non-empty buffer changed pointer")
	}
}

func TestPersistenceAndBranching(t *testing.T) {
	high := "\xed\xa0\xbd" // U+D83D
	low := "\xed\xb8\x80"  // U+DE00

	base := AppendText("prefix"+high, EmptyBuffer)
	left := AppendText(low+"L", base)
	right := AppendText("R", base)
	extended := AppendText("2", left)

	checks := []struct {
		name string
		buf  *TextBuffer
		want string
	}{
		{"empty", EmptyBuffer, ""},
		{"base", base, "prefix" + high},
		{"left", left, "prefix😀L"},
		{"right", right, "prefix" + high + "R"},
		{"extended", extended, "prefix😀L2"},
	}

	for _, tc := range checks {
		for round := 0; round < 2; round++ {
			if got := FlushBuffer(tc.buf); got != tc.want {
				t.Fatalf("%s (round %d): got %x (%q), want %x (%q)", tc.name, round, got, got, tc.want, tc.want)
			}
		}
	}
}

func TestMultiFragmentAndSurrogates(t *testing.T) {
	const (
		hiMin   = "\xed\xa0\x80" // U+D800
		loMin   = "\xed\xb0\x80" // U+DC00
		hiMax   = "\xed\xaf\xbf" // U+DBFF
		loMax   = "\xed\xbf\xbf" // U+DFFF
		hiGrin  = "\xed\xa0\xbd" // U+D83D
		loGrin  = "\xed\xb8\x80" // U+DE00 -> 😀 (U+1F600)
		loSmile = "\xed\xb8\x81" // U+DE01 -> 😁 (U+1F601)
		uD7FF   = "\xed\x9f\xbf" // U+D7FF (not a surrogate)
		uE000   = "\xee\x80\x80" // U+E000 (not a surrogate)
	)

	cases := []struct {
		name  string
		parts []string
		want  string
	}{
		{"empty slice", nil, ""},
		{"only empties", []string{"", ""}, ""},
		{"ascii", []string{"ab", "", "cd", "\n", "ef"}, "abcd\nef"},
		{"utf8", []string{"hé", "λ", "😀", "終"}, "héλ😀終"},
		{"split grinning face", []string{hiGrin, loGrin}, "😀"},
		{"split with empty gap", []string{"x" + hiGrin, "", loGrin + "y"}, "x😀y"},
		{"min supplementary", []string{hiMin, loMin}, "\xf0\x90\x80\x80"},
		{"max supplementary", []string{hiMax, loMax}, "\xf4\x8f\xbf\xbf"},
		{"chained split surrogates", []string{hiGrin, loGrin + hiGrin, loSmile}, "😀😁"},
		{"double high then low", []string{hiGrin, hiGrin, loGrin}, hiGrin + "😀"},
		{"pair then lone low", []string{hiGrin, loGrin, loSmile}, "😀" + loSmile},
		{"lone surrogates", []string{loGrin, "z", hiGrin}, loGrin + "z" + hiGrin},
		{"high followed by ascii", []string{hiGrin, "R"}, hiGrin + "R"},
		{"U+D7FF before low", []string{uD7FF, loGrin}, uD7FF + loGrin},
		{"high before U+E000", []string{hiGrin, uE000}, hiGrin + uE000},
		{"bad high continuation", []string{"\xed\xa0\x00", loGrin}, "\xed\xa0\x00" + loGrin},
		{"bad low continuation", []string{hiGrin, "\xed\xb8\x00"}, hiGrin + "\xed\xb8\x00"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := FlushBuffer(buildBuffer(tc.parts...))
			if got != tc.want {
				t.Fatalf("FlushBuffer: got %x, want %x", got, tc.want)
			}
			ref := ""
			for _, part := range tc.parts {
				ref = referenceConcat(ref, part)
			}
			if got != ref {
				t.Fatalf("differs from pairwise referenceConcat: got %x, ref %x", got, ref)
			}
		})
	}
}

func TestConcurrentAppendAndFlush(t *testing.T) {
	base := buildBuffer("module ", "Main", " where\n", "\xed\xa0\xbd")
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for j := 0; j < 200; j++ {
				var branch *TextBuffer
				var want string
				if (id+j)%2 == 0 {
					branch = AppendText("\xed\xb8\x80!", base)
					want = "module Main where\n😀!"
				} else {
					branch = AppendText("ok", base)
					want = "module Main where\n\xed\xa0\xbdok"
				}
				if got := FlushBuffer(branch); got != want {
					t.Errorf("got %x, want %x", got, want)
					return
				}
			}
		}(i)
	}
	wg.Wait()
	if got := FlushBuffer(base); got != "module Main where\n\xed\xa0\xbd" {
		t.Fatalf("base mutated: got %x", got)
	}
}
