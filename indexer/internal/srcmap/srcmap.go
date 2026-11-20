// Package srcmap reads dex-rs source maps (`<Unit>.java.map`, `<Unit>.kt.map`) and converts
// their UTF-16 offsets to Neovim positions.
//
// Format (crates/dexrs-ast/src/source_map.rs): a header `dexrs-java-map 1` (any
// `dexrs-<lang>-map 1` is accepted for the Kotlin output), then span lines
// `class|field|method <start> <end> <id>` and `expr <start> <end> <MethodId> <CodeUnit>`,
// then `synthesised <kind> <start> <end> <id>` and `absorbed <kind> <id> <kind> <id>`.
// Offsets are UTF-16 code units from the file start, half-open; spans nest properly.
package srcmap

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
)

// Kinds of spans and members.
const (
	KClass  uint8 = 1
	KField  uint8 = 2
	KMethod uint8 = 3
	KExpr   uint8 = 4
)

// KindName returns the map's word for a kind.
func KindName(k uint8) string {
	switch k {
	case KClass:
		return "class"
	case KField:
		return "field"
	case KMethod:
		return "method"
	case KExpr:
		return "expr"
	}
	return "?"
}

func kindOf(s string) uint8 {
	switch s {
	case "class":
		return KClass
	case "field":
		return KField
	case "method":
		return KMethod
	}
	return 0
}

// Span is one span line. For an expr span ID is the MethodId and CU the code unit.
type Span struct {
	Start, End uint32
	Kind       uint8
	ID, CU     uint32
	Synth      bool
}

// Contains reports whether pos lies in the span.
func (s Span) Contains(pos uint32) bool { return s.Start <= pos && pos < s.End }

// Member is a (kind, id) pair.
type Member struct {
	Kind uint8
	ID   uint32
}

// Absorbed records that Hidden was absorbed by By.
type Absorbed struct{ Hidden, By Member }

// Map is one parsed source map.
type Map struct {
	Spans    []Span
	Absorbed []Absorbed
}

// ParseFile reads the map at path.
func ParseFile(path string) (*Map, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return Parse(f)
}

// Parse reads a map.
func Parse(r io.Reader) (*Map, error) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64*1024), 1<<20)
	m := &Map{}
	line := 0
	synth := map[[4]uint32]bool{}
	for sc.Scan() {
		line++
		t := sc.Bytes()
		if line == 1 {
			h := string(t)
			if !strings.HasPrefix(h, "dexrs-") || !strings.HasSuffix(h, "-map 1") {
				return nil, fmt.Errorf("line 1: not a dex-rs source map header: %q", h)
			}
			continue
		}
		fs := bytes.Fields(t)
		if len(fs) == 0 {
			continue
		}
		bad := func() error { return fmt.Errorf("line %d: unrecognised record %q", line, t) }
		switch string(fs[0]) {
		case "class", "field", "method":
			if len(fs) != 4 {
				return nil, bad()
			}
			a, e1 := num(fs[1])
			b, e2 := num(fs[2])
			id, e3 := num(fs[3])
			if e1 != nil || e2 != nil || e3 != nil {
				return nil, bad()
			}
			m.Spans = append(m.Spans, Span{Start: a, End: b, Kind: kindOf(string(fs[0])), ID: id})
		case "expr":
			if len(fs) != 5 {
				return nil, bad()
			}
			a, e1 := num(fs[1])
			b, e2 := num(fs[2])
			id, e3 := num(fs[3])
			cu, e4 := num(fs[4])
			if e1 != nil || e2 != nil || e3 != nil || e4 != nil {
				return nil, bad()
			}
			m.Spans = append(m.Spans, Span{Start: a, End: b, Kind: KExpr, ID: id, CU: cu})
		case "synthesised":
			if len(fs) != 5 || kindOf(string(fs[1])) == 0 {
				return nil, bad()
			}
			a, _ := num(fs[2])
			b, _ := num(fs[3])
			id, _ := num(fs[4])
			synth[[4]uint32{uint32(kindOf(string(fs[1]))), a, b, id}] = true
		case "absorbed":
			if len(fs) != 5 || kindOf(string(fs[1])) == 0 || kindOf(string(fs[3])) == 0 {
				return nil, bad()
			}
			h, _ := num(fs[2])
			b, _ := num(fs[4])
			m.Absorbed = append(m.Absorbed, Absorbed{
				Hidden: Member{kindOf(string(fs[1])), h},
				By:     Member{kindOf(string(fs[3])), b},
			})
		default:
			return nil, bad()
		}
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if line == 0 {
		return nil, fmt.Errorf("empty source map")
	}
	if len(synth) > 0 {
		for i, s := range m.Spans {
			if synth[[4]uint32{uint32(s.Kind), s.Start, s.End, s.ID}] {
				m.Spans[i].Synth = true
			}
		}
	}
	return m, nil
}

func num(b []byte) (uint32, error) {
	v, err := strconv.ParseUint(string(b), 10, 32)
	return uint32(v), err
}

// Innermost returns the index of the smallest span containing pos that keep accepts, or -1.
func (m *Map) Innermost(pos uint32, keep func(Span) bool) int {
	best, size := -1, ^uint32(0)
	for i, s := range m.Spans {
		if s.Start > pos {
			break // spans are sorted by start
		}
		if s.Contains(pos) && (keep == nil || keep(s)) && s.End-s.Start < size {
			best, size = i, s.End-s.Start
		}
	}
	return best
}

// Enclosing returns the indices of the spans containing pos, outermost first.
func (m *Map) Enclosing(pos uint32) []int {
	var out []int
	for i, s := range m.Spans {
		if s.Start > pos {
			break
		}
		if s.Contains(pos) {
			out = append(out, i)
		}
	}
	return out
}
