package printer

import "strings"

// TextBuffer is persistent: appending to a prefix never changes another branch
// of a layout, and a buffer can be flushed more than once.
type TextBuffer struct {
	previous *TextBuffer
	text     string
	count    int
}

var EmptyBuffer *TextBuffer

func AppendText(text string, buffer *TextBuffer) *TextBuffer {
	if text == "" {
		return buffer
	}
	count := 1
	if buffer != nil {
		count += buffer.count
	}
	return &TextBuffer{previous: buffer, text: text, count: count}
}

func hasLeadingLowSurrogate(s string) bool {
	return len(s) >= 3 && s[0] == 0xed && s[1]&0xf0 == 0xb0 && s[2]&0xc0 == 0x80
}

func hasTrailingHighSurrogate(s string) bool {
	n := len(s)
	return n >= 3 && s[n-3] == 0xed && s[n-2]&0xf0 == 0xa0 && s[n-1]&0xc0 == 0x80
}

// joinWTF8 concatenates fragments with PureScript UTF-16 string semantics in
// canonical WTF-8, merging a trailing high surrogate and leading low surrogate
// across adjacent fragments while preserving all other bytes.
func joinWTF8(parts []string, totalLen int) string {
	var b strings.Builder
	b.Grow(totalLen)
	var pendingHigh string
	for _, part := range parts {
		if part == "" {
			continue
		}
		if pendingHigh != "" {
			if hasLeadingLowSurrogate(part) {
				high := rune(pendingHigh[1]&0x0f)<<6 | rune(pendingHigh[2]&0x3f)
				low := rune(part[1]&0x0f)<<6 | rune(part[2]&0x3f)
				b.WriteRune(0x10000 + (high << 10) + low)
				part = part[3:]
			} else {
				b.WriteString(pendingHigh)
			}
			pendingHigh = ""
		}
		if hasTrailingHighSurrogate(part) {
			b.WriteString(part[:len(part)-3])
			pendingHigh = part[len(part)-3:]
		} else {
			b.WriteString(part)
		}
	}
	if pendingHigh != "" {
		b.WriteString(pendingHigh)
	}
	return b.String()
}

func FlushBuffer(buffer *TextBuffer) string {
	if buffer == nil {
		return ""
	}
	if buffer.count == 1 {
		return buffer.text
	}
	parts := make([]string, buffer.count)
	totalLen := 0
	for node, i := buffer, buffer.count-1; node != nil; node, i = node.previous, i-1 {
		parts[i] = node.text
		totalLen += len(node.text)
	}
	return joinWTF8(parts, totalLen)
}
