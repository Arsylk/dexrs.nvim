package server

import (
	"fmt"
	"sort"

	"dexrsnav/internal/dex"
	"dexrsnav/internal/program"
	"dexrsnav/internal/srcmap"
)

// reverse is the reference index keyed by the resolved declaration: CSR arrays of site
// indices per MethodId, FieldId and TypeId (array types under their element type).
type reverse struct {
	mOff, mSites []uint32
	fOff, fSites []uint32
	tOff, tSites []uint32
	siteMethod   []uint32 // site index -> the method containing it
}

func csr(n int, keys []uint32) ([]uint32, []uint32) {
	off := make([]uint32, n+1)
	for _, k := range keys {
		if k != none {
			off[k+1]++
		}
	}
	for i := 1; i <= n; i++ {
		off[i] += off[i-1]
	}
	pos := append([]uint32(nil), off[:n]...)
	sites := make([]uint32, off[n])
	for i, k := range keys {
		if k != none {
			sites[pos[k]] = uint32(i)
			pos[k]++
		}
	}
	return off, sites
}

func (s *Server) reverse() *reverse {
	s.revOnce.Do(func() {
		p := s.x.Prog
		n := len(p.SiteCU)
		mk, fk, tk := make([]uint32, n), make([]uint32, n), make([]uint32, n)
		r := &reverse{siteMethod: make([]uint32, n)}
		for m := range len(p.SiteOff) - 1 {
			for i := p.SiteOff[m]; i < p.SiteOff[m+1]; i++ {
				r.siteMethod[i] = uint32(m)
			}
		}
		for i := range n {
			mk[i], fk[i], tk[i] = none, none, none
			t := p.SiteTarget[i]
			switch p.SiteKind[i] {
			case program.SiteCall, program.SiteLambda, program.SiteHandle:
				mk[i] = p.ResolveMethod(t)
			case program.SiteRead, program.SiteWrite, program.SiteHandleFld:
				fk[i] = p.ResolveField(t)
			case program.SiteType:
				tk[i] = s.elementType(t)
			}
		}
		r.mOff, r.mSites = csr(len(p.MethodClass), mk)
		r.fOff, r.fSites = csr(len(p.FieldClass), fk)
		r.tOff, r.tSites = csr(len(p.TypeDesc), tk)
		s.rev = r
	})
	return s.rev
}

func siteKindWord(k uint8) string {
	switch k {
	case program.SiteCall:
		return "call"
	case program.SiteLambda:
		return "method-ref"
	case program.SiteRead:
		return "read"
	case program.SiteWrite:
		return "write"
	case program.SiteType:
		return "type"
	case program.SiteHandle, program.SiteHandleFld:
		return "handle"
	}
	return "ref"
}

// siteLocs places reference site i (in method m) in the Java text.
//
// EXACT when the map has an expression span with the site's provenance (method, code
// unit): that span. Otherwise, marked inexact: the nearest earlier expression of the
// method, else its declaration. A site inside a hidden synthetic accessor is placed at the
// accessor's own call sites instead (one or two levels), which is where the access prints.
func (s *Server) siteLocs(m, i uint32, depth int, via string) []Loc {
	p, x := s.x.Prog, s.x
	cu := p.SiteCU[i]
	kind := siteKindWord(p.SiteKind[i])
	op := dex.OpName(p.SiteOp[i], 0)
	if f := x.ExprFileOf(m); f != none {
		if mp, err := s.srcMap(f); err == nil {
			best, bestSize := -1, ^uint32(0)
			near, nearCU := -1, uint32(0)
			for k, sp := range mp.Spans {
				if sp.Kind != srcmap.KExpr || sp.ID != m {
					continue
				}
				if sp.CU == cu && sp.End-sp.Start < bestSize {
					best, bestSize = k, sp.End-sp.Start
				}
				if sp.CU < cu && (near < 0 || sp.CU > nearCU) {
					near, nearCU = k, sp.CU
				}
			}
			if best >= 0 {
				sp := mp.Spans[best]
				l := s.loc(f, sp.Start, sp.End)
				l.Kind, l.Exact, l.Note = kind, via == "", op+via
				return []Loc{l}
			}
			// new-instance prints as the `new X(..)` of the constructor call that initialises
			// its register: the first invoke-direct <init> on that register after it.
			if p.SiteOp[i] == 0x22 {
				if ccu, ok := s.ctorCallOf(m, cu); ok {
					for _, sp := range mp.Spans {
						if sp.Kind == srcmap.KExpr && sp.ID == m && sp.CU == ccu {
							l := s.loc(f, sp.Start, sp.End)
							l.Kind, l.Exact, l.Note = kind, false, op+" (inferred constructor call)"+via
							return []Loc{l}
						}
					}
				}
			}
			if near >= 0 {
				sp := mp.Spans[near]
				l := s.loc(f, sp.Start, sp.Start)
				l.Kind, l.Exact = kind, false
				l.Note = fmt.Sprintf("%s at cu %d has no span of its own; nearest earlier expression (cu %d)%s", op, cu, nearCU, via)
				return []Loc{l}
			}
		}
	}
	if depth < 2 && p.MethodAccess[m]&program.AccSynthetic != 0 && len(x.Decls(srcmap.KMethod, m)) == 0 {
		var out []Loc
		r := s.reverse()
		for _, j := range r.mSites[r.mOff[m]:r.mOff[m+1]] {
			out = append(out, s.siteLocs(r.siteMethod[j], j, depth+1, " via "+p.Str(p.MethodName[m])+via)...)
		}
		if len(out) > 0 {
			return out
		}
	}
	locs, _ := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: m, Exact: true})
	for k := range locs {
		locs[k].Kind, locs[k].Exact = kind, false
		locs[k].Note = fmt.Sprintf("%s at cu %d of %s: no expression span; the method%s", op, cu, p.MethodDescriptor(m), via)
	}
	return locs
}

// ctorCallOf returns the code unit of the invoke-direct <init> that initialises the object
// the new-instance at cu of method m creates.
func (s *Server) ctorCallOf(m, cu uint32) (uint32, bool) {
	code, err := s.x.Code(m)
	if err != nil {
		return 0, false
	}
	p := s.x.Prog
	reg, found := uint32(0), false
	for _, in := range code {
		if !found {
			if in.At == cu && in.Op == 0x22 {
				reg, found = in.Reg0, true
			}
			continue
		}
		if (in.Op == 0x70 || in.Op == 0x76) && in.Reg0 == reg {
			if j := p.SiteAt(m, in.At); j != none && p.Str(p.MethodName[p.SiteTarget[j]]) == "<init>" {
				return in.At, true
			}
		}
	}
	return 0, false
}

func (s *Server) references(req *Request) (any, error) {
	t, err := s.reqSym(req)
	if err != nil {
		return nil, err
	}
	res := map[string]any{"target": s.symJSON(t)}
	p := s.x.Prog
	if p == nil {
		res["note"] = "no input artifact: references need the program's instructions (:Dexrs input <apk>)"
		res["items"] = []Loc{}
		return res, nil
	}
	if t.Kind == 0 || t.ID == none {
		res["note"] = t.How
		if t.ID == none && t.Kind != 0 {
			res["note"] = "the target is outside the program; references to it are not indexed"
		}
		res["items"] = []Loc{}
		return res, nil
	}
	r := s.reverse()
	var items []Loc
	addSites := func(sites []uint32, via string) {
		for _, i := range sites {
			items = append(items, s.siteLocs(r.siteMethod[i], i, 0, via)...)
		}
	}
	switch t.Kind {
	case srcmap.KMethod:
		addSites(r.mSites[r.mOff[t.ID]:r.mOff[t.ID+1]], "")
		if req.IncludeSupers {
			for _, sup := range p.Supers(t.ID) {
				addSites(r.mSites[r.mOff[sup]:r.mOff[sup+1]], " (call of "+p.MethodDescriptor(sup)+", may dispatch here)")
			}
		}
	case srcmap.KField:
		addSites(r.fSites[r.fOff[t.ID]:r.fOff[t.ID+1]], "")
	case srcmap.KClass:
		ty := p.ClassType[t.ID]
		addSites(r.tSites[r.tOff[ty]:r.tOff[ty+1]], "")
		items = append(items, s.signatureUses(ty)...)
	}
	res["items"] = sortLocs(items)
	return res, nil
}

// signatureUses lists the printed declarations whose descriptor names type ty: fields of
// that type, methods taking or returning it, classes extending or implementing it. EXACT
// by descriptor; the location is the declaration.
func (s *Server) signatureUses(ty uint32) []Loc {
	p, x := s.x.Prog, s.x
	var out []Loc
	add := func(k uint8, id uint32, what string) {
		for _, d := range x.Decls(k, id) {
			l := s.declLoc(d)
			l.Kind, l.Note = "signature", what
			out = append(out, l)
		}
	}
	for c := range p.ClassType {
		if p.ClassSuper[c] == ty {
			add(srcmap.KClass, uint32(c), "extends")
		}
		for _, i := range p.Interfaces(uint32(c)) {
			if i == ty {
				add(srcmap.KClass, uint32(c), "implements")
			}
		}
		for _, m := range p.Methods(uint32(c)) {
			r, ps := p.ProtoTypes(p.MethodProto[m])
			if s.elementType(r) == ty {
				add(srcmap.KMethod, m, "returns it")
				continue
			}
			for _, pt := range ps {
				if s.elementType(pt) == ty {
					add(srcmap.KMethod, m, "parameter")
					break
				}
			}
		}
		for _, f := range p.Fields(uint32(c)) {
			if s.elementType(p.FieldType[f]) == ty {
				add(srcmap.KField, f, "field type")
			}
		}
	}
	return out
}

func sortLocs(ls []Loc) []Loc {
	sort.SliceStable(ls, func(i, j int) bool {
		if ls[i].File != ls[j].File {
			return ls[i].File < ls[j].File
		}
		if ls[i].Lnum != ls[j].Lnum {
			return ls[i].Lnum < ls[j].Lnum
		}
		return ls[i].Col < ls[j].Col
	})
	// drop duplicates (one span can hold two sites, e.g. a compound assignment)
	out := make([]Loc, 0, len(ls))
	for i, l := range ls {
		if i > 0 && l.File == ls[i-1].File && l.Lnum == ls[i-1].Lnum && l.Col == ls[i-1].Col &&
			l.EndLnum == ls[i-1].EndLnum && l.EndCol == ls[i-1].EndCol && l.Kind == ls[i-1].Kind {
			continue
		}
		out = append(out, l)
	}
	return out
}

func (s *Server) implementations(req *Request) (any, error) {
	t, err := s.reqSym(req)
	if err != nil {
		return nil, err
	}
	p := s.x.Prog
	res := map[string]any{"target": s.symJSON(t)}
	var items []Loc
	if p != nil && t.ID != none {
		switch t.Kind {
		case srcmap.KMethod:
			for _, o := range p.Overrides(t.ID) {
				locs, _ := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: o, Exact: true})
				for _, l := range locs {
					l.Kind = "override"
					items = append(items, l)
				}
			}
		case srcmap.KClass:
			ty := p.ClassType[t.ID]
			for c := range p.ClassType {
				if uint32(c) != t.ID && p.IsSubtype(p.ClassType[c], ty) {
					for _, d := range s.x.Decls(srcmap.KClass, uint32(c)) {
						l := s.declLoc(d)
						l.Kind = "subtype"
						items = append(items, l)
					}
				}
			}
		}
	}
	res["items"] = sortLocs(items)
	return res, nil
}
