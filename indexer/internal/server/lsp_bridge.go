package server

import (
	"fmt"
	"path/filepath"
	"sort"
	"strings"

	"dexrsnav/internal/index"
	"dexrsnav/internal/nav"
	"dexrsnav/internal/program"
	"dexrsnav/internal/srcmap"
)

// U16Pos is a 0-based line and 0-based UTF-16 character offset.
type U16Pos struct {
	Line int
	Char int
}

// U16Range is a half-open UTF-16 range.
type U16Range struct {
	Start U16Pos
	End   U16Pos
}

// LSPLoc is a UTF-16 location with optional selection/origin ranges.
type LSPLoc struct {
	File           string
	Range          U16Range
	SelectionRange U16Range
	OriginRange    *U16Range
	Kind           string
	Exact          bool
	Note           string
}

// LSPHoverResult is a Markdown hover payload and optional target range.
type LSPHoverResult struct {
	Markdown string
	Range    *U16Range
}

// LSPDocSymbol is a hierarchical document symbol.
type LSPDocSymbol struct {
	Name           string
	Detail         string
	Kind           int // LSP SymbolKind
	Range          U16Range
	SelectionRange U16Range
	Children       []LSPDocSymbol
}

// LSPWorkspaceSymbol is one workspace/symbol result.
type LSPWorkspaceSymbol struct {
	Name          string
	Kind          int
	ContainerName string
	File          string
	Range         U16Range
}

// LSPHighlight is one documentHighlight entry.
type LSPHighlight struct {
	Range U16Range
	Kind  int // 1=Text, 2=Read, 3=Write
}

// LSPHierarchyItem is a call or type hierarchy item.
type LSPHierarchyItem struct {
	Name           string
	Kind           int
	Detail         string
	File           string
	Range          U16Range
	SelectionRange U16Range
	MemberKind     string
	MemberID       uint32
}

// LSPCallEdge is an incoming or outgoing call hierarchy edge.
type LSPCallEdge struct {
	Item       LSPHierarchyItem
	FromRanges []U16Range
}

// LSPInlayHint is a single inlay hint.
type LSPInlayHint struct {
	Position U16Pos
	Label    string
	Kind     int // 1=Type, 2=Parameter
	Tooltip  string
	PadLeft  bool
	PadRight bool
}

// LSPCodeLens is a code lens attached to a declaration.
type LSPCodeLens struct {
	Range   U16Range
	Title   string
	Command string
	Args    []any
}

// LSPDiagnostic is a diagnostic published on a decompiled buffer.
type LSPDiagnostic struct {
	Range    U16Range
	Severity int // 1=Error, 2=Warning, 3=Information, 4=Hint
	Code     string
	Source   string
	Message  string
}

// LSP SymbolKind constants (LSP 3.17).
const (
	SymKindFile        = 1
	SymKindModule      = 2
	SymKindNamespace   = 3
	SymKindPackage     = 4
	SymKindClass       = 5
	SymKindMethod      = 6
	SymKindProperty    = 7
	SymKindField       = 8
	SymKindConstructor = 9
	SymKindEnum        = 10
	SymKindInterface   = 11
	SymKindFunction    = 12
	SymKindConstant    = 14
)

// Index returns the underlying index.
func (s *Server) Index() *index.Index { return s.x }

// Root returns the export root directory.
func (s *Server) Root() string { return s.root }

// ReportData returns the loaded report.json metadata.
func (s *Server) ReportData() *Report { return s.report }

// StatusData returns the status summary map.
func (s *Server) StatusData() any { return s.status() }

// HandleRequest runs a standard serve Request directly and returns its result.
func (s *Server) HandleRequest(req *Request) (any, error) {
	switch req.Op {
	case "status":
		return s.status(), nil
	case "outline":
		return s.outline(req)
	case "at":
		return s.at(req)
	case "definition":
		return s.definition(req)
	case "references":
		return s.references(req)
	case "implementations":
		return s.implementations(req)
	case "info":
		return s.info(req)
	case "search":
		return s.search(req)
	case "smali_target":
		return s.smaliTarget(req)
	case "smali_locate":
		return s.smaliLocate(req)
	case "from_smali":
		return s.fromSmali(req)
	case "fallbacks":
		return s.fallbacksOp(), nil
	case "report":
		return s.report, nil
	default:
		return nil, fmt.Errorf("unknown op %q", req.Op)
	}
}

func (s *Server) u16Range(f uint32, start, end uint32) U16Range {
	t, err := s.text(f)
	if err != nil {
		return U16Range{}
	}
	sl, sc := t.PosUTF16(start)
	el, ec := t.PosUTF16(end)
	return U16Range{Start: U16Pos{sl, sc}, End: U16Pos{el, ec}}
}

func (s *Server) declSelectionRange(d uint32) (U16Range, U16Range) {
	x := s.x
	f := x.DeclFile[d]
	full := s.u16Range(f, x.DeclStart[d], x.DeclEnd[d])
	sel := full
	t, err := s.text(f)
	if err != nil {
		return full, sel
	}
	// Try to locate the exact identifier on the declaration's first line.
	lineIdx := full.Start.Line
	line := t.Line(lineIdx)
	name := x.DeclName[d]
	if name != "" && name != "<clinit>" {
		// Convert full.Start.Char to byte offset on lineIdx.
		startByte := int(x.DeclCol[d])
		if startByte > len(line) {
			startByte = len(line)
		}
		if idx := indexWord(line[startByte:], name); idx >= 0 {
			bs := startByte + idx
			be := bs + len(name)
			_, sc := t.PosUTF16(t.ByteOffset(t.LineByte(lineIdx) + bs))
			_, ec := t.PosUTF16(t.ByteOffset(t.LineByte(lineIdx) + be))
			sel = U16Range{Start: U16Pos{lineIdx, sc}, End: U16Pos{lineIdx, ec}}
			return full, sel
		}
	}
	// Keep selectionRange on a single line (LSP spec requires selectionRange contained in range).
	if sel.End.Line > sel.Start.Line {
		sel.End = U16Pos{Line: sel.Start.Line, Char: len(line)}
	}
	return full, sel
}

func (s *Server) declLSPLoc(d uint32) LSPLoc {
	full, sel := s.declSelectionRange(d)
	return LSPLoc{
		File:           s.abs(s.x.Files[s.x.DeclFile[d]]),
		Range:          full,
		SelectionRange: sel,
		Exact:          true,
	}
}

func (s *Server) locToLSPLoc(l Loc) LSPLoc {
	f, err := s.fileOf(l.File)
	if err != nil {
		r := U16Range{
			Start: U16Pos{Line: max(0, l.Lnum-1), Char: max(0, l.Col)},
			End:   U16Pos{Line: max(0, l.EndLnum-1), Char: max(0, l.EndCol)},
		}
		return LSPLoc{File: l.File, Range: r, SelectionRange: r, Kind: l.Kind, Exact: l.Exact, Note: l.Note}
	}
	t, err := s.text(f)
	if err != nil {
		r := U16Range{
			Start: U16Pos{Line: max(0, l.Lnum-1), Char: max(0, l.Col)},
			End:   U16Pos{Line: max(0, l.EndLnum-1), Char: max(0, l.EndCol)},
		}
		return LSPLoc{File: l.File, Range: r, SelectionRange: r, Kind: l.Kind, Exact: l.Exact, Note: l.Note}
	}
	so := t.Offset(max(0, l.Lnum-1), max(0, l.Col))
	eo := t.Offset(max(0, l.EndLnum-1), max(0, l.EndCol))
	if eo < so {
		eo = so
	}
	sl, sc := t.PosUTF16(so)
	el, ec := t.PosUTF16(eo)
	r := U16Range{Start: U16Pos{sl, sc}, End: U16Pos{el, ec}}
	return LSPLoc{File: l.File, Range: r, SelectionRange: r, Kind: l.Kind, Exact: l.Exact, Note: l.Note}
}

// resolveUTF16 resolves the symbol under a UTF-16 position plus its origin span.
func (s *Server) resolveUTF16(file string, line, char int) (uint32, *srcmap.Text, uint32, sym, *U16Range, error) {
	f, err := s.fileOf(file)
	if err != nil {
		return 0, nil, 0, sym{}, nil, err
	}
	t, err := s.text(f)
	if err != nil {
		return 0, nil, 0, sym{}, nil, err
	}
	off := t.OffsetUTF16(line, char)
	word, ws, we := t.WordAtUTF16(line, char)
	var origin *U16Range
	if s.x.Nav != nil {
		if u, uerr := s.navUnit(f); uerr == nil && u != nil {
			if r := u.InnermostRef(off); r != nil {
				rng := s.u16Range(f, r.S, r.E)
				origin = &rng
			}
		}
	}
	if origin == nil && word != "" {
		rng := U16Range{Start: U16Pos{line, ws}, End: U16Pos{line, we}}
		origin = &rng
	}
	symRes, err := s.symAt(f, t, off, word)
	if err != nil {
		return f, t, off, sym{}, origin, err
	}
	return f, t, off, symRes, origin, nil
}

// LSPDefinition returns exact LocationLinks for textDocument/definition.
func (s *Server) LSPDefinition(file string, line, char int) ([]LSPLoc, error) {
	_, _, _, t, origin, err := s.resolveUTF16(file, line, char)
	if err != nil {
		return nil, err
	}
	locs, _ := s.definitionLocs(t)
	if !t.Exact && len(t.Candidates) > 1 {
		for _, d := range t.Candidates[1:] {
			locs = append(locs, s.declLoc(d))
		}
	}
	out := make([]LSPLoc, 0, len(locs))
	for _, l := range locs {
		ll := s.locToLSPLoc(l)
		// Upgrade to declaration full + selection range when pointing at a declaration.
		if t.ID != none && t.Kind != 0 {
			if ds := s.x.Decls(t.Kind, t.ID); len(ds) > 0 && len(locs) == len(ds) {
				for _, d := range ds {
					if s.abs(s.x.Files[s.x.DeclFile[d]]) == l.File && int(s.x.DeclLine[d])+1 == l.Lnum {
						full, sel := s.declSelectionRange(d)
						ll.Range = full
						ll.SelectionRange = sel
						break
					}
				}
			}
		}
		ll.OriginRange = origin
		out = append(out, ll)
	}
	return out, nil
}

// LSPTypeDefinition jumps to the declaring class of a field's type, a method's return type,
// or the class itself.
func (s *Server) LSPTypeDefinition(file string, line, char int) ([]LSPLoc, error) {
	_, _, _, t, origin, err := s.resolveUTF16(file, line, char)
	if err != nil {
		return nil, err
	}
	if t.Kind == 0 {
		return nil, nil
	}
	var targetDesc string
	n, p := s.x.Nav, s.x.Prog
	switch t.Kind {
	case srcmap.KClass:
		if t.ID != none {
			return s.LSPDefinition(file, line, char)
		}
		targetDesc = t.Outside
	case srcmap.KField:
		if t.ID != none {
			if n != nil {
				if _, _, d, ok := n.FieldParts(t.ID); ok {
					targetDesc = d
				}
			}
			if targetDesc == "" && p != nil && t.ID < uint32(len(p.FieldType)) {
				targetDesc = p.TypeDescriptor(p.FieldType[t.ID])
			}
		} else if i := strings.LastIndexByte(t.Outside, ':'); i >= 0 {
			targetDesc = t.Outside[i+1:]
		}
	case srcmap.KMethod:
		if t.ID != none {
			if n != nil {
				if _, _, proto, ok := n.MethodParts(t.ID); ok {
					if i := strings.LastIndexByte(proto, ')'); i >= 0 {
						targetDesc = proto[i+1:]
					}
				}
			}
			if targetDesc == "" && p != nil && t.ID < uint32(len(p.MethodProto)) {
				ret, _ := p.ProtoTypes(p.MethodProto[t.ID])
				if ret != none {
					targetDesc = p.TypeDescriptor(ret)
				}
			}
		} else if i := strings.LastIndexByte(t.Outside, ')'); i >= 0 {
			targetDesc = t.Outside[i+1:]
		}
	}
	targetDesc = strings.TrimLeft(targetDesc, "[")
	if !strings.HasPrefix(targetDesc, "L") {
		return nil, nil
	}
	var cid uint32 = none
	if n != nil {
		if id, ok := n.ClassByDesc(targetDesc); ok {
			cid = id
		}
	}
	if cid == none && p != nil {
		cid = p.ClassOfType(p.TypeByDescriptor(targetDesc))
	}
	if cid == none {
		return nil, nil
	}
	var out []LSPLoc
	for _, d := range s.x.Decls(srcmap.KClass, cid) {
		ll := s.declLSPLoc(d)
		ll.OriginRange = origin
		out = append(out, ll)
	}
	return out, nil
}

// LSPImplementations returns overriding methods or subtypes.
func (s *Server) LSPImplementations(file string, line, char int) ([]LSPLoc, error) {
	_, _, _, t, origin, err := s.resolveUTF16(file, line, char)
	if err != nil {
		return nil, err
	}
	p := s.x.Prog
	if p == nil || t.ID == none {
		return nil, nil
	}
	var out []LSPLoc
	switch t.Kind {
	case srcmap.KMethod:
		for _, o := range p.Overrides(t.ID) {
			for _, d := range s.x.Decls(srcmap.KMethod, o) {
				ll := s.declLSPLoc(d)
				ll.Kind = "override"
				ll.OriginRange = origin
				out = append(out, ll)
			}
		}
	case srcmap.KClass:
		for _, c := range p.Subtypes(p.ClassType[t.ID]) {
			for _, d := range s.x.Decls(srcmap.KClass, c) {
				ll := s.declLSPLoc(d)
				ll.Kind = "subtype"
				ll.OriginRange = origin
				out = append(out, ll)
			}
		}
	}
	return out, nil
}

// LSPReferences returns UTF-16 reference locations for textDocument/references.
func (s *Server) LSPReferences(file string, line, char int, includeDecl, includeSupers bool) ([]LSPLoc, error) {
	_, _, _, t, _, err := s.resolveUTF16(file, line, char)
	if err != nil {
		return nil, err
	}
	var out []LSPLoc
	if includeDecl && t.Kind != 0 && t.ID != none {
		for _, d := range s.x.Decls(t.Kind, t.ID) {
			ll := s.declLSPLoc(d)
			ll.Range = ll.SelectionRange
			ll.Kind = "decl"
			out = append(out, ll)
		}
	}
	if s.x.Nav != nil {
		locs, _ := s.navReferences(t, includeSupers)
		for _, l := range locs {
			out = append(out, s.locToLSPLoc(l))
		}
		return out, nil
	}
	if s.x.Prog == nil || t.Kind == 0 || t.ID == none {
		return out, nil
	}
	req := &Request{Target: &Target{Kind: kindWord(t.Kind), ID: t.ID}, IncludeSupers: includeSupers}
	resAny, err := s.references(req)
	if err != nil {
		return out, err
	}
	if m, ok := resAny.(map[string]any); ok {
		if items, ok := m["items"].([]Loc); ok {
			for _, l := range items {
				out = append(out, s.locToLSPLoc(l))
			}
		}
	}
	return out, nil
}

// LSPHover returns rich Markdown hover documentation for textDocument/hover.
func (s *Server) LSPHover(file string, line, char int) (*LSPHoverResult, error) {
	f, _, off, t, origin, err := s.resolveUTF16(file, line, char)
	if err != nil {
		return nil, err
	}
	x, p, n := s.x, s.x.Prog, s.x.Nav
	lang := "java"
	if strings.HasSuffix(x.Files[f], ".kt") {
		lang = "kotlin"
	}

	// If no symbol directly under cursor, check if hovering a string-decrypt fold.
	if t.Kind == 0 {
		if n != nil {
			if u, uerr := s.navUnit(f); uerr == nil && u != nil {
				if folds := u.FoldsAt(off); len(folds) > 0 {
					var sb strings.Builder
					sb.WriteString("### Decrypted / Folded Value\n\n")
					for _, fe := range folds {
						sb.WriteString("- `" + formatFold(fe) + "`\n")
					}
					rng := origin
					if folds[0].Start != nil && folds[0].End != nil {
						r := s.u16Range(f, *folds[0].Start, *folds[0].End)
						rng = &r
					}
					return &LSPHoverResult{Markdown: strings.TrimRight(sb.String(), "\n"), Range: rng}, nil
				}
			}
		}
		return nil, nil
	}

	var sb strings.Builder

	// Header code block (printed signature or descriptor)
	if t.ID == none {
		sb.WriteString("```" + lang + "\n")
		sb.WriteString(kindWord(t.Kind) + " " + t.Outside + "\n")
		sb.WriteString("```\n\n")
		sb.WriteString("*Declared outside the program (framework or library)*\n")
		if n != nil && t.NavTargetKind != 0 {
			if cnt := n.RefCountForTarget(t.NavTargetKind, t.NavTargetID); cnt > 0 {
				fmt.Fprintf(&sb, "\n- **References:** `%d` printed sites\n", cnt)
			}
		}
		return &LSPHoverResult{Markdown: strings.TrimRight(sb.String(), "\n"), Range: origin}, nil
	}

	ds := x.Decls(t.Kind, t.ID)
	header := ""
	if len(ds) > 0 {
		if h := x.DeclHead[ds[0]]; h != "" {
			header = h
		} else {
			header = kindWord(t.Kind) + " " + x.Display(ds[0])
		}
	} else {
		header = kindWord(t.Kind) + " " + s.describe(t.Kind, t.ID)
	}
	sb.WriteString("```" + lang + "\n" + header + "\n```\n")

	var bullets []string
	addB := func(label, val string) {
		if val != "" {
			bullets = append(bullets, fmt.Sprintf("- **%s:** %s", label, val))
		}
	}

	if desc := s.describe(t.Kind, t.ID); desc != "" {
		addB("Descriptor", "`"+desc+"`")
	}

	// Rename provenance
	if n != nil {
		switch t.Kind {
		case srcmap.KClass:
			if tid, ok := n.TypeByDesc(n.ClassDesc(t.ID)); ok {
				if rn, ok := n.ClassRenames[tid]; ok {
					addB("Renamed from", "`"+rn.Original+"`")
				}
			}
		case srcmap.KField:
			if rn, ok := n.FieldRenames[t.ID]; ok {
				addB("Renamed from", "`"+rn.Original+"`")
			}
		case srcmap.KMethod:
			if rn, ok := n.MethodRenames[t.ID]; ok {
				addB("Renamed from", "`"+rn.Original+"`")
			}
		}
	}

	// Exact method tier from nav.jsonl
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
				extra = append(extra, "type-bottom")
			}
			extra = append(extra, ti.Reasons...)
			val := "`" + ti.Tier + "`"
			if len(extra) > 0 {
				val += " (" + strings.Join(extra, ", ") + ")"
			}
			addB("Tier", val)
		}
	}

	if p != nil {
		switch t.Kind {
		case srcmap.KMethod:
			if p.MethodDecl[t.ID] != none {
				addB("Access", "`"+accessWords(p.MethodAccess[t.ID], true)+"`")
				if p.MethodCodeDex[t.ID] != none {
					addB("DEX", fmt.Sprintf("`%s` @ `0x%x`", p.Dexes[p.MethodCodeDex[t.ID]], p.MethodCodeOff[t.ID]))
				}
			}
			desc := p.MethodDescriptor(t.ID)
			if !hasNavTier {
				if i, ok := s.report.fallbackOf[desc]; ok {
					fb := s.report.Fallbacks[i]
					addB("Tier", fmt.Sprintf("`%d` (%s)", fb.Tier, strings.Join(fb.Reasons, ", ")))
				}
			}
			if i, ok := s.report.fallbackOf[desc]; ok {
				for _, d := range s.report.Fallbacks[i].Details {
					addB("Fallback", d)
				}
			}
			if i, ok := s.report.stageOf[desc]; ok {
				st := s.report.Stage.Methods[i]
				var parts []string
				for _, k := range []string{"outcome", "folds", "branches", "removals", "refusals"} {
					if v, ok := st[k]; ok {
						parts = append(parts, fmt.Sprintf("%s=%v", k, v))
					}
				}
				addB("Deobf", strings.Join(parts, ", "))
			}
			if n != nil {
				addB("References", fmt.Sprintf("`%d` printed call sites", n.RefCountForTarget(nav.TargetMethod, t.ID)))
			} else {
				lo, hi := p.Sites(t.ID)
				r := s.reverse()
				addB("References", fmt.Sprintf("`%d` callers · `%d` outgoing sites", r.mOff[t.ID+1]-r.mOff[t.ID], hi-lo))
			}
			if sups := p.Supers(t.ID); len(sups) > 0 {
				var names []string
				for _, sup := range sups {
					names = append(names, "`"+p.MethodDescriptor(sup)+"`")
				}
				addB("Overrides", strings.Join(names, ", "))
			}
			if ovs := len(p.Overrides(t.ID)); ovs > 0 {
				addB("Overridden by", fmt.Sprintf("`%d` method(s)", ovs))
			}
		case srcmap.KField:
			if p.FieldDecl[t.ID] != none {
				addB("Access", "`"+accessWords(p.FieldAccess[t.ID], false)+"`")
			}
			reads, writes := s.fieldRefCounts(t.ID)
			addB("References", fmt.Sprintf("`%d` reads, `%d` writes", reads, writes))
		case srcmap.KClass:
			addB("Access", "`"+accessWords(p.ClassAccess[t.ID], false)+"`")
			if sup := p.ClassSuper[t.ID]; sup != none {
				addB("Extends", "`"+p.TypeDescriptor(sup)+"`")
			}
			if ifaces := p.Interfaces(t.ID); len(ifaces) > 0 {
				var names []string
				for _, i := range ifaces {
					names = append(names, "`"+p.TypeDescriptor(i)+"`")
				}
				addB("Implements", strings.Join(names, ", "))
			}
			addB("DEX", fmt.Sprintf("`%s` (`%d` methods, `%d` fields)", p.Dexes[p.ClassDex[t.ID]], len(p.Methods(t.ID)), len(p.Fields(t.ID))))
			if subs := len(p.Subtypes(p.ClassType[t.ID])); subs > 0 {
				addB("Subtypes", fmt.Sprintf("`%d` class(es)", subs))
			}
		}
	} else if n != nil {
		switch t.Kind {
		case srcmap.KMethod:
			addB("References", fmt.Sprintf("`%d` printed call sites", n.RefCountForTarget(nav.TargetMethod, t.ID)))
		case srcmap.KField:
			reads, writes := s.fieldRefCounts(t.ID)
			addB("References", fmt.Sprintf("`%d` reads, `%d` writes", reads, writes))
		case srcmap.KClass:
			cnt := n.RefCountForTarget(nav.TargetClass, t.ID)
			for _, tid := range n.TypeIDsForElement(n.ClassDesc(t.ID)) {
				cnt += n.RefCountForTarget(nav.TargetType, tid)
			}
			addB("References", fmt.Sprintf("`%d` printed references", cnt))
		}
	}

	if by, ok := x.Absorber(srcmap.Member{Kind: t.Kind, ID: t.ID}); ok {
		addB("Hidden", "absorbed by `"+s.describe(by.Kind, by.ID)+"`")
	}

	if !t.Exact {
		addB("Match", "_"+t.How+"_")
	}

	if len(bullets) > 0 {
		sb.WriteString("\n---\n")
		sb.WriteString(strings.Join(bullets, "\n"))
		sb.WriteString("\n")
	}

	// String-decrypt folds
	if n != nil {
		var shownFolds []nav.FoldEntry
		if u, uerr := s.navUnit(f); uerr == nil && u != nil {
			shownFolds = u.FoldsAt(off)
		}
		if len(shownFolds) > 0 {
			sb.WriteString("\n---\n**String-decrypt folds:**\n")
			for _, fe := range shownFolds {
				sb.WriteString("- `" + formatFold(fe) + "`\n")
			}
		} else if t.Kind == srcmap.KMethod && len(ds) > 0 {
			if u, uerr := s.navUnit(x.DeclFile[ds[0]]); uerr == nil && u != nil {
				if mf := u.FoldsForMethod(t.ID); len(mf) > 0 {
					fmt.Fprintf(&sb, "\n---\n**String-decrypt folds (%d):**\n", len(mf))
					for i, fe := range mf {
						if i >= 5 {
							fmt.Fprintf(&sb, "- _...and %d more_\n", len(mf)-i)
							break
						}
						sb.WriteString("- `" + formatFold(fe) + "`\n")
					}
				}
			}
		}
	}

	return &LSPHoverResult{Markdown: strings.TrimRight(sb.String(), "\n"), Range: origin}, nil
}

func (s *Server) fieldRefCounts(fid uint32) (reads, writes int) {
	if n := s.x.Nav; n != nil {
		for _, rl := range n.RefsForTarget(nav.TargetField, fid) {
			if rl.Kind == "field_write" {
				writes++
			} else {
				reads++
			}
		}
		return reads, writes
	}
	if p := s.x.Prog; p != nil {
		r := s.reverse()
		for _, i := range r.fSites[r.fOff[fid]:r.fOff[fid+1]] {
			if p.SiteKind[i] == program.SiteWrite {
				writes++
			} else {
				reads++
			}
		}
	}
	return reads, writes
}

func (s *Server) declSymbolKind(d uint32) int {
	x, p := s.x, s.x.Prog
	k := x.DeclKind[d]
	if x.DeclSynth[d] {
		return SymKindConstructor
	}
	switch k {
	case srcmap.KClass:
		if p != nil && x.DeclID[d] < uint32(len(p.ClassAccess)) {
			acc := p.ClassAccess[x.DeclID[d]]
			if acc&0x200 != 0 {
				return SymKindInterface
			}
			if acc&0x4000 != 0 {
				return SymKindEnum
			}
		}
		return SymKindClass
	case srcmap.KMethod:
		if x.DeclName[d] == "<init>" || x.DeclName[d] == "<clinit>" {
			return SymKindConstructor
		}
		if o := x.DeclOuter[d]; o != none && x.DeclName[d] == x.DeclName[o] {
			return SymKindConstructor
		}
		return SymKindMethod
	case srcmap.KField:
		if p != nil && x.DeclID[d] < uint32(len(p.FieldAccess)) {
			acc := p.FieldAccess[x.DeclID[d]]
			if acc&0x18 == 0x18 { // static final
				return SymKindConstant
			}
		}
		return SymKindField
	}
	return SymKindClass
}

// LSPDocumentSymbols returns a hierarchical DocumentSymbol tree for file.
func (s *Server) LSPDocumentSymbols(file string) ([]LSPDocSymbol, error) {
	f, err := s.fileOf(file)
	if err != nil {
		return nil, err
	}
	x := s.x
	lo := sort.Search(len(x.DeclFile), func(i int) bool { return x.DeclFile[i] >= f })
	var indices []uint32
	for d := uint32(lo); d < uint32(len(x.DeclFile)) && x.DeclFile[d] == f; d++ {
		indices = append(indices, d)
	}
	if len(indices) == 0 {
		return []LSPDocSymbol{}, nil
	}

	nodes := make(map[uint32]*LSPDocSymbol, len(indices))
	childrenOf := make(map[uint32][]uint32)
	var roots []uint32

	for _, d := range indices {
		full, sel := s.declSelectionRange(d)
		name := x.DeclName[d]
		if name == "" {
			name = x.Display(d)
		}
		if x.DeclKind[d] == srcmap.KMethod && name != "<clinit>" {
			name += index.Params(x.DeclHead[d], name)
		} else if name == "<clinit>" {
			name = "static {}"
		}
		detail := x.Descriptor(d)
		nodes[d] = &LSPDocSymbol{
			Name:           name,
			Detail:         detail,
			Kind:           s.declSymbolKind(d),
			Range:          full,
			SelectionRange: sel,
		}
	}
	for _, d := range indices {
		outer := x.DeclOuter[d]
		if outer != none && nodes[outer] != nil {
			childrenOf[outer] = append(childrenOf[outer], d)
		} else {
			roots = append(roots, d)
		}
	}

	var build func(d uint32) LSPDocSymbol
	build = func(d uint32) LSPDocSymbol {
		n := *nodes[d]
		for _, ch := range childrenOf[d] {
			n.Children = append(n.Children, build(ch))
		}
		return n
	}

	out := make([]LSPDocSymbol, 0, len(roots))
	for _, r := range roots {
		out = append(out, build(r))
	}
	return out, nil
}

// LSPWorkspaceSymbols searches classes, methods, and fields across the entire export.
func (s *Server) LSPWorkspaceSymbols(query string, limit int) []LSPWorkspaceSymbol {
	if limit <= 0 {
		limit = 200
	}
	x := s.x
	q := strings.ToLower(strings.TrimSpace(query))

	type scored struct {
		score int
		d     uint32
	}
	var hits []scored
	for i := range x.DeclKind {
		d := uint32(i)
		if x.DeclSynth[d] {
			continue
		}
		if q == "" {
			if x.DeclKind[d] != srcmap.KClass {
				continue
			}
			hits = append(hits, scored{score: 1, d: d})
			if len(hits) >= limit {
				break
			}
			continue
		}
		name := strings.ToLower(x.DeclName[d])
		sc := 0
		if name == q {
			sc = 100
		} else if strings.HasPrefix(name, q) {
			sc = 80
		} else if strings.Contains(name, q) {
			sc = 60
		} else {
			disp := strings.ToLower(x.Display(d))
			if strings.Contains(disp, q) {
				sc = 40
			} else if desc := strings.ToLower(x.Descriptor(d)); desc != "" && strings.Contains(desc, q) {
				sc = 20
			}
		}
		if sc > 0 {
			if x.DeclKind[d] == srcmap.KClass {
				sc += 5
			}
			hits = append(hits, scored{score: sc, d: d})
			if len(hits) >= limit*4 {
				break
			}
		}
	}
	sort.SliceStable(hits, func(i, j int) bool {
		if hits[i].score != hits[j].score {
			return hits[i].score > hits[j].score
		}
		return len(x.DeclName[hits[i].d]) < len(x.DeclName[hits[j].d])
	})
	if len(hits) > limit {
		hits = hits[:limit]
	}
	out := make([]LSPWorkspaceSymbol, 0, len(hits))
	for _, h := range hits {
		d := h.d
		_, sel := s.declSelectionRange(d)
		container := ""
		if o := x.DeclOuter[d]; o != none {
			container = x.QualifiedName(o)
		} else {
			pkg := filepath.ToSlash(filepath.Dir(x.Files[x.DeclFile[d]]))
			if pkg != "." && pkg != "" {
				container = strings.ReplaceAll(pkg, "/", ".")
			}
		}
		name := x.DeclName[d]
		if x.DeclKind[d] == srcmap.KMethod && name != "<clinit>" {
			name += index.Params(x.DeclHead[d], name)
		}
		out = append(out, LSPWorkspaceSymbol{
			Name:          name,
			Kind:          s.declSymbolKind(d),
			ContainerName: container,
			File:          s.abs(x.Files[x.DeclFile[d]]),
			Range:         sel,
		})
	}
	return out
}

// LSPDocumentHighlights returns all occurrences of the symbol under cursor in the current file.
func (s *Server) LSPDocumentHighlights(file string, line, char int) ([]LSPHighlight, error) {
	f, _, _, t, _, err := s.resolveUTF16(file, line, char)
	if err != nil {
		return nil, err
	}
	if t.Kind == 0 {
		return nil, nil
	}
	n := s.x.Nav
	if n != nil {
		u, uerr := s.navUnit(f)
		if uerr != nil || u == nil {
			return nil, nil
		}
		// Build match set for this symbol.
		wantKind := t.NavTargetKind
		wantID := t.NavTargetID
		if wantKind == 0 && t.ID != none {
			switch t.Kind {
			case srcmap.KClass:
				wantKind = nav.TargetClass
				wantID = t.ID
			case srcmap.KMethod:
				wantKind = nav.TargetMethod
				wantID = t.ID
			case srcmap.KField:
				wantKind = nav.TargetField
				wantID = t.ID
			}
		}
		var classTypeIDs map[uint32]bool
		if t.Kind == srcmap.KClass && t.ID != none {
			if desc := n.ClassDesc(t.ID); desc != "" {
				classTypeIDs = map[uint32]bool{}
				for _, tid := range n.TypeIDsForElement(desc) {
					classTypeIDs[tid] = true
				}
			}
		}
		var out []LSPHighlight
		for _, r := range u.Refs {
			if len(r.T) != 1 {
				continue
			}
			rt := r.T[0]
			match := false
			if t.ID == none {
				match = rt == wantKind && r.ID == wantID
			} else {
				switch t.Kind {
				case srcmap.KClass:
					match = (rt == nav.TargetClass && r.ID == t.ID) || (rt == nav.TargetType && classTypeIDs[r.ID])
				case srcmap.KMethod:
					if rt == nav.TargetMethod {
						match = r.ID == t.ID || (s.x.Prog != nil && s.x.Prog.ResolveMethod(r.ID) == t.ID)
					}
				case srcmap.KField:
					if rt == nav.TargetField {
						match = r.ID == t.ID || (s.x.Prog != nil && s.x.Prog.ResolveField(r.ID) == t.ID)
					}
				}
			}
			if !match {
				continue
			}
			hlKind := 1 // Text
			switch r.K {
			case "field_read":
				hlKind = 2 // Read
			case "field_write":
				hlKind = 3 // Write
			}
			out = append(out, LSPHighlight{Range: s.u16Range(f, r.S, r.E), Kind: hlKind})
		}
		return out, nil
	}
	// Legacy fallback: filter references to the current file.
	refs, err := s.LSPReferences(file, line, char, true, false)
	if err != nil {
		return nil, err
	}
	absFile := s.abs(s.x.Files[f])
	var out []LSPHighlight
	for _, r := range refs {
		if r.File != absFile {
			continue
		}
		hlKind := 1
		if r.Kind == "read" {
			hlKind = 2
		} else if r.Kind == "write" {
			hlKind = 3
		}
		out = append(out, LSPHighlight{Range: r.Range, Kind: hlKind})
	}
	return out, nil
}

func (s *Server) hierarchyItemForDecl(d uint32) LSPHierarchyItem {
	x := s.x
	full, sel := s.declSelectionRange(d)
	name := x.Display(d)
	return LSPHierarchyItem{
		Name:           name,
		Kind:           s.declSymbolKind(d),
		Detail:         x.Descriptor(d),
		File:           s.abs(x.Files[x.DeclFile[d]]),
		Range:          full,
		SelectionRange: sel,
		MemberKind:     kindWord(x.DeclKind[d]),
		MemberID:       x.DeclID[d],
	}
}

// enclosingMethodDecl finds the method declaration enclosing UTF-16 offset off in file f.
func (s *Server) enclosingMethodDecl(f uint32, off uint32) uint32 {
	x := s.x
	lo := sort.Search(len(x.DeclFile), func(i int) bool { return x.DeclFile[i] >= f })
	var best uint32 = none
	var bestLen uint32 = ^uint32(0)
	for d := uint32(lo); d < uint32(len(x.DeclFile)) && x.DeclFile[d] == f; d++ {
		if x.DeclKind[d] != srcmap.KMethod {
			continue
		}
		if x.DeclStart[d] <= off && off < x.DeclEnd[d] {
			l := x.DeclEnd[d] - x.DeclStart[d]
			if l < bestLen {
				best, bestLen = d, l
			}
		}
	}
	return best
}

// LSPPrepareCallHierarchy prepares call hierarchy for the method at cursor (or enclosing method).
func (s *Server) LSPPrepareCallHierarchy(file string, line, char int) ([]LSPHierarchyItem, error) {
	f, _, off, t, _, err := s.resolveUTF16(file, line, char)
	if err != nil {
		return nil, err
	}
	if t.Kind == srcmap.KMethod && t.ID != none {
		if ds := s.x.Decls(srcmap.KMethod, t.ID); len(ds) > 0 {
			return []LSPHierarchyItem{s.hierarchyItemForDecl(ds[0])}, nil
		}
	}
	if d := s.enclosingMethodDecl(f, off); d != none {
		return []LSPHierarchyItem{s.hierarchyItemForDecl(d)}, nil
	}
	return nil, nil
}

// LSPIncomingCalls returns callers of method mid, grouped by caller method.
func (s *Server) LSPIncomingCalls(mid uint32) []LSPCallEdge {
	x := s.x
	type bucket struct {
		decl   uint32
		ranges []U16Range
	}
	byCaller := map[uint32]*bucket{}
	var order []uint32

	addCall := func(callerDecl uint32, rng U16Range) {
		b, ok := byCaller[callerDecl]
		if !ok {
			b = &bucket{decl: callerDecl}
			byCaller[callerDecl] = b
			order = append(order, callerDecl)
		}
		b.ranges = append(b.ranges, rng)
	}

	if x.Nav != nil {
		var rls []nav.RefLoc
		rls = append(rls, x.Nav.RefsForTarget(nav.TargetMethod, mid)...)
		if p := x.Prog; p != nil {
			for _, other := range x.Nav.MethodRefs.Keys {
				if other != mid && p.ResolveMethod(other) == mid {
					rls = append(rls, x.Nav.RefsForTarget(nav.TargetMethod, other)...)
				}
			}
		}
		for _, rl := range rls {
			caller := s.enclosingMethodDecl(rl.File, rl.Start)
			if caller == none {
				continue
			}
			addCall(caller, s.u16Range(rl.File, rl.Start, rl.End))
		}
	} else if x.Prog != nil {
		r := s.reverse()
		for _, siteIdx := range r.mSites[r.mOff[mid]:r.mOff[mid+1]] {
			callerMid := r.siteMethod[siteIdx]
			ds := x.Decls(srcmap.KMethod, callerMid)
			if len(ds) == 0 {
				continue
			}
			locs := s.siteLocs(callerMid, siteIdx, 0, "")
			for _, l := range locs {
				addCall(ds[0], s.locToLSPLoc(l).Range)
			}
		}
	}

	out := make([]LSPCallEdge, 0, len(order))
	for _, cd := range order {
		b := byCaller[cd]
		out = append(out, LSPCallEdge{
			Item:       s.hierarchyItemForDecl(b.decl),
			FromRanges: b.ranges,
		})
	}
	return out
}

// LSPOutgoingCalls returns methods called inside method mid.
func (s *Server) LSPOutgoingCalls(mid uint32) []LSPCallEdge {
	x := s.x
	ds := x.Decls(srcmap.KMethod, mid)
	if len(ds) == 0 {
		return nil
	}
	d := ds[0]
	f := x.DeclFile[d]
	start, end := x.DeclStart[d], x.DeclEnd[d]

	type bucket struct {
		decl   uint32
		ranges []U16Range
	}
	byCallee := map[uint32]*bucket{}
	var order []uint32

	addCall := func(calleeDecl uint32, rng U16Range) {
		b, ok := byCallee[calleeDecl]
		if !ok {
			b = &bucket{decl: calleeDecl}
			byCallee[calleeDecl] = b
			order = append(order, calleeDecl)
		}
		b.ranges = append(b.ranges, rng)
	}

	if x.Nav != nil {
		if u, err := s.navUnit(f); err == nil && u != nil {
			for _, r := range u.Refs {
				if r.IsDecl() || r.S < start || r.E > end || r.T != "m" {
					continue
				}
				targetMid := r.ID
				if len(x.Decls(srcmap.KMethod, targetMid)) == 0 && x.Prog != nil {
					if resolved := x.Prog.ResolveMethod(targetMid); resolved != none {
						targetMid = resolved
					}
				}
				cds := x.Decls(srcmap.KMethod, targetMid)
				if len(cds) == 0 {
					continue
				}
				addCall(cds[0], s.u16Range(f, r.S, r.E))
			}
		}
	} else if x.Prog != nil {
		p := x.Prog
		lo, hi := p.Sites(mid)
		for i := lo; i < hi; i++ {
			k := p.SiteKind[i]
			if k != program.SiteCall && k != program.SiteLambda && k != program.SiteHandle {
				continue
			}
			targetMid := p.ResolveMethod(p.SiteTarget[i])
			if targetMid == none {
				continue
			}
			cds := x.Decls(srcmap.KMethod, targetMid)
			if len(cds) == 0 {
				continue
			}
			for _, l := range s.siteLocs(mid, i, 0, "") {
				addCall(cds[0], s.locToLSPLoc(l).Range)
			}
		}
	}

	out := make([]LSPCallEdge, 0, len(order))
	for _, cd := range order {
		b := byCallee[cd]
		out = append(out, LSPCallEdge{
			Item:       s.hierarchyItemForDecl(b.decl),
			FromRanges: b.ranges,
		})
	}
	return out
}

// LSPPrepareTypeHierarchy prepares type hierarchy for the class at cursor (or enclosing class).
func (s *Server) LSPPrepareTypeHierarchy(file string, line, char int) ([]LSPHierarchyItem, error) {
	f, _, off, t, _, err := s.resolveUTF16(file, line, char)
	if err != nil {
		return nil, err
	}
	if t.Kind == srcmap.KClass && t.ID != none {
		if ds := s.x.Decls(srcmap.KClass, t.ID); len(ds) > 0 {
			return []LSPHierarchyItem{s.hierarchyItemForDecl(ds[0])}, nil
		}
	}
	// Enclosing class
	x := s.x
	lo := sort.Search(len(x.DeclFile), func(i int) bool { return x.DeclFile[i] >= f })
	var best uint32 = none
	var bestLen uint32 = ^uint32(0)
	for d := uint32(lo); d < uint32(len(x.DeclFile)) && x.DeclFile[d] == f; d++ {
		if x.DeclKind[d] != srcmap.KClass || x.DeclSynth[d] {
			continue
		}
		if x.DeclStart[d] <= off && off < x.DeclEnd[d] {
			l := x.DeclEnd[d] - x.DeclStart[d]
			if l < bestLen {
				best, bestLen = d, l
			}
		}
	}
	if best != none {
		return []LSPHierarchyItem{s.hierarchyItemForDecl(best)}, nil
	}
	return nil, nil
}

// LSPSupertypes returns direct supertypes (superclass + interfaces) declared in the program.
func (s *Server) LSPSupertypes(cid uint32) []LSPHierarchyItem {
	p := s.x.Prog
	if p == nil || cid >= uint32(len(p.ClassType)) {
		return nil
	}
	var out []LSPHierarchyItem
	addType := func(ty uint32) {
		if ty == none {
			return
		}
		sc := p.ClassOfType(ty)
		if sc == none {
			return
		}
		if ds := s.x.Decls(srcmap.KClass, sc); len(ds) > 0 {
			out = append(out, s.hierarchyItemForDecl(ds[0]))
		}
	}
	addType(p.ClassSuper[cid])
	for _, ifc := range p.Interfaces(cid) {
		addType(ifc)
	}
	return out
}

// LSPSubtypes returns subtypes declared in the program.
func (s *Server) LSPSubtypes(cid uint32) []LSPHierarchyItem {
	p := s.x.Prog
	if p == nil || cid >= uint32(len(p.ClassType)) {
		return nil
	}
	var out []LSPHierarchyItem
	for _, sc := range p.Subtypes(p.ClassType[cid]) {
		if ds := s.x.Decls(srcmap.KClass, sc); len(ds) > 0 {
			out = append(out, s.hierarchyItemForDecl(ds[0]))
		}
	}
	return out
}

// LSPInlayHints produces subtle inlay hints for renamed declarations and fallback tiers.
func (s *Server) LSPInlayHints(file string, startLine, endLine int) ([]LSPInlayHint, error) {
	f, err := s.fileOf(file)
	if err != nil {
		return nil, err
	}
	x, n := s.x, s.x.Nav
	if n == nil {
		return nil, nil
	}
	var hints []LSPInlayHint
	lo := sort.Search(len(x.DeclFile), func(i int) bool { return x.DeclFile[i] >= f })
	for d := uint32(lo); d < uint32(len(x.DeclFile)) && x.DeclFile[d] == f; d++ {
		if x.DeclSynth[d] {
			continue
		}
		dl := int(x.DeclLine[d])
		if dl < startLine || dl > endLine {
			continue
		}
		_, sel := s.declSelectionRange(d)
		// Rename provenance hint
		var orig string
		switch x.DeclKind[d] {
		case srcmap.KClass:
			if tid, ok := n.TypeByDesc(n.ClassDesc(x.DeclID[d])); ok {
				if rn, ok := n.ClassRenames[tid]; ok && rn.Original != rn.Printed {
					orig = rn.Original
				}
			}
		case srcmap.KField:
			if rn, ok := n.FieldRenames[x.DeclID[d]]; ok && rn.Original != rn.Printed {
				orig = rn.Original
			}
		case srcmap.KMethod:
			if rn, ok := n.MethodRenames[x.DeclID[d]]; ok && rn.Original != rn.Printed {
				orig = rn.Original
			}
		}
		if orig != "" {
			hints = append(hints, LSPInlayHint{
				Position: sel.End,
				Label:    "← " + orig,
				Kind:     1,
				Tooltip:  "Renamed by smart-naming from original DEX name `" + orig + "`",
				PadLeft:  true,
			})
		}
		// Fallback tier hint on methods
		if x.DeclKind[d] == srcmap.KMethod {
			if ti, ok := n.Tiers[x.DeclID[d]]; ok && (ti.Tier == "listing" || ti.Tier == "bytecode" || ti.Bottom) {
				lbl := "tier:" + ti.Tier
				if ti.Bottom {
					lbl += " (bottom)"
				}
				tip := "Decompiled at fallback tier " + ti.Tier
				if len(ti.Reasons) > 0 {
					tip += " (" + strings.Join(ti.Reasons, ", ") + ")"
				}
				hints = append(hints, LSPInlayHint{
					Position: sel.End,
					Label:    "[" + lbl + "]",
					Kind:     1,
					Tooltip:  tip,
					PadLeft:  true,
				})
			}
		}
	}
	return hints, nil
}

// LSPCodeLenses returns reference and override counts on declarations in file.
func (s *Server) LSPCodeLenses(file string) ([]LSPCodeLens, error) {
	f, err := s.fileOf(file)
	if err != nil {
		return nil, err
	}
	x, n, p := s.x, s.x.Nav, s.x.Prog
	if n == nil && p == nil {
		return nil, nil
	}
	var lenses []LSPCodeLens
	lo := sort.Search(len(x.DeclFile), func(i int) bool { return x.DeclFile[i] >= f })
	for d := uint32(lo); d < uint32(len(x.DeclFile)) && x.DeclFile[d] == f; d++ {
		if x.DeclSynth[d] {
			continue
		}
		_, sel := s.declSelectionRange(d)
		id := x.DeclID[d]
		switch x.DeclKind[d] {
		case srcmap.KMethod:
			cnt := 0
			if n != nil {
				cnt = n.RefCountForTarget(nav.TargetMethod, id)
			} else if p != nil {
				r := s.reverse()
				cnt = int(r.mOff[id+1] - r.mOff[id])
			}
			label := "1 reference"
			if cnt != 1 {
				label = fmt.Sprintf("%d references", cnt)
			}
			lenses = append(lenses, LSPCodeLens{
				Range:   sel,
				Title:   label,
				Command: "dexrs.references",
				Args:    []any{s.abs(x.Files[f]), sel.Start.Line, sel.Start.Char},
			})
			if p != nil {
				if ovs := len(p.Overrides(id)); ovs > 0 {
					ovLabel := "1 override"
					if ovs > 1 {
						ovLabel = fmt.Sprintf("%d overrides", ovs)
					}
					lenses = append(lenses, LSPCodeLens{
						Range:   sel,
						Title:   ovLabel,
						Command: "dexrs.implementations",
						Args:    []any{s.abs(x.Files[f]), sel.Start.Line, sel.Start.Char},
					})
				}
			}
		case srcmap.KClass:
			cnt := 0
			if n != nil {
				cnt = n.RefCountForTarget(nav.TargetClass, id)
				for _, tid := range n.TypeIDsForElement(n.ClassDesc(id)) {
					cnt += n.RefCountForTarget(nav.TargetType, tid)
				}
			}
			if cnt > 0 {
				label := "1 reference"
				if cnt > 1 {
					label = fmt.Sprintf("%d references", cnt)
				}
				lenses = append(lenses, LSPCodeLens{
					Range:   sel,
					Title:   label,
					Command: "dexrs.references",
					Args:    []any{s.abs(x.Files[f]), sel.Start.Line, sel.Start.Char},
				})
			}
			if p != nil && id < uint32(len(p.ClassType)) {
				if subs := len(p.Subtypes(p.ClassType[id])); subs > 0 {
					subLabel := "1 subtype"
					if subs > 1 {
						subLabel = fmt.Sprintf("%d subtypes", subs)
					}
					lenses = append(lenses, LSPCodeLens{
						Range:   sel,
						Title:   subLabel,
						Command: "dexrs.implementations",
						Args:    []any{s.abs(x.Files[f]), sel.Start.Line, sel.Start.Char},
					})
				}
			}
		}
	}
	return lenses, nil
}

// LSPDiagnostics returns clean diagnostics for fallback methods and class fallbacks in file.
func (s *Server) LSPDiagnostics(file string) ([]LSPDiagnostic, error) {
	f, err := s.fileOf(file)
	if err != nil {
		return nil, err
	}
	x, n := s.x, s.x.Nav
	var diags []LSPDiagnostic
	lo := sort.Search(len(x.DeclFile), func(i int) bool { return x.DeclFile[i] >= f })
	for d := uint32(lo); d < uint32(len(x.DeclFile)) && x.DeclFile[d] == f; d++ {
		if x.DeclSynth[d] {
			continue
		}
		_, sel := s.declSelectionRange(d)
		switch x.DeclKind[d] {
		case srcmap.KMethod:
			if n != nil {
				if ti, ok := n.Tiers[x.DeclID[d]]; ok && (ti.Tier == "listing" || ti.Tier == "bytecode" || ti.Bottom) {
					sev := 3 // Info
					if ti.Tier == "bytecode" {
						sev = 2 // Warning
					}
					msg := fmt.Sprintf("Decompiled at fallback tier %s", ti.Tier)
					if len(ti.Reasons) > 0 {
						msg += ": " + strings.Join(ti.Reasons, ", ")
					}
					if ti.Bottom {
						msg += " (type-bottom)"
					}
					if desc := s.describe(srcmap.KMethod, x.DeclID[d]); desc != "" {
						if idx, ok := s.report.fallbackOf[desc]; ok && len(s.report.Fallbacks[idx].Details) > 0 {
							msg += " — " + strings.Join(s.report.Fallbacks[idx].Details, "; ")
						}
					}
					diags = append(diags, LSPDiagnostic{
						Range:    sel,
						Severity: sev,
						Code:     "tier-" + ti.Tier,
						Source:   "dexrs",
						Message:  msg,
					})
					continue
				}
			}
			// Fallback to report.json when nav.jsonl is absent.
			if desc := s.describe(srcmap.KMethod, x.DeclID[d]); desc != "" {
				if idx, ok := s.report.fallbackOf[desc]; ok {
					fb := s.report.Fallbacks[idx]
					sev := 3
					if fb.Tier >= 4 {
						sev = 2
					}
					msg := fmt.Sprintf("Decompiled at fallback tier %d", fb.Tier)
					if len(fb.Reasons) > 0 {
						msg += ": " + strings.Join(fb.Reasons, ", ")
					}
					if len(fb.Details) > 0 {
						msg += " — " + strings.Join(fb.Details, "; ")
					}
					diags = append(diags, LSPDiagnostic{
						Range:    sel,
						Severity: sev,
						Code:     fmt.Sprintf("tier-%d", fb.Tier),
						Source:   "dexrs",
						Message:  msg,
					})
				}
			}
		case srcmap.KClass:
			if desc := s.describe(srcmap.KClass, x.DeclID[d]); desc != "" {
				bn := binaryName(desc)
				if idx, ok := s.report.classFbOf[bn]; ok {
					cf := s.report.ClassFallbacks[idx]
					diags = append(diags, LSPDiagnostic{
						Range:    sel,
						Severity: 3,
						Code:     "class-fallback",
						Source:   "dexrs",
						Message:  fmt.Sprintf("Class-level fallback: %s (order %s)", cf.Kind, cf.Order),
					})
				}
			}
		}
	}
	return diags, nil
}

// fallbacksOp returns all tier 3/4 fallback methods and class fallbacks with exact locations.
func (s *Server) fallbacksOp() map[string]any {
	x, n := s.x, s.x.Nav
	var items []Loc
	seen := map[uint32]bool{}

	if n != nil {
		for mid, ti := range n.Tiers {
			if ti.Tier != "listing" && ti.Tier != "bytecode" && !ti.Bottom {
				continue
			}
			ds := x.Decls(srcmap.KMethod, mid)
			if len(ds) == 0 {
				continue
			}
			seen[mid] = true
			l := s.declLoc(ds[0])
			l.Kind = ti.Tier
			l.Exact = true
			var parts []string
			if len(ti.Reasons) > 0 {
				parts = append(parts, strings.Join(ti.Reasons, ", "))
			}
			if ti.Bottom {
				parts = append(parts, "type-bottom")
			}
			l.Note = strings.Join(parts, "; ")
			items = append(items, l)
		}
	}
	for _, fb := range s.report.Fallbacks {
		var mid uint32 = none
		if owner, rest, ok := strings.Cut(fb.Method, "->"); ok {
			if i := strings.IndexByte(rest, '('); i >= 0 {
				name, proto := rest[:i], rest[i:]
				if n != nil {
					if id, ok := n.MethodByDesc(owner, name, proto); ok {
						mid = id
					}
				}
				if mid == none && x.Prog != nil {
					mid = x.Prog.MethodByDescriptor(owner, name, proto)
				}
			}
		}
		if mid == none || seen[mid] {
			continue
		}
		ds := x.Decls(srcmap.KMethod, mid)
		if len(ds) == 0 {
			continue
		}
		seen[mid] = true
		l := s.declLoc(ds[0])
		l.Kind = fmt.Sprintf("tier-%d", fb.Tier)
		l.Exact = true
		l.Note = strings.Join(fb.Reasons, ", ")
		items = append(items, l)
	}
	return map[string]any{"items": sortLocs(items), "count": len(items)}
}
