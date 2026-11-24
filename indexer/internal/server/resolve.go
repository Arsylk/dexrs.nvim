package server

import (
	"fmt"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"dexrsnav/internal/dex"
	"dexrsnav/internal/index"
	"dexrsnav/internal/nav"
	"dexrsnav/internal/program"
	"dexrsnav/internal/srcmap"
)

const none = program.None

// sym is what the cursor names.
type sym struct {
	Kind uint8  // srcmap.KClass / KMethod / KField, 0 for nothing
	ID   uint32 // ClassId, MethodId or FieldId of a program declaration; none when outside
	// Outside the program: the descriptor of the referenced member or type.
	Outside string
	// Exact is false for a name-based guess.
	Exact bool
	// How explains how the target was found.
	How string
	// Candidates holds further declarations for a name-based guess (decl indices).
	Candidates []uint32
	// Site is the reference instruction the cursor's expression came from, when any.
	SiteMethod, SiteCU uint32
	Op                 string
	// NavTarget records the raw (t, id) from nav.jsonl when resolved through nav.jsonl.
	NavTargetKind byte
	NavTargetID   uint32
}

func kindWord(k uint8) string { return srcmap.KindName(k) }

func parseKind(s string) uint8 {
	switch s {
	case "class":
		return srcmap.KClass
	case "method":
		return srcmap.KMethod
	case "field":
		return srcmap.KField
	}
	return 0
}

func (s *Server) describe(k uint8, id uint32) string {
	if n := s.x.Nav; n != nil {
		switch k {
		case srcmap.KClass:
			if desc := n.ClassDesc(id); desc != "" {
				return desc
			}
		case srcmap.KMethod:
			if desc := n.MethodDescriptor(id); desc != "" {
				return desc
			}
		case srcmap.KField:
			if desc := n.FieldDescriptor(id); desc != "" {
				return desc
			}
		}
	}
	p := s.x.Prog
	if p == nil {
		if ds := s.x.Decls(k, id); len(ds) > 0 {
			return s.x.Display(ds[0])
		}
		return fmt.Sprintf("%s#%d", kindWord(k), id)
	}
	switch k {
	case srcmap.KClass:
		return p.ClassDescriptor(id)
	case srcmap.KMethod:
		return p.MethodDescriptor(id)
	case srcmap.KField:
		return p.FieldDescriptor(id)
	}
	return ""
}

func (s *Server) symJSON(t sym) map[string]any {
	out := map[string]any{"kind": kindWord(t.Kind), "exact": t.Exact, "how": t.How}
	if t.Kind == 0 {
		out["kind"] = "none"
	}
	if t.ID != none && t.Kind != 0 {
		out["id"] = t.ID
		out["descriptor"] = s.describe(t.Kind, t.ID)
		if ds := s.x.Decls(t.Kind, t.ID); len(ds) > 0 {
			out["name"] = s.x.Display(ds[0])
		}
	}
	if t.Outside != "" {
		out["outside"] = t.Outside
		out["descriptor"] = t.Outside
	}
	if t.Op != "" {
		out["site"] = map[string]any{"method": s.describe(srcmap.KMethod, t.SiteMethod), "cu": t.SiteCU, "op": t.Op}
	}
	return out
}

// position converts the request's file/line/col to a file index, text and UTF-16 offset.
func (s *Server) position(req *Request) (uint32, *srcmap.Text, uint32, error) {
	f, err := s.fileOf(req.File)
	if err != nil {
		return 0, nil, 0, err
	}
	t, err := s.text(f)
	if err != nil {
		return 0, nil, 0, err
	}
	return f, t, t.Offset(req.Line, req.Col), nil
}

// elementType strips array dimensions from a descriptor's TypeId.
func (s *Server) elementType(t uint32) uint32 { return s.x.Prog.ElementType(t) }

// simpleName returns the simple name of a class descriptor (after the last / and $).
func simpleName(desc string) string {
	d := strings.TrimLeft(desc, "[")
	d = strings.TrimSuffix(strings.TrimPrefix(d, "L"), ";")
	if i := strings.LastIndexAny(d, "/"); i >= 0 {
		d = d[i+1:]
	}
	if i := strings.LastIndexByte(d, '$'); i >= 0 && i+1 < len(d) {
		d = d[i+1:]
	}
	return d
}

// printedClassName returns the printed simple name of the class defining type t.
func (s *Server) printedClassName(t uint32) string {
	p := s.x.Prog
	t = s.elementType(t)
	if t == none {
		return ""
	}
	if c := p.ClassOfType(t); c != none {
		if ds := s.x.Decls(srcmap.KClass, c); len(ds) > 0 {
			return s.x.DeclName[ds[0]]
		}
	}
	return simpleName(p.TypeDescriptor(t))
}

// typeSym turns a TypeId into a class target.
func (s *Server) typeSym(t uint32, how string) sym {
	p := s.x.Prog
	t = s.elementType(t)
	if t == none {
		return sym{}
	}
	if c := p.ClassOfType(t); c != none {
		return sym{Kind: srcmap.KClass, ID: c, Exact: true, How: how}
	}
	return sym{Kind: srcmap.KClass, ID: none, Outside: p.TypeDescriptor(t), Exact: true, How: how}
}

// siteSym turns reference site i into a target. word refines a member reference to its
// class when the cursor is on the qualifier's class name rather than the member's name.
func (s *Server) siteSym(i uint32, word string) sym {
	return s.throughAccessor(s.siteSymDirect(i, word))
}

func (s *Server) siteSymDirect(i uint32, word string) sym {
	p := s.x.Prog
	tgt := p.SiteTarget[i]
	var out sym
	switch p.SiteKind[i] {
	case program.SiteCall, program.SiteLambda, program.SiteHandle:
		d := p.ResolveMethod(tgt)
		how := "exact: the " + dex.OpName(p.SiteOp[i], 0) + " instruction at this expression's code unit, resolved by JVM method lookup"
		if p.SiteKind[i] == program.SiteLambda {
			how = "exact: the implementation method of the invoke-custom (LambdaMetafactory) at this code unit"
		}
		if d == none {
			out = sym{Kind: srcmap.KMethod, ID: none, Outside: p.MethodDescriptor(tgt), Exact: true, How: how + "; declared outside the program"}
		} else {
			out = sym{Kind: srcmap.KMethod, ID: d, Exact: true, How: how}
		}
		if word != "" && word != s.memberName(out) && word == s.printedClassName(p.MethodClass[tgt]) {
			return s.typeSym(p.MethodClass[tgt], "exact: the class of the "+dex.OpName(p.SiteOp[i], 0)+" target at this code unit")
		}
	case program.SiteRead, program.SiteWrite, program.SiteHandleFld:
		d := p.ResolveField(tgt)
		how := "exact: the " + dex.OpName(p.SiteOp[i], 0) + " instruction at this expression's code unit, resolved by JVM field lookup"
		if d == none {
			out = sym{Kind: srcmap.KField, ID: none, Outside: p.FieldDescriptor(tgt), Exact: true, How: how + "; declared outside the program"}
		} else {
			out = sym{Kind: srcmap.KField, ID: d, Exact: true, How: how}
		}
		if word != "" && word != s.memberName(out) && word == s.printedClassName(p.FieldClass[tgt]) {
			return s.typeSym(p.FieldClass[tgt], "exact: the class of the "+dex.OpName(p.SiteOp[i], 0)+" target at this code unit")
		}
	case program.SiteType:
		out = s.typeSym(tgt, "exact: the type operand of the "+dex.OpName(p.SiteOp[i], 0)+" instruction at this code unit")
	}
	return out
}

// memberName returns the printed (or dex) simple name of a target.
func (s *Server) memberName(t sym) string {
	if t.ID == none {
		if t.Outside != "" {
			d := t.Outside
			if i := strings.Index(d, "->"); i >= 0 {
				d = d[i+2:]
				if j := strings.IndexAny(d, "(:"); j >= 0 {
					d = d[:j]
				}
				return d
			}
			return simpleName(d)
		}
		return ""
	}
	if ds := s.x.Decls(t.Kind, t.ID); len(ds) > 0 {
		return s.x.DeclName[ds[0]]
	}
	p := s.x.Prog
	if p != nil {
		switch t.Kind {
		case srcmap.KMethod:
			n := p.Str(p.MethodName[t.ID])
			if n == "<init>" {
				return s.printedClassName(p.MethodClass[t.ID])
			}
			return n
		case srcmap.KField:
			return p.Str(p.FieldName[t.ID])
		}
	}
	return ""
}

// throughAccessor follows a call of a synthetic method that is neither printed nor has
// expressions of its own (an accessor dex-rs hid) to the one member its code references.
// EXACT: read from the accessor's own instructions.
func (s *Server) throughAccessor(t sym) sym {
	p := s.x.Prog
	for range 3 {
		if t.Kind != srcmap.KMethod || t.ID == none || p.MethodAccess[t.ID]&program.AccSynthetic == 0 {
			return t
		}
		if len(s.x.Decls(srcmap.KMethod, t.ID)) > 0 || s.x.ExprFileOf(t.ID) != none {
			return t
		}
		lo, hi := p.Sites(t.ID)
		if hi-lo != 1 {
			return t
		}
		next := s.siteSymDirect(lo, "")
		if next.Kind == 0 {
			return t
		}
		next.How = "exact: through the hidden synthetic accessor " + p.MethodDescriptor(t.ID) + "; " + next.How
		t = next
	}
	return t
}

// navRefSym resolves a nav.jsonl Ref directly without heuristics or DEX ID interning.
func (s *Server) navRefSym(r *nav.Ref) sym {
	x, n, p := s.x, s.x.Nav, s.x.Prog
	if r == nil || n == nil || len(r.T) != 1 {
		return sym{}
	}
	tk := r.T[0]
	how := "exact (nav.jsonl): " + r.K
	switch tk {
	case nav.TargetClass:
		return sym{Kind: srcmap.KClass, ID: r.ID, Exact: true, How: how, NavTargetKind: tk, NavTargetID: r.ID}
	case nav.TargetType:
		desc := n.TypeDesc(r.ID)
		if cid, ok := n.ClassByDesc(desc); ok {
			return sym{Kind: srcmap.KClass, ID: cid, Exact: true, How: how, NavTargetKind: tk, NavTargetID: r.ID}
		}
		return sym{Kind: srcmap.KClass, ID: none, Outside: desc, Exact: true, How: how + "; declared outside the program", NavTargetKind: tk, NavTargetID: r.ID}
	case nav.TargetMethod:
		mid := r.ID
		if len(x.Decls(srcmap.KMethod, mid)) == 0 {
			if _, absorbed := x.Absorber(srcmap.Member{Kind: srcmap.KMethod, ID: mid}); !absorbed && p != nil {
				if d := p.ResolveMethod(mid); d != none {
					mid = d
				}
			}
		}
		inProg := len(x.Decls(srcmap.KMethod, mid)) > 0
		if !inProg {
			_, inProg = x.Absorber(srcmap.Member{Kind: srcmap.KMethod, ID: mid})
		}
		if !inProg && p != nil && mid < uint32(len(p.MethodDecl)) && p.MethodDecl[mid] != none {
			inProg = true
		}
		if inProg {
			return sym{Kind: srcmap.KMethod, ID: mid, Exact: true, How: how, NavTargetKind: tk, NavTargetID: r.ID}
		}
		return sym{Kind: srcmap.KMethod, ID: none, Outside: n.MethodDescriptor(r.ID), Exact: true, How: how + "; declared outside the program", NavTargetKind: tk, NavTargetID: r.ID}
	case nav.TargetField:
		fid := r.ID
		if len(x.Decls(srcmap.KField, fid)) == 0 {
			if _, absorbed := x.Absorber(srcmap.Member{Kind: srcmap.KField, ID: fid}); !absorbed && p != nil {
				if d := p.ResolveField(fid); d != none {
					fid = d
				}
			}
		}
		inProg := len(x.Decls(srcmap.KField, fid)) > 0
		if !inProg {
			_, inProg = x.Absorber(srcmap.Member{Kind: srcmap.KField, ID: fid})
		}
		if !inProg && p != nil && fid < uint32(len(p.FieldDecl)) && p.FieldDecl[fid] != none {
			inProg = true
		}
		if inProg {
			return sym{Kind: srcmap.KField, ID: fid, Exact: true, How: how, NavTargetKind: tk, NavTargetID: r.ID}
		}
		return sym{Kind: srcmap.KField, ID: none, Outside: n.FieldDescriptor(r.ID), Exact: true, How: how + "; declared outside the program", NavTargetKind: tk, NavTargetID: r.ID}
	}
	return sym{}
}

// symAt resolves what the cursor at offset off of file f names.
func (s *Server) symAt(f uint32, t *srcmap.Text, off uint32, word string) (sym, error) {
	if s.x.Nav != nil {
		if u, err := s.navUnit(f); err == nil && u != nil {
			if r := u.InnermostRef(off); r != nil {
				if res := s.navRefSym(r); res.Kind != 0 {
					return res, nil
				}
			}
		}
	}
	m, err := s.srcMap(f)
	if err != nil {
		return sym{}, err
	}
	x, p := s.x, s.x.Prog
	enc := m.Enclosing(off)
	if len(enc) == 0 {
		return s.byName(f, t, off, word, "no source-map span covers the cursor"), nil
	}
	inner := m.Spans[enc[len(enc)-1]]
	if inner.Kind == srcmap.KExpr {
		if p == nil {
			return s.byName(f, t, off, word, "the export's input artifact is unknown (:Dexrs input), so the expression's instruction cannot be read"), nil
		}
		// innermost first: the first expression whose instruction references something
		var firstOp string
		for k := len(enc) - 1; k >= 0; k-- {
			sp := m.Spans[enc[k]]
			if sp.Kind != srcmap.KExpr {
				break
			}
			i := p.SiteAt(sp.ID, sp.CU)
			if i == none {
				if firstOp == "" {
					firstOp = s.opAt(sp.ID, sp.CU)
				}
				continue
			}
			r := s.siteSym(i, word)
			// An enclosing expression counts only when the cursor is on its target's name.
			if k != len(enc)-1 && word != "" && word != s.memberName(r) {
				continue
			}
			r.SiteMethod, r.SiteCU, r.Op = sp.ID, sp.CU, dex.OpName(p.SiteOp[i], 0)
			return r, nil
		}
		return s.byName(f, t, off, word, fmt.Sprintf("the mapped expression's instruction (%s) names no class or member", firstOp)), nil
	}
	// A declaration.
	d := s.declOfSpan(f, inner)
	name := ""
	if d != none {
		name = x.DeclName[d]
	}
	if inner.Synth {
		return sym{Kind: srcmap.KClass, ID: inner.ID, Exact: true, How: "exact: a constructor dex-rs synthesised; its span carries the class"}, nil
	}
	if word == "" || word == name {
		return sym{Kind: inner.Kind, ID: inner.ID, Exact: true, How: "exact: the declaration under the cursor"}, nil
	}
	if p != nil && inner.ID != none {
		var types []uint32
		switch inner.Kind {
		case srcmap.KMethod:
			if inner.ID < uint32(len(p.MethodProto)) {
				r, ps := p.ProtoTypes(p.MethodProto[inner.ID])
				types = append(append(types, r), ps...)
			}
		case srcmap.KField:
			if inner.ID < uint32(len(p.FieldType)) {
				types = append(types, p.FieldType[inner.ID])
			}
		case srcmap.KClass:
			if inner.ID < uint32(len(p.ClassType)) {
				if sup := p.ClassSuper[inner.ID]; sup != none {
					types = append(types, sup)
				}
				types = append(types, p.Interfaces(inner.ID)...)
			}
		}
		for _, ty := range types {
			if ty != none && s.printedClassName(ty) == word {
				return s.typeSym(ty, "exact: a type of the declaration's descriptor whose printed name is under the cursor"), nil
			}
		}
	}
	return s.byName(f, t, off, word, "the cursor is in a mapped declaration, but its descriptor gives no type of this name"), nil
}

func (s *Server) opAt(m, cu uint32) string {
	code, err := s.x.Code(m)
	if err != nil {
		return "?"
	}
	for _, in := range code {
		if in.At == cu {
			return dex.OpName(in.Op, in.Payload)
		}
	}
	return "?"
}

// declOfSpan finds the index declaration of a decl span of file f.
func (s *Server) declOfSpan(f uint32, sp srcmap.Span) uint32 {
	for _, d := range s.x.Decls(sp.Kind, sp.ID) {
		if s.x.DeclFile[d] == f && s.x.DeclStart[d] == sp.Start {
			return d
		}
	}
	return none
}

var importRe = regexp.MustCompile(`(?m)^import\s+(static\s+)?([\w$.]+)\s*;`)

// byName is the HEURISTIC fallback: the printed declarations named word, preferring the
// file's imports, then the enclosing classes' members, then the file's package, then any.
func (s *Server) byName(f uint32, t *srcmap.Text, off uint32, word, why string) sym {
	out := sym{Exact: false, How: "heuristic (name-based): " + why}
	if word == "" {
		return out
	}
	x := s.x
	cands := x.ByName(word)
	if len(cands) == 0 {
		return out
	}
	pick := func(keep func(d uint32) bool) []uint32 {
		var r []uint32
		for _, d := range cands {
			if keep(d) {
				r = append(r, d)
			}
		}
		return r
	}
	isType := func(d uint32) bool { return x.DeclKind[d] == srcmap.KClass && !x.DeclSynth[d] }
	// 1. imports
	imported := map[string]bool{}
	for _, m := range importRe.FindAllStringSubmatch(t.Src, -1) {
		imported[m[2]] = true
	}
	tiers := [][]uint32{
		pick(func(d uint32) bool { return isType(d) && imported[x.QualifiedName(d)] }),
	}
	// 2. members of the enclosing classes, innermost first
	var outers []uint32
	if m, err := s.srcMap(f); err == nil {
		for _, i := range m.Enclosing(off) {
			if sp := m.Spans[i]; sp.Kind == srcmap.KClass && !sp.Synth {
				if d := s.declOfSpan(f, sp); d != none {
					outers = append([]uint32{d}, outers...)
				}
			}
		}
	}
	for _, o := range outers {
		tiers = append(tiers, pick(func(d uint32) bool { return x.DeclOuter[d] == o }))
	}
	// 3. same package, 4. any type, 5. anything
	pkg := filepath.Dir(x.Files[f])
	tiers = append(tiers,
		pick(func(d uint32) bool { return isType(d) && filepath.Dir(x.Files[x.DeclFile[d]]) == pkg }),
		pick(isType),
		cands)
	for _, tier := range tiers {
		if len(tier) > 0 {
			d := tier[0]
			out.Kind, out.ID, out.Candidates = x.DeclKind[d], x.DeclID[d], tier
			if x.DeclSynth[d] {
				out.Kind = srcmap.KClass
			}
			return out
		}
	}
	return out
}

// definitionLocs returns where a target is declared.
func (s *Server) definitionLocs(t sym) ([]Loc, string) {
	x := s.x
	if t.Kind == 0 {
		return nil, t.How
	}
	if t.ID == none {
		return nil, t.Outside + " is declared outside the program (framework or library); the export has no source for it"
	}
	if ds := x.Decls(t.Kind, t.ID); len(ds) > 0 {
		var locs []Loc
		for _, d := range ds {
			locs = append(locs, s.declLoc(d))
		}
		return locs, ""
	}
	// A constructor or static initialiser that does not print as its own declaration (the
	// default constructor, field initialisers): the class.
	if p := x.Prog; p != nil && t.Kind == srcmap.KMethod && p.MethodDecl[t.ID] != none {
		if n := p.Str(p.MethodName[t.ID]); n == "<init>" || n == "<clinit>" {
			if ds := x.Decls(srcmap.KClass, p.MethodDecl[t.ID]); len(ds) > 0 {
				l := s.declLoc(ds[0])
				l.Note = "not printed as its own declaration (" + n + "); its class"
				return []Loc{l}, l.Note
			}
		}
	}
	// A lambda body or other hidden method printed inside another member: its expressions.
	if t.Kind == srcmap.KMethod {
		if f := x.ExprFileOf(t.ID); f != none {
			if m, err := s.srcMap(f); err == nil {
				for _, sp := range m.Spans {
					if sp.Kind == srcmap.KExpr && sp.ID == t.ID {
						l := s.loc(f, sp.Start, sp.End)
						l.Exact = true
						l.Note = "printed inside another member (its first expression)"
						return []Loc{l}, l.Note
					}
				}
			}
		}
	}
	if by, ok := x.Absorber(srcmap.Member{Kind: t.Kind, ID: t.ID}); ok {
		if ds := x.Decls(by.Kind, by.ID); len(ds) > 0 {
			l := s.declLoc(ds[0])
			l.Note = "hidden; absorbed by " + s.describe(by.Kind, by.ID)
			return []Loc{l}, l.Note
		}
	}
	if p := x.Prog; p != nil && t.Kind == srcmap.KMethod && p.MethodDecl[t.ID] != none {
		c := p.MethodDecl[t.ID]
		if ds := x.Decls(srcmap.KClass, c); len(ds) > 0 {
			l := s.declLoc(ds[0])
			l.Note = "not printed (" + p.Str(p.MethodName[t.ID]) + "); its class"
			return []Loc{l}, l.Note
		}
	}
	if p := x.Prog; p != nil && t.Kind == srcmap.KField && p.FieldDecl[t.ID] != none {
		if ds := x.Decls(srcmap.KClass, p.FieldDecl[t.ID]); len(ds) > 0 {
			l := s.declLoc(ds[0])
			l.Note = "field not printed; its class"
			return []Loc{l}, l.Note
		}
	}
	// The member's class does not print as its own declaration (an anonymous class dex-rs
	// inlined): where the class was absorbed.
	if p := x.Prog; p != nil {
		c := none
		switch t.Kind {
		case srcmap.KMethod:
			c = p.MethodDecl[t.ID]
		case srcmap.KField:
			c = p.FieldDecl[t.ID]
		case srcmap.KClass:
			c = t.ID
		}
		if c != none {
			if by, ok := x.Absorber(srcmap.Member{Kind: srcmap.KClass, ID: c}); ok {
				if ds := x.Decls(by.Kind, by.ID); len(ds) > 0 {
					l := s.declLoc(ds[0])
					l.Note = "its class " + p.ClassDescriptor(c) + " is not printed on its own; absorbed by " + s.describe(by.Kind, by.ID)
					return []Loc{l}, l.Note
				}
			}
		}
	}
	return nil, s.describe(t.Kind, t.ID) + " is in the program but not printed in this export"
}

func (s *Server) definition(req *Request) (any, error) {
	t, err := s.reqSym(req)
	if err != nil {
		return nil, err
	}
	locs, note := s.definitionLocs(t)
	if !t.Exact {
		for _, d := range t.Candidates[min(1, len(t.Candidates)):] {
			locs = append(locs, s.declLoc(d))
		}
		for i := range locs {
			locs[i].Exact = false
		}
	}
	if locs == nil {
		locs = []Loc{}
	}
	return map[string]any{"target": s.symJSON(t), "locations": locs, "note": note}, nil
}

// reqSym resolves the request's target: an explicit target, else the cursor.
func (s *Server) reqSym(req *Request) (sym, error) {
	if req.Target != nil {
		k := parseKind(req.Target.Kind)
		if k == 0 {
			return sym{}, fmt.Errorf("bad target kind %q", req.Target.Kind)
		}
		return sym{Kind: k, ID: req.Target.ID, Exact: true, How: "given"}, nil
	}
	f, t, off, err := s.position(req)
	if err != nil {
		return sym{}, err
	}
	return s.symAt(f, t, off, req.Word)
}

// outline lists the declarations of a file with their ranges, for the statusline.
func (s *Server) outline(req *Request) (any, error) {
	f, err := s.fileOf(req.File)
	if err != nil {
		return nil, err
	}
	x := s.x
	type item struct {
		Kind    string `json:"kind"`
		ID      uint32 `json:"id"`
		Name    string `json:"name"`
		Display string `json:"display"`
		Desc    string `json:"descriptor,omitempty"`
		Lnum    int    `json:"lnum"`
		Col     int    `json:"col"`
		EndLnum int    `json:"end_lnum"`
		EndCol  int    `json:"end_col"`
		Synth   bool   `json:"synthesised,omitempty"`
	}
	var items []item
	lo := sort.Search(len(x.DeclFile), func(i int) bool { return x.DeclFile[i] >= f })
	for d := uint32(lo); d < uint32(len(x.DeclFile)) && x.DeclFile[d] == f; d++ {
		items = append(items, item{Kind: kindWord(x.DeclKind[d]), ID: x.DeclID[d], Name: x.DeclName[d],
			Display: x.Display(d), Desc: x.Descriptor(d), Lnum: int(x.DeclLine[d]) + 1, Col: int(x.DeclCol[d]),
			EndLnum: int(x.DeclEndLine[d]) + 1, EndCol: int(x.DeclEndCol[d]), Synth: x.DeclSynth[d]})
	}
	unit := ""
	if len(items) > 0 {
		unit = x.QualifiedName(uint32(lo))
	}
	return map[string]any{"file": s.abs(x.Files[f]), "unit": unit, "decls": items}, nil
}

// at describes the spans at the cursor (debugging and the statusline's detail).
func (s *Server) at(req *Request) (any, error) {
	f, _, off, err := s.position(req)
	if err != nil {
		return nil, err
	}
	m, err := s.srcMap(f)
	if err != nil {
		return nil, err
	}
	var spans []map[string]any
	for _, i := range m.Enclosing(off) {
		sp := m.Spans[i]
		e := map[string]any{"kind": kindWord(sp.Kind), "start": sp.Start, "end": sp.End, "id": sp.ID}
		if sp.Kind == srcmap.KExpr {
			e["cu"] = sp.CU
			e["method"] = s.describe(srcmap.KMethod, sp.ID)
			if s.x.Prog != nil {
				e["op"] = s.opAt(sp.ID, sp.CU)
			}
		} else {
			e["descriptor"] = s.describe(sp.Kind, sp.ID)
		}
		if sp.Synth {
			e["synthesised"] = true
		}
		spans = append(spans, e)
	}
	return map[string]any{"offset": off, "spans": spans}, nil
}

// search lists declarations whose printed name is the query (name-based).
func (s *Server) search(req *Request) (any, error) {
	var locs []Loc
	for _, d := range s.x.ByName(req.Query) {
		l := s.declLoc(d)
		l.Kind = kindWord(s.x.DeclKind[d])
		l.Exact = false
		locs = append(locs, l)
	}
	return map[string]any{"locations": locs}, nil
}

var _ = index.None
