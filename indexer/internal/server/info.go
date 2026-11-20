package server

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"dexrsnav/internal/program"
	"dexrsnav/internal/srcmap"
)

// Report is the part of report.json the navigator reads.
type Report struct {
	Tool      string `json:"tool"`
	Units     int    `json:"units"`
	Classes   int    `json:"classes"`
	Tiers     map[string]int
	Fallbacks []struct {
		Method  string   `json:"method"`
		Tier    int      `json:"tier"`
		Reasons []string `json:"reasons"`
		Details []string `json:"details"`
	} `json:"fallbacks"`
	ClassFallbacks []struct {
		Class string `json:"class"`
		Kind  string `json:"kind"`
		Order string `json:"order"`
	} `json:"class_fallbacks"`
	SynthesisedConstructors []string `json:"synthesised_constructors"`
	Plugins                 []struct {
		ID      string            `json:"id"`
		Version string            `json:"version"`
		Options map[string]string `json:"options"`
	} `json:"plugins"`
	Stage *struct {
		Methods []map[string]any `json:"methods"`
	} `json:"stage"`

	fallbackOf map[string]int
	stageOf    map[string]int
	classFbOf  map[string]int
}

func loadReport(path string) *Report {
	r := &Report{}
	if b, err := os.ReadFile(path); err == nil {
		json.Unmarshal(b, r)
	}
	r.fallbackOf = map[string]int{}
	for i, f := range r.Fallbacks {
		r.fallbackOf[f.Method] = i
	}
	r.stageOf = map[string]int{}
	if r.Stage != nil {
		for i, m := range r.Stage.Methods {
			if d, ok := m["method"].(string); ok {
				r.stageOf[d] = i
			}
		}
	}
	r.classFbOf = map[string]int{}
	for i, c := range r.ClassFallbacks {
		r.classFbOf[c.Class] = i
	}
	return r
}

func (r *Report) summary() map[string]any {
	plugins := []string{}
	for _, p := range r.Plugins {
		plugins = append(plugins, p.ID+" "+p.Version)
	}
	return map[string]any{"tool": r.Tool, "units": r.Units, "classes": r.Classes, "tiers": r.Tiers,
		"fallbacks": len(r.Fallbacks), "plugins": plugins}
}

// binaryName turns "Lcom/x/Y$Z;" into "com.x.Y$Z" (report.json's class names).
func binaryName(desc string) string {
	return strings.ReplaceAll(strings.TrimSuffix(strings.TrimPrefix(desc, "L"), ";"), "/", ".")
}

func accessWords(acc uint32, method bool) string {
	names := []struct {
		bit  uint32
		word string
	}{{0x1, "public"}, {0x2, "private"}, {0x4, "protected"}, {0x8, "static"}, {0x10, "final"},
		{0x20, "synchronized"}, {0x40, "bridge"}, {0x80, "varargs"}, {0x100, "native"},
		{0x200, "interface"}, {0x400, "abstract"}, {0x800, "strict"}, {0x1000, "synthetic"},
		{0x2000, "annotation"}, {0x4000, "enum"}, {0x10000, "constructor"}, {0x20000, "declared-synchronized"}}
	var out []string
	for _, n := range names {
		if acc&n.bit == 0 {
			continue
		}
		if !method && (n.bit == 0x20 || n.bit == 0x40 || n.bit == 0x80) {
			// for fields 0x40 is volatile and 0x80 transient; 0x20 is the class's super flag
			switch n.bit {
			case 0x40:
				out = append(out, "volatile")
			case 0x80:
				out = append(out, "transient")
			}
			continue
		}
		out = append(out, n.word)
	}
	return strings.Join(out, " ")
}

// info describes the member at the cursor (or the given target).
func (s *Server) info(req *Request) (any, error) {
	t, err := s.reqSym(req)
	if err != nil {
		return nil, err
	}
	// Info is about the member the cursor is in when it names nothing more precise.
	if t.Kind == 0 && req.Target == nil {
		if f, _, off, err := s.position(req); err == nil {
			if m, err := s.srcMap(f); err == nil {
				if i := m.Innermost(off, func(sp srcmap.Span) bool { return sp.Kind != srcmap.KExpr }); i >= 0 {
					sp := m.Spans[i]
					t = sym{Kind: sp.Kind, ID: sp.ID, Exact: true, How: "the declaration the cursor is in"}
				}
			}
		}
	}
	x, p := s.x, s.x.Prog
	out := map[string]any{"target": s.symJSON(t)}
	var lines []string
	add := func(format string, args ...any) { lines = append(lines, fmt.Sprintf(format, args...)) }
	if t.Kind == 0 {
		return map[string]any{"target": s.symJSON(t), "lines": []string{"Nothing under the cursor (" + t.How + ")"}}, nil
	}
	if t.ID == none {
		add("%s %s", kindWord(t.Kind), t.Outside)
		add("declared outside the program (framework or library)")
		out["lines"] = lines
		return out, nil
	}
	ds := x.Decls(t.Kind, t.ID)
	if len(ds) > 0 {
		add("%s %s", kindWord(t.Kind), x.Display(ds[0]))
		if h := x.DeclHead[ds[0]]; h != "" {
			add("printed:     %s", h)
		}
	}
	if p != nil {
		add("descriptor:  %s", s.describe(t.Kind, t.ID))
		switch t.Kind {
		case srcmap.KMethod:
			if p.MethodDecl[t.ID] != none {
				add("access:      %s", accessWords(p.MethodAccess[t.ID], true))
				code := "no code"
				if p.MethodCodeDex[t.ID] != none {
					code = fmt.Sprintf("code in %s @%#x", p.Dexes[p.MethodCodeDex[t.ID]], p.MethodCodeOff[t.ID])
				}
				add("code:        %s", code)
			}
			desc := p.MethodDescriptor(t.ID)
			if i, ok := s.report.fallbackOf[desc]; ok {
				fb := s.report.Fallbacks[i]
				add("tier:        %d (%s)", fb.Tier, strings.Join(fb.Reasons, ", "))
				for _, d := range fb.Details {
					add("             %s", d)
				}
			} else if p.MethodCodeDex[t.ID] != none {
				add("tier:        1 or 2 (report.json lists only tiers 3 and 4 as fallbacks)")
			}
			if i, ok := s.report.stageOf[desc]; ok {
				st := s.report.Stage.Methods[i]
				var parts []string
				for _, k := range []string{"outcome", "folds", "branches", "removals", "refusals", "would_fold"} {
					if v, ok := st[k]; ok {
						parts = append(parts, fmt.Sprintf("%s %v", k, v))
					}
				}
				add("deobf:       %s", strings.Join(parts, ", "))
			}
			lo, hi := p.Sites(t.ID)
			r := s.reverse()
			add("references:  %d sites in its code; called from %d sites", hi-lo, r.mOff[t.ID+1]-r.mOff[t.ID])
			for _, sup := range p.Supers(t.ID) {
				add("overrides:   %s", p.MethodDescriptor(sup))
			}
			if n := len(p.Overrides(t.ID)); n > 0 {
				add("overridden:  by %d methods", n)
			}
		case srcmap.KField:
			if p.FieldDecl[t.ID] != none {
				add("access:      %s", accessWords(p.FieldAccess[t.ID], false))
			}
			r := s.reverse()
			reads, writes := 0, 0
			for _, i := range r.fSites[r.fOff[t.ID]:r.fOff[t.ID+1]] {
				if p.SiteKind[i] == program.SiteWrite {
					writes++
				} else {
					reads++
				}
			}
			add("references:  %d reads, %d writes", reads, writes)
		case srcmap.KClass:
			add("access:      %s", accessWords(p.ClassAccess[t.ID], false))
			if sup := p.ClassSuper[t.ID]; sup != none {
				add("extends:     %s", p.TypeDescriptor(sup))
			}
			for _, i := range p.Interfaces(t.ID) {
				add("implements:  %s", p.TypeDescriptor(i))
			}
			add("dex:         %s", p.Dexes[p.ClassDex[t.ID]])
			add("members:     %d methods, %d fields", len(p.Methods(t.ID)), len(p.Fields(t.ID)))
			bn := binaryName(p.ClassDescriptor(t.ID))
			if i, ok := s.report.classFbOf[bn]; ok {
				cf := s.report.ClassFallbacks[i]
				add("fallback:    class-level %s (order %s)", cf.Kind, cf.Order)
			}
			for _, c := range s.report.SynthesisedConstructors {
				if c == bn {
					add("note:        prints a constructor dex-rs synthesised")
				}
			}
		}
	}
	if by, ok := x.Absorber(srcmap.Member{Kind: t.Kind, ID: t.ID}); ok {
		add("hidden:      absorbed by %s", s.describe(by.Kind, by.ID))
	}
	// The comment printed right before the declaration: deobf notes, fallback notes.
	var comments []string
	for _, d := range ds {
		if tx, err := s.text(x.DeclFile[d]); err == nil {
			b := tx.LineByte(int(x.DeclLine[d])) + int(x.DeclCol[d])
			if b > len(tx.Src) {
				b = len(tx.Src)
			}
			if c := srcmap.CommentBefore(tx.Src, b); c != "" {
				comments = append(comments, c)
			}
		}
		out["location"] = s.declLoc(d)
		break
	}
	if len(comments) > 0 {
		add("")
		for _, c := range comments {
			lines = append(lines, strings.Split(c, "\n")...)
		}
	}
	out["lines"] = lines
	return out, nil
}
