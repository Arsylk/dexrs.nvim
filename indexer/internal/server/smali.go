package server

import (
	"errors"
	"fmt"
	"os"

	"dexrsnav/internal/smali"
	"dexrsnav/internal/srcmap"
)

// smaliTarget names the method (and code unit) at the cursor of a Java file, so the client
// can disassemble its class.
func (s *Server) smaliTarget(req *Request) (any, error) {
	p := s.x.Prog
	if p == nil {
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
		res["class"] = p.ClassDescriptor(m.Spans[j].ID)
		return res, nil
	}
	sp := m.Spans[i]
	mid := sp.ID
	if mid >= uint32(len(p.MethodClass)) {
		return nil, fmt.Errorf("method %d is not in the program", mid)
	}
	res["class"] = p.TypeDescriptor(p.MethodClass[mid])
	res["method"] = mid
	res["descriptor"] = p.MethodDescriptor(mid)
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
// code unit req.CU (its header when CU < 0). EXACT when the method's instruction count
// matches its smali lines; otherwise the result says so.
func (s *Server) smaliLocate(req *Request) (any, error) {
	p := s.x.Prog
	if p == nil || req.Method == nil {
		return nil, errors.New("smali_locate needs the program and a method")
	}
	sf, err := s.readSmali(req.Smali)
	if err != nil {
		return nil, err
	}
	mid := *req.Method
	sm := sf.Find(p.Str(p.MethodName[mid]), p.ProtoDescriptor(p.MethodProto[mid]))
	if sm == nil {
		return nil, fmt.Errorf("%s is not in %s", p.MethodDescriptor(mid), req.Smali)
	}
	res := map[string]any{"lnum": sm.Header + 1, "exact": true}
	if req.CU == nil || *req.CU < 0 {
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

// fromSmali maps a smali line back to the Java expression of that instruction.
func (s *Server) fromSmali(req *Request) (any, error) {
	p := s.x.Prog
	if p == nil {
		return nil, errors.New("no input artifact")
	}
	sf, err := s.readSmali(req.Smali)
	if err != nil {
		return nil, err
	}
	cid := p.ClassOfType(p.TypeByDescriptor(sf.Class))
	sm := sf.At(req.Line)
	if sm == nil {
		if cid == none {
			return nil, fmt.Errorf("class %s is not in the program", sf.Class)
		}
		locs, note := s.definitionLocs(sym{Kind: srcmap.KClass, ID: cid, Exact: true})
		return map[string]any{"locations": locs, "note": note}, nil
	}
	mid := p.MethodByDescriptor(sf.Class, sm.Name, sm.Proto)
	if mid == none {
		return nil, fmt.Errorf("%s->%s%s is not a method of the program", sf.Class, sm.Name, sm.Proto)
	}
	k := sm.ItemAt(req.Line)
	if req.Line <= sm.Header || k < 0 {
		locs, note := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: mid, Exact: true})
		return map[string]any{"locations": locs, "note": note, "method": p.MethodDescriptor(mid)}, nil
	}
	code, err := s.x.Code(mid)
	if err != nil {
		return nil, err
	}
	if k >= len(code) {
		k = len(code) - 1
	}
	cu := code[k].At
	note := ""
	if len(code) != len(sm.Items) {
		note = fmt.Sprintf("instruction count differs (smali %d, code %d)", len(sm.Items), len(code))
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
				return map[string]any{"locations": []Loc{l}, "cu": cu, "note": note, "method": p.MethodDescriptor(mid)}, nil
			}
			if near >= 0 {
				l := s.loc(f, mp.Spans[near].Start, mp.Spans[near].End)
				msg := fmt.Sprintf("cu %d (%s) prints without a span of its own; nearest earlier expression (cu %d)", cu, s.opAt(mid, cu), nearCU)
				if note != "" {
					msg += "; " + note
				}
				return map[string]any{"locations": []Loc{l}, "cu": cu, "note": msg, "method": p.MethodDescriptor(mid)}, nil
			}
		}
	}
	locs, n2 := s.definitionLocs(sym{Kind: srcmap.KMethod, ID: mid, Exact: true})
	return map[string]any{"locations": locs, "cu": cu, "note": "no expression span for this method; its declaration " + n2, "method": p.MethodDescriptor(mid)}, nil
}
