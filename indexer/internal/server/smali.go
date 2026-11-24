package server

import (
	"errors"
	"fmt"
	"os"

	"dexrsnav/internal/smali"
	"dexrsnav/internal/srcmap"
)

// smaliTarget names the method (and code unit) at the cursor of a Java/Kotlin file, so the client
// can disassemble its class.
func (s *Server) smaliTarget(req *Request) (any, error) {
	p, n := s.x.Prog, s.x.Nav
	if s.x.Meta.Input == "" || (p == nil && n == nil) {
		return nil, errors.New("no input artifact: smali needs it (:Dexrs input <apk>)")
	}
	f, _, off, err := s.position(req)
	if err != nil {
		return nil, err
	}
	m, err := s.srcMap(f)
	if err != nil {
		return nil, err
	}
	i := m.Innermost(off, func(sp srcmap.Span) bool { return sp.Kind == srcmap.KExpr || sp.Kind == srcmap.KMethod })
	res := map[string]any{}
	if i < 0 {
		// a class or field declaration: the class
		j := m.Innermost(off, func(sp srcmap.Span) bool { return sp.Kind == srcmap.KClass })
		if j < 0 {
			return nil, errors.New("no class or method at the cursor")
		}
		var desc string
		if n != nil {
			desc = n.ClassDesc(m.Spans[j].ID)
		}
		if desc == "" && p != nil {
			desc = p.ClassDescriptor(m.Spans[j].ID)
		}
		res["class"] = desc
		return res, nil
	}
	sp := m.Spans[i]
	mid := sp.ID
	var owner, desc string
	if n != nil {
		if ow, nm, pr, ok := n.MethodParts(mid); ok {
			owner, desc = ow, ow+"->"+nm+pr
		}
	}
	if owner == "" {
		if p == nil || mid >= uint32(len(p.MethodClass)) {
			return nil, fmt.Errorf("method %d is not in the program", mid)
		}
		owner = p.TypeDescriptor(p.MethodClass[mid])
		desc = p.MethodDescriptor(mid)
	}
	res["class"] = owner
	res["method"] = mid
	res["descriptor"] = desc
	if sp.Kind == srcmap.KExpr {
		res["cu"] = sp.CU
		res["exact"] = true
	} else {
		res["cu"] = -1
	}
	return res, nil
}

func (s *Server) readSmali(path string) (*smali.File, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return smali.Parse(string(b)), nil
}

// smaliLocate returns the line of a smali file holding method req.Method's instruction at
// code unit req.CU (its header when CU < 0). Uses `# @0x<hex>` offset tags from
// `dexrs disasm --offsets` directly when present; falls back to DEX instruction ordinals.
func (s *Server) smaliLocate(req *Request) (any, error) {
	p, n := s.x.Prog, s.x.Nav
	if (p == nil && n == nil) || req.Method == nil {
		return nil, errors.New("smali_locate needs the index and a method")
	}
	sf, err := s.readSmali(req.Smali)
	if err != nil {
		return nil, err
	}
	mid := *req.Method
	var name, proto, desc string
	if n != nil {
		if ow, nm, pr, ok := n.MethodParts(mid); ok {
			name, proto, desc = nm, pr, ow+"->"+nm+pr
		}
	}
	if name == "" && p != nil && mid < uint32(len(p.MethodName)) {
		name, proto, desc = p.Str(p.MethodName[mid]), p.ProtoDescriptor(p.MethodProto[mid]), p.MethodDescriptor(mid)
	}
	sm := sf.Find(name, proto)
	if sm == nil {
		return nil, fmt.Errorf("%s is not in %s", desc, req.Smali)
	}
	res := map[string]any{"lnum": sm.Header + 1, "exact": true}
	if req.CU == nil || *req.CU < 0 {
		return res, nil
	}
	// Exact offset lookup from `dexrs disasm --offsets` (`# @0x<hex>`).
	if sm.HasOffsets {
		if line, ok := sm.LineOfOffset(*req.CU); ok {
			res["lnum"] = line + 1
			res["cu"] = *req.CU
			return res, nil
		}
		res["note"] = fmt.Sprintf("code unit 0x%x is not an instruction start in smali", *req.CU)
		res["exact"] = false
		return res, nil
	}
	if p == nil {
		res["note"] = "smali lacks --offsets tags and no DEX program is loaded"
		res["exact"] = false
		return res, nil
	}
	code, err := s.x.Code(mid)
	if err != nil {
		return nil, err
	}
	k := -1
	for i, in := range code {
		if int64(in.At) == *req.CU {
			k = i
			break
		}
	}
	if k < 0 {
		res["note"] = fmt.Sprintf("code unit %d is not an instruction start", *req.CU)
		res["exact"] = false
		return res, nil
	}
	if len(code) != len(sm.Items) {
		res["exact"] = false
		res["note"] = fmt.Sprintf("the smali lists %d instructions, the code %d", len(sm.Items), len(code))
	}
	if k < len(sm.Items) {
		res["lnum"] = sm.Items[k] + 1
	}
	res["cu"] = *req.CU
	return res, nil
}

// fromSmali maps a smali line back to the Java/Kotlin expression of that instruction.
func (s *Server) fromSmali(req *Request) (any, error) {
	p, n := s.x.Prog, s.x.Nav
	if p == nil && n == nil {
		return nil, errors.New("no input artifact or nav.jsonl")
	}
	sf, err := s.readSmali(req.Smali)
	if err != nil {
		return nil, err
	}
	cid := none
	if n != nil {
		if id, ok := n.ClassByDesc(sf.Class); ok {
			cid = id
		}
	}
	if cid == none && p != nil {
		cid = p.ClassOfType(p.TypeByDescriptor(sf.Class))
	}
	sm := sf.At(req.Line)
	if sm == nil {
		if cid == none {
			return nil, fmt.Errorf("class %s is not in the program", sf.Class)
		}
		locs, note := s.definitionLocs(sym{Kind: srcmap.KClass, ID: cid, Exact: true})
		return map[string]any{"locations": locs, "note": note}, nil
	}
	mid := none
	if n != nil {
		if id, ok := n.MethodByDesc(sf.Class, sm.Name, sm.Proto); ok {
			mid = id
		}
	}
	if mid == none && p != nil {
		mid = p.MethodByDescriptor(sf.Class, sm.Name, sm.Proto)
	}
	if mid == none {
		return nil, fmt.Errorf("%s->%s%s is not a method of the program", sf.Class, sm.Name, sm.Proto)
	}
	mDesc := s.describe(srcmap.KMethod, mid)
	var cu uint32
	note := ""
	if req.Line <= sm.Header {
		locs, dnote := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: mid, Exact: true})
		return map[string]any{"locations": locs, "note": dnote, "method": mDesc}, nil
	}
	if sm.HasOffsets {
		off, ok := sm.OffsetAt(req.Line)
		if !ok {
			locs, dnote := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: mid, Exact: true})
			return map[string]any{"locations": locs, "note": dnote, "method": mDesc}, nil
		}
		cu = uint32(off)
	} else {
		k := sm.ItemAt(req.Line)
		if k < 0 {
			locs, dnote := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: mid, Exact: true})
			return map[string]any{"locations": locs, "note": dnote, "method": mDesc}, nil
		}
		if p == nil {
			locs, dnote := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: mid, Exact: true})
			return map[string]any{"locations": locs, "note": "smali lacks --offsets tags; " + dnote, "method": mDesc}, nil
		}
		code, err := s.x.Code(mid)
		if err != nil {
			return nil, err
		}
		if k >= len(code) {
			k = len(code) - 1
		}
		cu = code[k].At
		if len(code) != len(sm.Items) {
			note = fmt.Sprintf("instruction count differs (smali %d, code %d)", len(sm.Items), len(code))
		}
	}
	// the exact span, else the nearest earlier expression, else the method
	if f := s.x.ExprFileOf(mid); f != none {
		if mp, err := s.srcMap(f); err == nil {
			best, size, near, nearCU := -1, ^uint32(0), -1, uint32(0)
			for i, sp := range mp.Spans {
				if sp.Kind != srcmap.KExpr || sp.ID != mid {
					continue
				}
				if sp.CU == cu && sp.End-sp.Start < size {
					best, size = i, sp.End-sp.Start
				}
				if sp.CU < cu && (near < 0 || sp.CU > nearCU) {
					near, nearCU = i, sp.CU
				}
			}
			if best >= 0 {
				l := s.loc(f, mp.Spans[best].Start, mp.Spans[best].End)
				l.Exact = note == ""
				return map[string]any{"locations": []Loc{l}, "cu": cu, "note": note, "method": mDesc}, nil
			}
			if near >= 0 {
				l := s.loc(f, mp.Spans[near].Start, mp.Spans[near].End)
				op := ""
				if p != nil {
					op = " (" + s.opAt(mid, cu) + ")"
				}
				msg := fmt.Sprintf("cu 0x%x%s prints without a span of its own; nearest earlier expression (cu 0x%x)", cu, op, nearCU)
				if note != "" {
					msg += "; " + note
				}
				return map[string]any{"locations": []Loc{l}, "cu": cu, "note": msg, "method": mDesc}, nil
			}
		}
	}
	locs, n2 := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: mid, Exact: true})
	return map[string]any{"locations": locs, "cu": cu, "note": "no expression span for this method; its declaration " + n2, "method": mDesc}, nil
}
