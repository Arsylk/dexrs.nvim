// Package program mirrors the global ids dex-rs gives a program's symbols, so that the ids
// in an export's source maps can be resolved to descriptors and instructions.
//
// EXACT: the ids follow dexrs-model's interning (crates/dexrs-model/src/program.rs `load`
// and `commit`): DEX files in load order; per file the field_ids table, then the method_ids
// table, each entry interned by (declaring type, name, type or prototype) and given the next
// id when new. ClassIds number the class definitions across files in order, the first
// definition of a descriptor winning. The framework class set is joined after every DEX file,
// so it never shifts these ids. Two TypeIds (Object, Throwable) are interned first.
package program

import (
	"fmt"
	"strings"

	"dexrsnav/internal/dex"
)

// None marks an absent id.
const None = ^uint32(0)

// Access flags used here.
const (
	AccStatic    = 0x0008
	AccInterface = 0x0200
	AccAbstract  = 0x0400
	AccSynthetic = 0x1000
)

// Site kinds of the reference index.
const (
	SiteCall      uint8 = 1 // invoke-*: target MethodId
	SiteLambda    uint8 = 2 // invoke-custom through LambdaMetafactory: target = implementation MethodId
	SiteRead      uint8 = 3 // iget/sget: target FieldId
	SiteWrite     uint8 = 4 // iput/sput: target FieldId
	SiteType      uint8 = 5 // type operand: target TypeId
	SiteHandle    uint8 = 6 // const-method-handle naming a method: target MethodId
	SiteHandleFld uint8 = 7 // const-method-handle naming a field: target FieldId
)

// Program is the symbol and class tables of one artifact, with the reference sites of every
// method with code.
type Program struct {
	Dexes []string // labels in load order

	Strs []string // decoded strings, only the ones the tables use

	TypeDesc []uint32 // TypeId -> Strs index

	ProtoRet    []uint32
	ProtoParOff []uint32 // CSR into ProtoPars, len = protos+1
	ProtoPars   []uint32

	FieldClass, FieldName, FieldType     []uint32
	MethodClass, MethodName, MethodProto []uint32

	// Classes (ClassId order).
	ClassType, ClassSuper, ClassAccess, ClassDex []uint32
	ClassIfOff, ClassIfs                         []uint32 // CSR of interfaces (TypeIds)
	ClassMemOff, ClassMethods                    []uint32 // CSR of declared methods (MethodIds)
	ClassFldOff, ClassFields                     []uint32 // CSR of declared fields (FieldIds)
	TypeClass                                    []uint32 // TypeId -> ClassId or None

	// Declared members: MethodId -> ClassId (None when no defined class declares it).
	MethodDecl, MethodAccess, MethodCodeDex, MethodCodeOff []uint32
	FieldDecl, FieldAccess                                 []uint32

	// Resolution: the declaration a member reference resolves to, per the JVM's lookup over
	// the program's classes (None when the lookup leaves the program).
	MethodResolved, FieldResolved []uint32

	// Reference sites, CSR by MethodId: SiteOff[m]..SiteOff[m+1].
	SiteOff    []uint32
	SiteCU     []uint32
	SiteKind   []uint8
	SiteOp     []uint8
	SiteTarget []uint32
}

type fieldKey struct{ class, name, ty uint32 }
type methodKey struct{ class, name, proto uint32 }

type builder struct {
	p       *Program
	strs    map[string]uint32 // raw MUTF-8 -> Strs index
	types   map[uint32]uint32 // Strs index -> TypeId
	protos  map[string]uint32
	fields  map[fieldKey]uint32
	methods map[methodKey]uint32
}

func (b *builder) str(raw []byte) uint32 {
	if id, ok := b.strs[string(raw)]; ok {
		return id
	}
	id := uint32(len(b.p.Strs))
	b.p.Strs = append(b.p.Strs, dex.DecodeMUTF8(raw))
	b.strs[string(raw)] = id
	return id
}

func (b *builder) typ(s uint32) uint32 {
	if id, ok := b.types[s]; ok {
		return id
	}
	id := uint32(len(b.p.TypeDesc))
	b.p.TypeDesc = append(b.p.TypeDesc, s)
	b.types[s] = id
	return id
}

func (b *builder) proto(ret uint32, params []uint32) uint32 {
	var sb strings.Builder
	fmt.Fprint(&sb, ret)
	for _, t := range params {
		fmt.Fprintf(&sb, ",%d", t)
	}
	k := sb.String()
	if id, ok := b.protos[k]; ok {
		return id
	}
	p := b.p
	id := uint32(len(p.ProtoRet))
	p.ProtoRet = append(p.ProtoRet, ret)
	p.ProtoPars = append(p.ProtoPars, params...)
	p.ProtoParOff = append(p.ProtoParOff, uint32(len(p.ProtoPars)))
	b.protos[k] = id
	return id
}

type dexMap struct {
	f                      *dex.File
	types, fields, methods []uint32
	protos                 []uint32
}

type pendingClass struct {
	dexIdx int
	def    dex.ClassDef
	data   dex.ClassData
}

// Load reads the artifact at path and builds the program.
func Load(path string) (*Program, error) {
	entries, err := dex.OpenArtifact(path)
	if err != nil {
		return nil, err
	}
	if len(entries) == 0 {
		return nil, fmt.Errorf("%s: no DEX files", path)
	}
	return Build(entries)
}

// Build builds the program of entries, which are in load order.
func Build(entries []dex.Entry) (*Program, error) {
	p := &Program{ProtoParOff: []uint32{0}}
	b := &builder{p: p, strs: map[string]uint32{}, types: map[uint32]uint32{}, protos: map[string]uint32{},
		fields: map[fieldKey]uint32{}, methods: map[methodKey]uint32{}}
	// Program::new interns these two types first.
	b.typ(b.str([]byte("Ljava/lang/Object;")))
	b.typ(b.str([]byte("Ljava/lang/Throwable;")))

	maps := make([]dexMap, len(entries))
	var classes []pendingClass
	for di, e := range entries {
		f := e.File
		p.Dexes = append(p.Dexes, e.Label)
		m := dexMap{f: f}
		m.types = make([]uint32, f.TypeIDsSize)
		for i := range f.TypeIDsSize {
			m.types[i] = b.typ(b.str(f.StringData(f.TypeDescIdx(i))))
		}
		lt := func(i uint32) uint32 {
			if i < uint32(len(m.types)) {
				return m.types[i]
			}
			return None
		}
		m.protos = make([]uint32, f.ProtoIDsSize)
		for i := range f.ProtoIDsSize {
			pr := f.ProtoAt(i)
			ps := make([]uint32, len(pr.Params))
			for k, t := range pr.Params {
				ps[k] = lt(t)
			}
			m.protos[i] = b.proto(lt(pr.Return), ps)
		}
		m.fields = make([]uint32, f.FieldIDsSize)
		for i := range f.FieldIDsSize {
			fi := f.FieldAt(i)
			k := fieldKey{lt(fi.Class), b.str(f.StringData(fi.Name)), lt(fi.Type)}
			id, ok := b.fields[k]
			if !ok {
				id = uint32(len(p.FieldClass))
				p.FieldClass = append(p.FieldClass, k.class)
				p.FieldName = append(p.FieldName, k.name)
				p.FieldType = append(p.FieldType, k.ty)
				b.fields[k] = id
			}
			m.fields[i] = id
		}
		m.methods = make([]uint32, f.MethodIDsSize)
		for i := range f.MethodIDsSize {
			mi := f.MethodAt(i)
			pr := None
			if mi.Proto < uint32(len(m.protos)) {
				pr = m.protos[mi.Proto]
			}
			k := methodKey{lt(mi.Class), b.str(f.StringData(mi.Name)), pr}
			id, ok := b.methods[k]
			if !ok {
				id = uint32(len(p.MethodClass))
				p.MethodClass = append(p.MethodClass, k.class)
				p.MethodName = append(p.MethodName, k.name)
				p.MethodProto = append(p.MethodProto, k.proto)
				b.methods[k] = id
			}
			m.methods[i] = id
		}
		maps[di] = m
		for i := range f.ClassDefsSize {
			cd := f.ClassDefAt(i)
			data, err := f.ClassDataAt(cd.DataOff)
			if err != nil {
				return nil, fmt.Errorf("%s: class_defs[%d]: %w", e.Label, i, err)
			}
			classes = append(classes, pendingClass{dexIdx: di, def: cd, data: data})
		}
	}

	nm, nf := uint32(len(p.MethodClass)), uint32(len(p.FieldClass))
	p.TypeClass = filled(len(p.TypeDesc), None)
	p.MethodDecl, p.MethodAccess = filled(int(nm), None), make([]uint32, nm)
	p.MethodCodeDex, p.MethodCodeOff = filled(int(nm), None), make([]uint32, nm)
	p.FieldDecl, p.FieldAccess = filled(int(nf), None), make([]uint32, nf)
	p.ClassIfOff, p.ClassMemOff, p.ClassFldOff = []uint32{0}, []uint32{0}, []uint32{0}

	for _, pc := range classes {
		m := maps[pc.dexIdx]
		if pc.def.Class >= uint32(len(m.types)) {
			continue
		}
		ty := m.types[pc.def.Class]
		if p.TypeClass[ty] != None {
			continue // a duplicate definition: the first one wins
		}
		cid := uint32(len(p.ClassType))
		p.TypeClass[ty] = cid
		p.ClassType = append(p.ClassType, ty)
		sup := None
		if pc.def.Super != dex.NoIndex && pc.def.Super < uint32(len(m.types)) {
			sup = m.types[pc.def.Super]
		}
		p.ClassSuper = append(p.ClassSuper, sup)
		p.ClassAccess = append(p.ClassAccess, pc.def.Access)
		p.ClassDex = append(p.ClassDex, uint32(pc.dexIdx))
		if pc.def.InterfacesOff != 0 {
			for _, t := range m.f.TypeList(pc.def.InterfacesOff) {
				if t < uint32(len(m.types)) {
					p.ClassIfs = append(p.ClassIfs, m.types[t])
				}
			}
		}
		p.ClassIfOff = append(p.ClassIfOff, uint32(len(p.ClassIfs)))
		for _, em := range pc.data.Methods {
			if em.MethodIdx >= uint32(len(m.methods)) {
				continue
			}
			mid := m.methods[em.MethodIdx]
			// A member listed by another class's data is not this class's (dexrs-model finish).
			if p.MethodClass[mid] != ty || p.MethodDecl[mid] != None {
				continue
			}
			p.MethodDecl[mid] = cid
			p.MethodAccess[mid] = em.Access
			if em.CodeOff != 0 {
				p.MethodCodeDex[mid] = uint32(pc.dexIdx)
				p.MethodCodeOff[mid] = em.CodeOff
			}
			p.ClassMethods = append(p.ClassMethods, mid)
		}
		p.ClassMemOff = append(p.ClassMemOff, uint32(len(p.ClassMethods)))
		for _, ef := range pc.data.Fields {
			if ef.FieldIdx >= uint32(len(m.fields)) {
				continue
			}
			fid := m.fields[ef.FieldIdx]
			if p.FieldClass[fid] != ty || p.FieldDecl[fid] != None {
				continue
			}
			p.FieldDecl[fid] = cid
			acc := ef.Access
			if ef.Static {
				acc |= AccStatic
			}
			p.FieldAccess[fid] = acc
			p.ClassFields = append(p.ClassFields, fid)
		}
		p.ClassFldOff = append(p.ClassFldOff, uint32(len(p.ClassFields)))
	}

	p.buildSites(maps, b)
	p.resolveAll(b)
	return p, nil
}

func filled(n int, v uint32) []uint32 {
	s := make([]uint32, n)
	for i := range s {
		s[i] = v
	}
	return s
}

const lmfClass = "Ljava/lang/invoke/LambdaMetafactory;"

// buildSites decodes the code of every declared method and records its reference sites.
func (p *Program) buildSites(maps []dexMap, b *builder) {
	nm := len(p.MethodClass)
	p.SiteOff = make([]uint32, nm+1)
	lmf := None
	if s, ok := b.strs[lmfClass]; ok {
		if t, ok := b.types[s]; ok {
			lmf = t
		}
	}
	for mid := range nm {
		p.SiteOff[mid] = uint32(len(p.SiteCU))
		di := p.MethodCodeDex[mid]
		if di == None {
			continue
		}
		m := maps[di]
		dex.Decode(m.f.Insns(p.MethodCodeOff[mid]), func(in dex.Insn) {
			kind, target := uint8(0), None
			at := func(s []uint32, i uint32) uint32 {
				if i < uint32(len(s)) {
					return s[i]
				}
				return None
			}
			switch in.Ref {
			case dex.RefMethod:
				kind, target = SiteCall, at(m.methods, in.Index)
			case dex.RefFieldRead:
				kind, target = SiteRead, at(m.fields, in.Index)
			case dex.RefFieldWrite:
				kind, target = SiteWrite, at(m.fields, in.Index)
			case dex.RefType:
				kind, target = SiteType, at(m.types, in.Index)
			case dex.RefCallSite:
				// EXACT for LambdaMetafactory bootstraps: the implementation method is the
				// first method-handle argument after the bootstrap.
				boot, args, ok := m.f.CallSiteHandles(in.Index)
				if !ok {
					return
				}
				bh, ok := m.f.MethodHandleAt(boot)
				if !ok || bh.IsField() || at(m.methods, bh.MemberID) == None {
					return
				}
				if p.MethodClass[at(m.methods, bh.MemberID)] != lmf {
					return
				}
				for _, a := range args {
					h, ok := m.f.MethodHandleAt(a)
					if ok && !h.IsField() {
						kind, target = SiteLambda, at(m.methods, h.MemberID)
						break
					}
				}
			case dex.RefMethodHandle:
				h, ok := m.f.MethodHandleAt(in.Index)
				if !ok {
					return
				}
				if h.IsField() {
					kind, target = SiteHandleFld, at(m.fields, h.MemberID)
				} else {
					kind, target = SiteHandle, at(m.methods, h.MemberID)
				}
			}
			if kind == 0 || target == None {
				return
			}
			p.SiteCU = append(p.SiteCU, in.At)
			p.SiteKind = append(p.SiteKind, kind)
			p.SiteOp = append(p.SiteOp, in.Op)
			p.SiteTarget = append(p.SiteTarget, target)
		})
	}
	p.SiteOff[nm] = uint32(len(p.SiteCU))
}

// ---- lookups ----

// Str returns string i.
func (p *Program) Str(i uint32) string {
	if i < uint32(len(p.Strs)) {
		return p.Strs[i]
	}
	return "?"
}

// TypeDescriptor returns the descriptor of type t.
func (p *Program) TypeDescriptor(t uint32) string {
	if t < uint32(len(p.TypeDesc)) {
		return p.Str(p.TypeDesc[t])
	}
	return "?"
}

// ProtoDescriptor returns "(params)ret".
func (p *Program) ProtoDescriptor(pr uint32) string {
	if pr >= uint32(len(p.ProtoRet)) {
		return "(?)?"
	}
	var sb strings.Builder
	sb.WriteByte('(')
	for _, t := range p.ProtoPars[p.ProtoParOff[pr]:p.ProtoParOff[pr+1]] {
		sb.WriteString(p.TypeDescriptor(t))
	}
	sb.WriteByte(')')
	sb.WriteString(p.TypeDescriptor(p.ProtoRet[pr]))
	return sb.String()
}

// ProtoTypes returns the return type and the parameter types of pr.
func (p *Program) ProtoTypes(pr uint32) (uint32, []uint32) {
	if pr >= uint32(len(p.ProtoRet)) {
		return None, nil
	}
	return p.ProtoRet[pr], p.ProtoPars[p.ProtoParOff[pr]:p.ProtoParOff[pr+1]]
}

// MethodDescriptor returns "Lclass;->name(params)ret".
func (p *Program) MethodDescriptor(m uint32) string {
	if m >= uint32(len(p.MethodClass)) {
		return fmt.Sprintf("method#%d", m)
	}
	return p.TypeDescriptor(p.MethodClass[m]) + "->" + p.Str(p.MethodName[m]) + p.ProtoDescriptor(p.MethodProto[m])
}

// FieldDescriptor returns "Lclass;->name:type".
func (p *Program) FieldDescriptor(f uint32) string {
	if f >= uint32(len(p.FieldClass)) {
		return fmt.Sprintf("field#%d", f)
	}
	return p.TypeDescriptor(p.FieldClass[f]) + "->" + p.Str(p.FieldName[f]) + ":" + p.TypeDescriptor(p.FieldType[f])
}

// ClassDescriptor returns the descriptor of class c.
func (p *Program) ClassDescriptor(c uint32) string {
	if c >= uint32(len(p.ClassType)) {
		return fmt.Sprintf("class#%d", c)
	}
	return p.TypeDescriptor(p.ClassType[c])
}

// ClassOfType returns the ClassId defining type t, or None.
func (p *Program) ClassOfType(t uint32) uint32 {
	if t < uint32(len(p.TypeClass)) {
		return p.TypeClass[t]
	}
	return None
}

// Interfaces returns the direct interfaces of class c.
func (p *Program) Interfaces(c uint32) []uint32 { return p.ClassIfs[p.ClassIfOff[c]:p.ClassIfOff[c+1]] }

// Methods returns the declared methods of class c.
func (p *Program) Methods(c uint32) []uint32 {
	return p.ClassMethods[p.ClassMemOff[c]:p.ClassMemOff[c+1]]
}

// Fields returns the declared fields of class c.
func (p *Program) Fields(c uint32) []uint32 {
	return p.ClassFields[p.ClassFldOff[c]:p.ClassFldOff[c+1]]
}

// Sites returns the index range of method m's reference sites.
func (p *Program) Sites(m uint32) (uint32, uint32) {
	if m+1 >= uint32(len(p.SiteOff)) {
		return 0, 0
	}
	return p.SiteOff[m], p.SiteOff[m+1]
}

// SiteAt returns the index of method m's site at code unit cu, or None.
func (p *Program) SiteAt(m, cu uint32) uint32 {
	lo, hi := p.Sites(m)
	for lo < hi {
		mid := (lo + hi) / 2
		switch {
		case p.SiteCU[mid] < cu:
			lo = mid + 1
		case p.SiteCU[mid] > cu:
			hi = mid
		default:
			return mid
		}
	}
	return None
}
