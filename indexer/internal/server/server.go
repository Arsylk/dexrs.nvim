// Package server answers the navigation requests of dexrs.nvim over JSON lines.
//
// Protocol: one JSON object per line on stdin, `{"id": N, "op": "...", ...}`; one response
// per request on stdout, `{"id": N, "ok": true, "result": {...}}` or `{"id": N, "ok": false,
// "error": "..."}`. Before the first response the server writes events:
// `{"event": "progress", "phase": .., "done": .., "total": ..}` while it builds the index,
// then `{"event": "ready", "meta": {...}, "built": bool}`.
package server

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"dexrsnav/internal/index"
	"dexrsnav/internal/nav"
	"dexrsnav/internal/srcmap"
)

// Request is one request. Positions are 0-based lines and byte columns.
type Request struct {
	ID            int     `json:"id"`
	Op            string  `json:"op"`
	File          string  `json:"file,omitempty"`
	Line          int     `json:"line,omitempty"`
	Col           int     `json:"col,omitempty"`
	Word          string  `json:"word,omitempty"`
	Target        *Target `json:"target,omitempty"`
	IncludeSupers bool    `json:"include_supers,omitempty"`
	Smali         string  `json:"smali,omitempty"`
	Method        *uint32 `json:"method,omitempty"`
	CU            *int64  `json:"cu,omitempty"`
	Query         string  `json:"query,omitempty"`
	Limit         int     `json:"limit,omitempty"`
}

// Target names a member by kind ("class", "method", "field") and id.
type Target struct {
	Kind string `json:"kind"`
	ID   uint32 `json:"id"`
}

// Loc is a location in a file of the export.
type Loc struct {
	File    string `json:"file"`
	Lnum    int    `json:"lnum"` // 1-based
	Col     int    `json:"col"`  // 0-based byte column
	EndLnum int    `json:"end_lnum"`
	EndCol  int    `json:"end_col"`
	Text    string `json:"text,omitempty"`
	Kind    string `json:"kind,omitempty"`
	Exact   bool   `json:"exact"`
	Note    string `json:"note,omitempty"`
}

// Response is one response.
type Response struct {
	ID     int    `json:"id"`
	OK     bool   `json:"ok"`
	Error  string `json:"error,omitempty"`
	Result any    `json:"result,omitempty"`
}

// Server holds a loaded index and its caches.
type Server struct {
	x      *index.Index
	root   string
	report *Report

	mu       sync.Mutex
	texts    *lru[*srcmap.Text]
	maps     *lru[*srcmap.Map]
	navUnits *lru[*nav.Unit]

	revOnce sync.Once
	rev     *reverse
}

// New wraps a loaded index.
func New(x *index.Index) *Server {
	root, _ := filepath.Abs(x.Root)
	s := &Server{
		x:        x,
		root:     root,
		texts:    newLRU[*srcmap.Text](64),
		maps:     newLRU[*srcmap.Map](64),
		navUnits: newLRU[*nav.Unit](64),
	}
	s.report = loadReport(filepath.Join(root, "report.json"))
	return s
}

// Serve opens (building when needed) the index of root and answers requests from r on w.
func Serve(root, input string, force bool, r io.Reader, w io.Writer) error {
	out := bufio.NewWriter(w)
	var wmu sync.Mutex
	emit := func(v any) {
		wmu.Lock()
		defer wmu.Unlock()
		b, _ := json.Marshal(v)
		out.Write(b)
		out.WriteByte('\n')
		out.Flush()
	}
	abs, err := filepath.Abs(root)
	if err != nil {
		return err
	}
	x, built, err := index.Open(abs, input, force, func(phase string, done, total int) {
		emit(map[string]any{"event": "progress", "phase": phase, "done": done, "total": total})
	})
	if err != nil {
		emit(map[string]any{"event": "error", "error": err.Error()})
		return err
	}
	s := New(x)
	emit(map[string]any{"event": "ready", "built": built, "meta": x.Meta, "has_program": x.Prog != nil, "has_nav": x.Nav != nil})
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 1<<16), 1<<24)
	for sc.Scan() {
		line := sc.Bytes()
		if len(strings.TrimSpace(string(line))) == 0 {
			continue
		}
		emit(s.Handle(line))
	}
	return sc.Err()
}

// Handle answers one request.
func (s *Server) Handle(line []byte) (resp Response) {
	var req Request
	if err := json.Unmarshal(line, &req); err != nil {
		return Response{OK: false, Error: "bad request: " + err.Error()}
	}
	resp.ID = req.ID
	defer func() {
		if r := recover(); r != nil {
			resp = Response{ID: req.ID, OK: false, Error: fmt.Sprintf("internal error: %v", r)}
		}
	}()
	var res any
	var err error
	switch req.Op {
	case "status":
		res = s.status()
	case "outline":
		res, err = s.outline(&req)
	case "at":
		res, err = s.at(&req)
	case "definition":
		res, err = s.definition(&req)
	case "references":
		res, err = s.references(&req)
	case "implementations":
		res, err = s.implementations(&req)
	case "info":
		res, err = s.info(&req)
	case "search":
		res, err = s.search(&req)
	case "smali_target":
		res, err = s.smaliTarget(&req)
	case "smali_locate":
		res, err = s.smaliLocate(&req)
	case "from_smali":
		res, err = s.fromSmali(&req)
	case "fallbacks":
		res = s.fallbacksOp()
	case "report":
		res = s.report
	default:
		err = fmt.Errorf("unknown op %q", req.Op)
	}
	if err != nil {
		return Response{ID: req.ID, OK: false, Error: err.Error()}
	}
	return Response{ID: req.ID, OK: true, Result: res}
}

func (s *Server) status() any {
	return map[string]any{"meta": s.x.Meta, "root": s.root, "has_program": s.x.Prog != nil,
		"has_nav": s.x.Nav != nil, "input": s.x.Meta.Input, "report": s.report.summary()}
}

// rel converts a request path (absolute or relative to the root) to a relative path.
func (s *Server) rel(p string) string {
	if filepath.IsAbs(p) {
		if r, err := filepath.Rel(s.root, p); err == nil {
			return filepath.ToSlash(r)
		}
	}
	return filepath.ToSlash(p)
}

func (s *Server) abs(rel string) string { return filepath.Join(s.root, filepath.FromSlash(rel)) }

func (s *Server) fileOf(p string) (uint32, error) {
	f := s.x.FileIndex(s.rel(p))
	if f == index.None {
		return f, fmt.Errorf("%s is not a source file of this export (no source map beside it)", p)
	}
	return f, nil
}

func (s *Server) text(f uint32) (*srcmap.Text, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if t, ok := s.texts.get(f); ok {
		return t, nil
	}
	b, err := os.ReadFile(s.abs(s.x.Files[f]))
	if err != nil {
		return nil, err
	}
	t := srcmap.NewText(string(b))
	s.texts.put(f, t)
	return t, nil
}

func (s *Server) srcMap(f uint32) (*srcmap.Map, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if m, ok := s.maps.get(f); ok {
		return m, nil
	}
	m, err := srcmap.ParseFile(s.abs(s.x.Files[f]) + ".map")
	if err != nil {
		return nil, err
	}
	s.maps.put(f, m)
	return m, nil
}

func (s *Server) navUnit(f uint32) (*nav.Unit, error) {
	n := s.x.Nav
	if n == nil || int(f) >= len(n.UnitOff) || n.UnitOff[f] < 0 {
		return nil, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if u, ok := s.navUnits.get(f); ok {
		return u, nil
	}
	u, err := nav.ReadUnit(filepath.Join(s.root, nav.FileName), n.UnitOff[f], n.UnitLen[f])
	if err != nil {
		return nil, err
	}
	s.navUnits.put(f, u)
	return u, nil
}

// loc converts a UTF-16 range of file f to a Loc.
func (s *Server) loc(f uint32, start, end uint32) Loc {
	l := Loc{File: s.abs(s.x.Files[f])}
	t, err := s.text(f)
	if err != nil {
		return l
	}
	a, b := t.Pos(start)
	c, d := t.Pos(end)
	l.Lnum, l.Col, l.EndLnum, l.EndCol = a+1, b, c+1, d
	l.Text = strings.TrimSpace(t.Line(a))
	return l
}

func (s *Server) declLoc(d uint32) Loc {
	x := s.x
	f := x.DeclFile[d]
	l := Loc{File: s.abs(x.Files[f]), Lnum: int(x.DeclLine[d]) + 1, Col: int(x.DeclCol[d]),
		EndLnum: int(x.DeclEndLine[d]) + 1, EndCol: int(x.DeclEndCol[d]), Exact: true}
	// Put the cursor on the declared name when it is on the first line of the span.
	if t, err := s.text(f); err == nil {
		line := t.Line(int(x.DeclLine[d]))
		l.Text = strings.TrimSpace(line)
		if n := x.DeclName[d]; n != "" && n != "<clinit>" && l.Col < len(line) {
			if i := indexWord(line[l.Col:], n); i >= 0 {
				l.Col += i
			}
		}
	}
	return l
}

// indexWord finds n in s as a whole identifier.
func indexWord(s, n string) int {
	for from := 0; ; {
		i := strings.Index(s[from:], n)
		if i < 0 {
			return -1
		}
		i += from
		before := i == 0 || !identByte(s[i-1])
		after := i+len(n) >= len(s) || !identByte(s[i+len(n)])
		if before && after {
			return i
		}
		from = i + 1
	}
}

func identByte(c byte) bool {
	return c == '_' || c == '$' || c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= 0x80
}

// ---- a small LRU ----

type lru[V any] struct {
	cap   int
	tick  uint64
	items map[uint32]*lruItem[V]
}

type lruItem[V any] struct {
	v    V
	used uint64
}

func newLRU[V any](n int) *lru[V] { return &lru[V]{cap: n, items: map[uint32]*lruItem[V]{}} }

func (c *lru[V]) get(k uint32) (V, bool) {
	it, ok := c.items[k]
	if !ok {
		var z V
		return z, false
	}
	c.tick++
	it.used = c.tick
	return it.v, true
}

func (c *lru[V]) put(k uint32, v V) {
	if len(c.items) >= c.cap {
		var old uint32
		min := ^uint64(0)
		for key, it := range c.items {
			if it.used < min {
				min, old = it.used, key
			}
		}
		delete(c.items, old)
	}
	c.tick++
	c.items[k] = &lruItem[V]{v: v, used: c.tick}
}
