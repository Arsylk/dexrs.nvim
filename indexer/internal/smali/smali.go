// Package smali reads the smali text `dexrs disasm --class` writes (baksmali's layout) far
// enough to match its lines with instruction offsets.
//
// In a method body an instruction is a line of exactly four spaces and a lowercase
// mnemonic; a payload (packed-switch, sparse-switch, array data) is a line of four spaces
// and its directive. Every instruction the DEX code holds prints as one of these, in
// address order, so the k-th such line is the k-th decoded instruction. Directives
// (.line, .local, .catch, labels, annotation blocks indented deeper) are not counted.
package smali

import (
	"strconv"
	"strings"
)

// Method is one `.method` block.
type Method struct {
	Name, Proto string  // "foo", "(I)V"
	Header      int     // 0-based line of `.method`
	End         int     // 0-based line of `.end method`
	Items       []int   // 0-based lines of the instructions and payloads, in order
	Offsets     []int64 // DEX code-unit offset per item from `# @0x<hex>`, or -1 when absent
	HasOffsets  bool    // true when every item in the method carries an `@0x<hex>` offset tag
}

// parseOffset extracts the hex code-unit offset from a trailing `# @0x<hex>` or
// `# @0x<hex>; <rest>` comment emitted by `dexrs disasm --offsets`.
func parseOffset(line string) (int64, bool) {
	// Scan outside string/char literals for `# @0x`.
	inStr, inChar, esc := false, false, false
	for i := 0; i < len(line); i++ {
		c := line[i]
		if esc {
			esc = false
			continue
		}
		if inStr {
			if c == '\\' {
				esc = true
			} else if c == '"' {
				inStr = false
			}
			continue
		}
		if inChar {
			if c == '\\' {
				esc = true
			} else if c == '\'' {
				inChar = false
			}
			continue
		}
		switch c {
		case '"':
			inStr = true
		case '\'':
			inChar = true
		case '#':
			rest := strings.TrimSpace(line[i+1:])
			if !strings.HasPrefix(rest, "@0x") {
				return -1, false
			}
			hexStr := rest[3:]
			j := 0
			for j < len(hexStr) && ((hexStr[j] >= '0' && hexStr[j] <= '9') || (hexStr[j] >= 'a' && hexStr[j] <= 'f') || (hexStr[j] >= 'A' && hexStr[j] <= 'F')) {
				j++
			}
			if j == 0 {
				return -1, false
			}
			v, err := strconv.ParseInt(hexStr[:j], 16, 64)
			if err != nil {
				return -1, false
			}
			return v, true
		}
	}
	return -1, false
}

// File is a parsed smali file.
type File struct {
	Class   string // descriptor from `.class`
	Methods []Method
}

func isItem(line string) bool {
	if len(line) < 5 || line[:4] != "    " {
		return false
	}
	c := line[4]
	if c >= 'a' && c <= 'z' {
		return true
	}
	if c == '.' {
		rest := line[5:]
		return strings.HasPrefix(rest, "packed-switch") || strings.HasPrefix(rest, "sparse-switch") ||
			strings.HasPrefix(rest, "array-data")
	}
	return false
}

// Parse reads smali text.
func Parse(text string) *File {
	f := &File{}
	lines := strings.Split(text, "\n")
	var cur *Method
	inPayload := false
	for i, l := range lines {
		switch {
		case strings.HasPrefix(l, ".class "):
			fs := strings.Fields(l)
			f.Class = fs[len(fs)-1]
		case strings.HasPrefix(l, ".method "):
			fs := strings.Fields(l)
			sig := fs[len(fs)-1]
			m := Method{Header: i, End: -1}
			if p := strings.IndexByte(sig, '('); p >= 0 {
				m.Name, m.Proto = sig[:p], sig[p:]
			} else {
				m.Name = sig
			}
			f.Methods = append(f.Methods, m)
			cur = &f.Methods[len(f.Methods)-1]
			inPayload = false
		case strings.HasPrefix(l, ".end method"):
			if cur != nil {
				cur.End = i
			}
			cur = nil
		case cur != nil:
			if inPayload {
				if strings.HasPrefix(l, "    .end ") {
					inPayload = false
				}
				continue
			}
			if isItem(l) {
				cur.Items = append(cur.Items, i)
				if off, ok := parseOffset(l); ok {
					cur.Offsets = append(cur.Offsets, off)
				} else {
					cur.Offsets = append(cur.Offsets, -1)
				}
				if l[4] == '.' {
					inPayload = true
				}
			}
		}
	}
	for i := range f.Methods {
		m := &f.Methods[i]
		if len(m.Items) > 0 {
			all := true
			for _, o := range m.Offsets {
				if o < 0 {
					all = false
					break
				}
			}
			m.HasOffsets = all
		}
	}
	return f
}

// Find returns the method named name with prototype proto.
func (f *File) Find(name, proto string) *Method {
	for i := range f.Methods {
		if f.Methods[i].Name == name && f.Methods[i].Proto == proto {
			return &f.Methods[i]
		}
	}
	return nil
}

// At returns the method whose block holds line l (0-based).
func (f *File) At(l int) *Method {
	for i := range f.Methods {
		m := &f.Methods[i]
		end := m.End
		if end < 0 {
			end = 1 << 30
		}
		if m.Header <= l && l <= end {
			return m
		}
	}
	return nil
}

// ItemAt returns the index of the instruction line at or after line l in m (the last one
// when l is past them), or -1 when m has none.
func (m *Method) ItemAt(l int) int {
	for k, il := range m.Items {
		if il >= l {
			return k
		}
	}
	return len(m.Items) - 1
}

// LineOfOffset returns the 0-based line number of the instruction/payload tagged with
// code-unit offset cu when `disasm --offsets` was used.
func (m *Method) LineOfOffset(cu int64) (int, bool) {
	if !m.HasOffsets {
		return -1, false
	}
	for k, off := range m.Offsets {
		if off == cu {
			return m.Items[k], true
		}
	}
	return -1, false
}

// OffsetAt returns the DEX code-unit offset of the instruction/payload at or after 0-based
// line l when `disasm --offsets` was used.
func (m *Method) OffsetAt(l int) (int64, bool) {
	if !m.HasOffsets {
		return -1, false
	}
	k := m.ItemAt(l)
	if k < 0 || k >= len(m.Offsets) || m.Offsets[k] < 0 {
		return -1, false
	}
	return m.Offsets[k], true
}
