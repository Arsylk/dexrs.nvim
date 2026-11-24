package server

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"dexrsnav/internal/nav"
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

func formatFold(fe nav.FoldEntry) string {
	var parts []string
	parts = append(parts, fmt.Sprintf("@0x%x %s", fe.At, fe.Fold.Kind))
	if len(fe.Fold.Value) > 0 && string(fe.Fold.Value) != "null" {
		parts = append(parts, "value="+string(fe.Fold.Value))
	}
	if len(fe.Fold.Root) > 0 && string(fe.Fold.Root) != "null" {
		parts = append(parts, "root="+string(fe.Fold.Root))
	}
	if fe.Fold.Assumption != nil && *fe.Fold.Assumption != "" {
		parts = append(parts, "assumption="+*fe.Fold.Assumption)
	}
	return strings.Join(parts, " ")
}

// info describes the member at the cursor (or the given target).
func (s *Server) info(req *Request) (any, error) {
	t, err := s.reqSym(req)
	if err != nil {
		return nil, err
	}
	var curFile uint32 = none
	var curOff uint32
	if req.Target == nil {
		if f, _, off, perr := s.position(req); perr == nil {
			curFile, curOff = f, off
		}
	}
	// Info is about the member the cursor is in when it names nothing more precise.
	if t.Kind == 0 && req.Target == nil && curFile != none {
		if m, err := s.srcMap(curFile); err == nil {
			if i := m.Innermost(curOff, func(sp srcmap.Span) bool { return sp.Kind != srcmap.KExpr }); i >= 0 {
				sp := m.Spans[i]
				t = sym{Kind: sp.Kind, ID: sp.ID, Exact: true, How: "the declaration the cursor is in"}
			}
		}
	}
	x, p, n := s.x, s.x.Prog, s.x.Nav
	out := map[string]any{"target": s.symJSON(t)}
	var lines []string
	add := func(format string, args ...any) { lines = append(lines, fmt.Sprintf(format, args...)) }
	if t.Kind == 0 {
		// Even when no symbol sits directly under the cursor, show a string-decrypt fold if hovering one.
		if n != nil && curFile != none {
			if u, err := s.navUnit(curFile); err == nil && u != nil {
				if folds := u.FoldsAt(curOff); len(folds) > 0 {
					for _, fe := range folds {
						add("fold:        %s", formatFold(fe))
					}
					out["lines"] = lines
					return out, nil
				}
			}
		}
		return map[string]any{"target": s.symJSON(t), "lines": []string{"Nothing under the cursor (" + t.How + ")"}}, nil
	}
	if t.ID == none {
		add("%s %s", kindWord(t.Kind), t.Outside)
		add("declared outside the program (framework or library)")
		if n != nil && t.NavTargetKind != 0 {
			if cnt := n.RefCountForTarget(t.NavTargetKind, t.NavTargetID); cnt > 0 {
				add("references:  %d printed sites in this export", cnt)
			}
		}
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
	if desc := s.describe(t.Kind, t.ID); desc != "" {
		add("descriptor:  %s", desc)
	}
	// Rename provenance from nav.jsonl.
	if n != nil {
		switch t.Kind {
		case srcmap.KClass:
			if tid, ok := n.TypeByDesc(n.ClassDesc(t.ID)); ok {
				if rn, ok := n.ClassRenames[tid]; ok {
					add("renamed:     from %s", rn.Original)
				}
			}
		case srcmap.KField:
			if rn, ok := n.FieldRenames[t.ID]; ok {
				add("renamed:     from %s", rn.Original)
			}
		case srcmap.KMethod:
			if rn, ok := n.MethodRenames[t.ID]; ok {
				add("renamed:     from %s", rn.Original)
			}
		}
	}
	// Exact method tier from nav.jsonl (overrides report.json's "1 or 2" guesswork).
	hasNavTier := false
	if n != nil && t.Kind == srcmap.KMethod {
		if ti, ok := n.Tiers[t.ID]; ok {
			hasNavTier = true
			extra := []string{}
			if !ti.HasCode {
				extra = append(extra, "no code")
			}
			if ti.Hidden != nil && *ti.Hidden != "" {
				extra = append(extra, "hidden: "+*ti.Hidden)
			}
			if ti.Bottom {
				extra = append(extra, "bottom")
			}
			extra = append(extra, ti.Reasons...)
			if len(extra) > 0 {
				add("tier:        %s (%s)", ti.Tier, strings.Join(extra, ", "))
			} else {
				add("tier:        %s", ti.Tier)
			}
		}
	}
	if p != nil {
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
			if !hasNavTier {
				if i, ok := s.report.fallbackOf[desc]; ok {
					fb := s.report.Fallbacks[i]
					add("tier:        %d (%s)", fb.Tier, strings.Join(fb.Reasons, ", "))
					for _, d := range fb.Details {
						add("             %s", d)
					}
				} else if p.MethodCodeDex[t.ID] != none {
					add("tier:        1 or 2 (report.json lists only tiers 3 and 4 as fallbacks)")
				}
			} else if i, ok := s.report.fallbackOf[desc]; ok {
				for _, d := range s.report.Fallbacks[i].Details {
					add("             %s", d)
				}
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
			if n != nil {
				add("references:  %d printed call sites", n.RefCountForTarget(nav.TargetMethod, t.ID))
			} else {
				lo, hi := p.Sites(t.ID)
				r := s.reverse()
				add("references:  %d sites in its code; called from %d sites", hi-lo, r.mOff[t.ID+1]-r.mOff[t.ID])
			}
			for _, sup := range p.Supers(t.ID) {
				add("overrides:   %s", p.MethodDescriptor(sup))
			}
			if nOverrides := len(p.Overrides(t.ID)); nOverrides > 0 {
				add("overridden:  by %d methods", nOverrides)
			}
		case srcmap.KField:
			if p.FieldDecl[t.ID] != none {
				add("access:      %s", accessWords(p.FieldAccess[t.ID], false))
			}
			if n != nil {
				reads, writes := 0, 0
				for _, rl := range n.RefsForTarget(nav.TargetField, t.ID) {
					if rl.Kind == "field_write" {
						writes++
					} else {
						reads++
					}
				}
				add("references:  %d reads, %d writes", reads, writes)
			} else {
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
			}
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
	} else if n != nil {
		// Exact nav-only counts when no APK/DEX input is attached.
		switch t.Kind {
		case srcmap.KMethod:
			add("references:  %d printed call sites", n.RefCountForTarget(nav.TargetMethod, t.ID))
		case srcmap.KField:
			reads, writes := 0, 0
			for _, rl := range n.RefsForTarget(nav.TargetField, t.ID) {
				if rl.Kind == "field_write" {
					writes++
				} else {
					reads++
				}
			}
			add("references:  %d reads, %d writes", reads, writes)
		case srcmap.KClass:
			cnt := n.RefCountForTarget(nav.TargetClass, t.ID)
			for _, tid := range n.TypeIDsForElement(n.ClassDesc(t.ID)) {
				cnt += n.RefCountForTarget(nav.TargetType, tid)
			}
			add("references:  %d printed references", cnt)
		}
	}
	// String-decrypt fold details from nav.jsonl (hovering a folded range, or summary for a method).
	if n != nil {
		var shownFolds []nav.FoldEntry
		if curFile != none {
			if u, err := s.navUnit(curFile); err == nil && u != nil {
				shownFolds = u.FoldsAt(curOff)
			}
		}
		if len(shownFolds) > 0 {
			for _, fe := range shownFolds {
				add("fold:        %s", formatFold(fe))
			}
		} else if t.Kind == srcmap.KMethod && len(ds) > 0 {
			if u, err := s.navUnit(x.DeclFile[ds[0]]); err == nil && u != nil {
				if mf := u.FoldsForMethod(t.ID); len(mf) > 0 {
					add("folds:       %d string-decrypt fold(s)", len(mf))
					for i, fe := range mf {
						if i >= 5 {
							add("             ... and %d more", len(mf)-i)
							break
						}
						add("             %s", formatFold(fe))
					}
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
