package srcmap

import (
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Text is a source file with a table converting UTF-16 offsets to lines and byte columns.
type Text struct {
	Src        string
	lineByte   []uint32 // byte offset of each line start
	lineUTF16  []uint32 // UTF-16 offset of each line start
	asciiLines []bool
}

// NewText indexes src.
func NewText(src string) *Text {
	t := &Text{Src: src}
	var u16 uint32
	start := 0
	ascii := true
	t.lineByte = append(t.lineByte, 0)
	t.lineUTF16 = append(t.lineUTF16, 0)
	for i := 0; i < len(src); {
		c := src[i]
		if c < utf8.RuneSelf {
			i++
			u16++
			if c == '\n' {
				t.asciiLines = append(t.asciiLines, ascii)
				ascii = true
				start = i
				t.lineByte = append(t.lineByte, uint32(start))
				t.lineUTF16 = append(t.lineUTF16, u16)
			}
			continue
		}
		ascii = false
		r, n := utf8.DecodeRuneInString(src[i:])
		i += n
		if r >= 0x10000 {
			u16 += 2
		} else {
			u16++
		}
	}
	t.asciiLines = append(t.asciiLines, ascii)
	return t
}

// Lines returns the number of lines.
func (t *Text) Lines() int { return len(t.lineByte) }

// Line returns line l (0-based) without its newline.
func (t *Text) Line(l int) string {
	if l < 0 || l >= len(t.lineByte) {
		return ""
	}
	s := t.lineByte[l]
	e := uint32(len(t.Src))
	if l+1 < len(t.lineByte) {
		e = t.lineByte[l+1] - 1
	}
	if e < s {
		return ""
	}
	return strings.TrimSuffix(t.Src[s:e], "\r")
}

// Pos converts a UTF-16 offset to a 0-based line and a 0-based byte column.
func (t *Text) Pos(off uint32) (int, int) {
	l := sort.Search(len(t.lineUTF16), func(i int) bool { return t.lineUTF16[i] > off }) - 1
	if l < 0 {
		l = 0
	}
	rem := off - t.lineUTF16[l]
	if t.asciiLines[l] {
		lineLen := uint32(len(t.lineRaw(l)))
		if rem > lineLen {
			rem = lineLen
		}
		return l, int(rem)
	}
	s := t.lineRaw(l)
	col := 0
	for rem > 0 && col < len(s) {
		r, n := utf8.DecodeRuneInString(s[col:])
		w := uint32(1)
		if r >= 0x10000 {
			w = 2
		}
		if w > rem {
			break
		}
		rem -= w
		col += n
	}
	return l, col
}

func (t *Text) lineRaw(l int) string {
	s := t.lineByte[l]
	e := uint32(len(t.Src))
	if l+1 < len(t.lineByte) {
		e = t.lineByte[l+1]
	}
	return t.Src[s:e]
}

// ByteOffset converts a byte offset of the file to a UTF-16 offset.
func (t *Text) ByteOffset(b int) uint32 {
	if b > len(t.Src) {
		b = len(t.Src)
	}
	l := sort.Search(len(t.lineByte), func(i int) bool { return int(t.lineByte[i]) > b }) - 1
	if l < 0 {
		l = 0
	}
	u := t.lineUTF16[l]
	s := t.Src[t.lineByte[l]:b]
	if t.asciiLines[l] {
		return u + uint32(len(s))
	}
	for _, r := range s {
		if r >= 0x10000 {
			u += 2
		} else {
			u++
		}
	}
	return u
}

// Offset converts a 0-based line and byte column to a UTF-16 offset.
func (t *Text) Offset(line, col int) uint32 {
	if line < 0 {
		line = 0
	}
	if line >= len(t.lineByte) {
		return t.ByteOffset(len(t.Src))
	}
	b := int(t.lineByte[line]) + col
	if line+1 < len(t.lineByte) && b >= int(t.lineByte[line+1]) {
		b = int(t.lineByte[line+1]) - 1
	}
	return t.ByteOffset(b)
}

// Slice returns the text of the UTF-16 range [a, b).
func (t *Text) Slice(a, b uint32) string {
	la, ca := t.Pos(a)
	lb, cb := t.Pos(b)
	return t.Src[int(t.lineByte[la])+ca : int(t.lineByte[lb])+cb]
}

// ---- declaration names ----

func isIdentStart(r rune) bool { return r == '_' || r == '$' || unicode.IsLetter(r) }
func isIdentPart(r rune) bool  { return isIdentStart(r) || unicode.IsDigit(r) }

type token struct {
	text  string
	ident bool
}

// tokens splits declaration text into identifiers and single punctuation characters,
// skipping comments, strings and annotations (with their arguments).
func tokens(s string, limit int) []token {
	var out []token
	depthGen := 0
	for i := 0; i < len(s) && len(out) < limit; {
		r, n := utf8.DecodeRuneInString(s[i:])
		switch {
		case unicode.IsSpace(r):
			i += n
		case strings.HasPrefix(s[i:], "//"):
			j := strings.IndexByte(s[i:], '\n')
			if j < 0 {
				return out
			}
			i += j
		case strings.HasPrefix(s[i:], "/*"):
			j := strings.Index(s[i+2:], "*/")
			if j < 0 {
				return out
			}
			i += j + 4
		case r == '"' || r == '\'':
			j := i + 1
			for j < len(s) && s[j] != byte(r) {
				if s[j] == '\\' {
					j++
				}
				j++
			}
			i = j + 1
			out = append(out, token{text: "lit"})
		case r == '@' && !strings.HasPrefix(s[i:], "@interface"):
			// an annotation: @Name(.qualified)* and a balanced argument list
			j := i + 1
			for j < len(s) {
				r2, n2 := utf8.DecodeRuneInString(s[j:])
				if !isIdentPart(r2) && r2 != '.' {
					break
				}
				j += n2
			}
			k := j
			for k < len(s) && (s[k] == ' ' || s[k] == '\n') {
				k++
			}
			if k < len(s) && s[k] == '(' {
				depth := 0
				for k < len(s) {
					if s[k] == '(' {
						depth++
					} else if s[k] == ')' {
						depth--
						if depth == 0 {
							k++
							break
						}
					}
					k++
				}
				j = k
			}
			i = j
		case isIdentStart(r):
			j := i + n
			for j < len(s) {
				r2, n2 := utf8.DecodeRuneInString(s[j:])
				if !isIdentPart(r2) {
					break
				}
				j += n2
			}
			if depthGen == 0 {
				out = append(out, token{text: s[i:j], ident: true})
			}
			i = j
		default:
			if r == '<' {
				depthGen++
			} else if r == '>' && depthGen > 0 {
				depthGen--
			} else if depthGen == 0 {
				out = append(out, token{text: string(r)})
			}
			i += n
		}
	}
	return out
}

var classKeywords = map[string]bool{"class": true, "interface": true, "enum": true, "record": true, "object": true}

// DeclName extracts the printed simple name of a declaration from its text. kind is a
// span kind; kotlin selects Kotlin's syntax. HEURISTIC: a token scan of the declaration
// head, not a parser; it reads what dex-rs's printer writes.
func DeclName(kind uint8, text string, kotlin bool) string {
	if len(text) > 4096 {
		text = text[:4096]
	}
	toks := tokens(text, 256)
	switch kind {
	case KClass:
		for i, t := range toks {
			if t.ident && classKeywords[t.text] && i+1 < len(toks) && toks[i+1].ident {
				return toks[i+1].text
			}
		}
	case KMethod:
		for i, t := range toks {
			if t.text == "{" || t.text == ";" || t.text == "=" {
				if i > 0 && toks[i-1].ident && toks[i-1].text == "static" {
					return "<clinit>"
				}
				break
			}
			if t.text == "(" && i > 0 && toks[i-1].ident {
				return toks[i-1].text
			}
		}
	case KField:
		if kotlin {
			for i, t := range toks {
				if (t.text == "val" || t.text == "var") && i+1 < len(toks) && toks[i+1].ident {
					return toks[i+1].text
				}
			}
		}
		for i, t := range toks {
			if !t.ident && (t.text == "=" || t.text == ";" || t.text == "," || t.text == "(" || t.text == "{") {
				if i > 0 && toks[i-1].ident {
					return toks[i-1].text
				}
				break
			}
		}
		for i := len(toks) - 1; i >= 0; i-- {
			if toks[i].ident {
				return toks[i].text
			}
		}
	}
	return ""
}

// Head returns the declaration head: the text up to the first '{', ';' or '=' at depth 0,
// whitespace collapsed, for display.
func Head(text string) string {
	depth := 0
	end := len(text)
	for i := 0; i < len(text); i++ {
		c := text[i]
		if c == '(' {
			depth++
		} else if c == ')' {
			depth--
		} else if depth == 0 && (c == '{' || c == ';' || c == '=') {
			end = i
			break
		}
		if i > 400 {
			end = i
			break
		}
	}
	return strings.Join(strings.Fields(text[:end]), " ")
}

// CommentBefore returns the comment block that ends right before byte offset b (only
// whitespace between): a `/* .. */` block or a run of `//` lines.
func CommentBefore(src string, b int) string {
	i := b
	for i > 0 && (src[i-1] == ' ' || src[i-1] == '\t' || src[i-1] == '\n' || src[i-1] == '\r') {
		i--
	}
	if i >= 2 && src[i-2:i] == "*/" {
		j := strings.LastIndex(src[:i-2], "/*")
		if j >= 0 {
			return src[j:i]
		}
		return ""
	}
	// a run of // lines
	var lines []string
	pos := i
	for pos > 0 {
		ls := strings.LastIndexByte(src[:pos], '\n') + 1
		line := strings.TrimSpace(src[ls:pos])
		if !strings.HasPrefix(line, "//") {
			break
		}
		lines = append([]string{line}, lines...)
		if ls == 0 {
			break
		}
		pos = ls - 1
	}
	return strings.Join(lines, "\n")
}

// LineByte returns the byte offset where line l starts.
func (t *Text) LineByte(l int) int {
	if l < 0 {
		return 0
	}
	if l >= len(t.lineByte) {
		return len(t.Src)
	}
	return int(t.lineByte[l])
}

// PosUTF16 converts a UTF-16 file offset to a 0-based line and 0-based UTF-16 character column.
func (t *Text) PosUTF16(off uint32) (int, int) {
	l := sort.Search(len(t.lineUTF16), func(i int) bool { return t.lineUTF16[i] > off }) - 1
	if l < 0 {
		l = 0
	}
	rem := int(off - t.lineUTF16[l])
	maxCol := t.lineUTF16Len(l)
	if rem > maxCol {
		rem = maxCol
	}
	return l, rem
}

func (t *Text) lineUTF16Len(l int) int {
	if l < 0 || l >= len(t.lineUTF16) {
		return 0
	}
	if l+1 < len(t.lineUTF16) {
		// exclude trailing '\n' (and '\r' if present)
		n := int(t.lineUTF16[l+1] - t.lineUTF16[l])
		if n > 0 {
			n--
		}
		if n > 0 && int(t.lineByte[l+1]) >= 2 && t.Src[t.lineByte[l+1]-2] == '\r' {
			n--
		}
		return n
	}
	// last line
	s := t.Line(l)
	if t.asciiLines[l] {
		return len(s)
	}
	u := 0
	for _, r := range s {
		if r >= 0x10000 {
			u += 2
		} else {
			u++
		}
	}
	return u
}

// OffsetUTF16 converts a 0-based line and 0-based UTF-16 character column to a UTF-16 file offset.
func (t *Text) OffsetUTF16(line, char int) uint32 {
	if line < 0 {
		line = 0
	}
	if line >= len(t.lineUTF16) {
		return t.ByteOffset(len(t.Src))
	}
	if char < 0 {
		char = 0
	}
	maxCol := t.lineUTF16Len(line)
	if char > maxCol {
		char = maxCol
	}
	return t.lineUTF16[line] + uint32(char)
}

// WordAtUTF16 returns the identifier surrounding (line, utf16Char), plus its UTF-16 column range [startChar, endChar).
func (t *Text) WordAtUTF16(line, char int) (string, int, int) {
	s := t.Line(line)
	if s == "" {
		return "", char, char
	}
	// Find byte index corresponding to utf16 char.
	b := 0
	u := 0
	for b < len(s) && u < char {
		r, n := utf8.DecodeRuneInString(s[b:])
		if r >= 0x10000 {
			u += 2
		} else {
			u++
		}
		b += n
	}
	isW := func(r rune) bool { return r == '_' || r == '$' || unicode.IsLetter(r) || unicode.IsDigit(r) }
	start := b
	for start > 0 {
		r, n := utf8.DecodeLastRuneInString(s[:start])
		if !isW(r) {
			break
		}
		start -= n
	}
	end := b
	for end < len(s) {
		r, n := utf8.DecodeRuneInString(s[end:])
		if !isW(r) {
			break
		}
		end += n
	}
	// Convert start/end byte offsets on this line to UTF-16 columns.
	toU16 := func(bytePos int) int {
		if t.asciiLines[line] {
			return bytePos
		}
		c := 0
		for _, r := range s[:bytePos] {
			if r >= 0x10000 {
				c += 2
			} else {
				c++
			}
		}
		return c
	}
	return s[start:end], toU16(start), toU16(end)
}
