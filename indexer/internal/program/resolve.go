package program

import (
	"slices"
	"sync"
)

// Lookup tables built on demand (not stored in the index).
type lookups struct {
	once    sync.Once
	methods map[methodKey]uint32 // declared methods only
	fields  map[fieldKey]uint32  // declared fields only
	byDesc  map[string]uint32    // type descriptor -> TypeId

	subOnce sync.Once
	subs    map[uint32][]uint32 // TypeId -> the program classes naming it as superclass or interface

	useOnce sync.Once
	uses    map[uint32][]TypeUse // element TypeId -> the declarations whose descriptor names it
}

// TypeUse is a declaration whose descriptor names a type: Kind 'c' a class extending or
// implementing it, 'm' a method taking or returning it, 'f' a field of that type.
type TypeUse struct {
	Kind byte
	ID   uint32
	What string
}

// directSubs returns the program classes whose superclass or one of whose interfaces is t.
func (p *Program) directSubs(t uint32) []uint32 {
	l := p.lk()
	l.subOnce.Do(func() {
		l.subs = make(map[uint32][]uint32)
		for c := range p.ClassType {
			if sup := p.ClassSuper[c]; sup != None {
				l.subs[sup] = append(l.subs[sup], uint32(c))
			}
			for _, i := range p.Interfaces(uint32(c)) {
				l.subs[i] = append(l.subs[i], uint32(c))
			}
		}
	})
	return l.subs[t]
}

// Subtypes returns every program class below type t (not t's own class), breadth-first.
// EXACT over the program's superclass and interface edges; cost follows the answer size.
func (p *Program) Subtypes(t uint32) []uint32 {
	var out []uint32
	seen := map[uint32]bool{}
	queue := []uint32{t}
	for len(queue) > 0 {
		ty := queue[0]
		queue = queue[1:]
		for _, c := range p.directSubs(ty) {
			if !seen[c] {
				seen[c] = true
				out = append(out, c)
				queue = append(queue, p.ClassType[c])
			}
		}
	}
	return out
}

// ElementType strips array dimensions from type t; None when the element type was never
// interned.
func (p *Program) ElementType(t uint32) uint32 {
	d := p.TypeDescriptor(t)
	if len(d) == 0 || d[0] != '[' {
		return t
	}
	for len(d) > 0 && d[0] == '[' {
		d = d[1:]
	}
	return p.TypeByDescriptor(d)
}

// TypeUses returns the declarations whose descriptor names type t (by element type).
// EXACT by descriptor; built once over the program.
func (p *Program) TypeUses(t uint32) []TypeUse {
	l := p.lk()
	l.useOnce.Do(func() {
		l.uses = make(map[uint32][]TypeUse)
		add := func(ty uint32, u TypeUse) {
			if ty = p.ElementType(ty); ty != None {
				l.uses[ty] = append(l.uses[ty], u)
			}
		}
		for c := range p.ClassType {
			if sup := p.ClassSuper[c]; sup != None {
				add(sup, TypeUse{'c', uint32(c), "extends"})
			}
			for _, i := range p.Interfaces(uint32(c)) {
				add(i, TypeUse{'c', uint32(c), "implements"})
			}
			for _, m := range p.Methods(uint32(c)) {
				r, ps := p.ProtoTypes(p.MethodProto[m])
				add(r, TypeUse{'m', m, "returns it"})
				// one entry per method and type: the return type's, then each parameter type's
				seen := []uint32{p.ElementType(r)}
				for _, pt := range ps {
					ep := p.ElementType(pt)
					if !slices.Contains(seen, ep) {
						seen = append(seen, ep)
						add(pt, TypeUse{'m', m, "parameter"})
					}
				}
			}
			for _, f := range p.Fields(uint32(c)) {
				add(p.FieldType[f], TypeUse{'f', f, "field type"})
			}
		}
	})
	return l.uses[t]
}

var lookupCache sync.Map // *Program -> *lookups

func (p *Program) lk() *lookups {
	v, _ := lookupCache.LoadOrStore(p, &lookups{})
	l := v.(*lookups)
	l.once.Do(func() {
		l.methods = make(map[methodKey]uint32)
		for m, c := range p.MethodDecl {
			if c != None {
				l.methods[methodKey{p.MethodClass[m], p.MethodName[m], p.MethodProto[m]}] = uint32(m)
			}
		}
		l.fields = make(map[fieldKey]uint32)
		for f, c := range p.FieldDecl {
			if c != None {
				l.fields[fieldKey{p.FieldClass[f], p.FieldName[f], p.FieldType[f]}] = uint32(f)
			}
		}
		l.byDesc = make(map[string]uint32, len(p.TypeDesc))
		for t, s := range p.TypeDesc {
			l.byDesc[p.Str(s)] = uint32(t)
		}
	})
	return l
}

// TypeByDescriptor returns the TypeId of a descriptor, or None.
func (p *Program) TypeByDescriptor(desc string) uint32 {
	if t, ok := p.lk().byDesc[desc]; ok {
		return t
	}
	return None
}

// DeclaredMethod returns the method class type t declares with m's name and prototype.
func (p *Program) DeclaredMethod(t, name, proto uint32) uint32 {
	if id, ok := p.lk().methods[methodKey{t, name, proto}]; ok {
		return id
	}
	return None
}

func (p *Program) declaredField(t, name, ty uint32) uint32 {
	if id, ok := p.lk().fields[fieldKey{t, name, ty}]; ok {
		return id
	}
	return None
}

// MethodByDescriptor finds a declared method from "Lc;->name(..)r" parts: the class
// descriptor, the name and the prototype descriptor. It scans the class's methods.
func (p *Program) MethodByDescriptor(class, name, proto string) uint32 {
	c := p.ClassOfType(p.TypeByDescriptor(class))
	if c == None {
		return None
	}
	for _, m := range p.Methods(c) {
		if p.Str(p.MethodName[m]) == name && p.ProtoDescriptor(p.MethodProto[m]) == proto {
			return m
		}
	}
	return None
}

func (p *Program) isInterface(t uint32) bool {
	c := p.ClassOfType(t)
	return c != None && p.ClassAccess[c]&AccInterface != 0
}

// ResolveMethod returns the declaration a reference to method m resolves to.
//
// EXACT where the JVM's method resolution (JVMS §5.4.3.3/§5.4.3.4) finds one declaration
// among the program's classes: the class itself, then its superclasses, then its
// superinterfaces. Among several superinterface candidates the first in breadth-first
// order is taken (the JVM picks a maximally-specific one; HEURISTIC only then). None when
// the lookup reaches a class outside the program (the framework or a missing library).
func (p *Program) ResolveMethod(m uint32) uint32 {
	if m < uint32(len(p.MethodResolved)) {
		return p.MethodResolved[m]
	}
	return p.resolveMethod(m)
}

func (p *Program) resolveMethod(m uint32) uint32 {
	if m >= uint32(len(p.MethodClass)) {
		return None
	}
	if p.MethodDecl[m] != None {
		return m
	}
	name, proto := p.MethodName[m], p.MethodProto[m]
	var ifaces []uint32
	if !p.isInterface(p.MethodClass[m]) {
		seen := 0
		for t := p.MethodClass[m]; t != None && seen < 4096; seen++ {
			c := p.ClassOfType(t)
			if c == None {
				return None // the chain leaves the program: the declaration is outside it
			}
			if d := p.DeclaredMethod(t, name, proto); d != None {
				return d
			}
			ifaces = append(ifaces, p.Interfaces(c)...)
			t = p.ClassSuper[c]
		}
	} else {
		ifaces = []uint32{p.MethodClass[m]}
	}
	visited := map[uint32]bool{}
	for len(ifaces) > 0 && len(visited) < 65536 {
		t := ifaces[0]
		ifaces = ifaces[1:]
		if visited[t] {
			continue
		}
		visited[t] = true
		if d := p.DeclaredMethod(t, name, proto); d != None {
			return d
		}
		if c := p.ClassOfType(t); c != None {
			ifaces = append(ifaces, p.Interfaces(c)...)
		}
	}
	return None
}

// ResolveField returns the declaration a reference to field f resolves to (JVMS §5.4.3.2:
// the class, its superinterfaces recursively, then its superclass). EXACT over the
// program's classes; None when the lookup leaves the program.
func (p *Program) ResolveField(f uint32) uint32 {
	if f < uint32(len(p.FieldResolved)) {
		return p.FieldResolved[f]
	}
	return p.resolveField(f)
}

func (p *Program) resolveField(f uint32) uint32 {
	if f >= uint32(len(p.FieldClass)) {
		return None
	}
	if p.FieldDecl[f] != None {
		return f
	}
	name, ty := p.FieldName[f], p.FieldType[f]
	visited := map[uint32]bool{}
	var walk func(t uint32, depth int) uint32
	walk = func(t uint32, depth int) uint32 {
		if t == None || depth > 4096 || visited[t] {
			return None
		}
		visited[t] = true
		c := p.ClassOfType(t)
		if c == None {
			return None
		}
		if d := p.declaredField(t, name, ty); d != None {
			return d
		}
		for _, i := range p.Interfaces(c) {
			if d := walk(i, depth+1); d != None {
				return d
			}
		}
		return walk(p.ClassSuper[c], depth+1)
	}
	return walk(p.FieldClass[f], 0)
}

func (p *Program) resolveAll(_ *builder) {
	p.MethodResolved = nil
	p.FieldResolved = nil
	mr := make([]uint32, len(p.MethodClass))
	for m := range mr {
		mr[m] = p.resolveMethod(uint32(m))
	}
	fr := make([]uint32, len(p.FieldClass))
	for f := range fr {
		fr[f] = p.resolveField(uint32(f))
	}
	p.MethodResolved, p.FieldResolved = mr, fr
}

// Overrides returns the methods of the program's classes that override or implement
// declared method m: same name and prototype, declared in a subtype. EXACT as a
// hierarchy walk; package-private visibility rules are not applied.
func (p *Program) Overrides(m uint32) []uint32 {
	c := p.MethodDecl[m]
	if c == None || p.MethodAccess[m]&AccStatic != 0 || p.Str(p.MethodName[m])[0] == '<' {
		return nil
	}
	var out []uint32
	for _, oc := range p.Subtypes(p.ClassType[c]) {
		if d := p.DeclaredMethod(p.ClassType[oc], p.MethodName[m], p.MethodProto[m]); d != None {
			out = append(out, d)
		}
	}
	return out
}

// Supers returns the declarations m overrides or implements, nearest first.
func (p *Program) Supers(m uint32) []uint32 {
	c := p.MethodDecl[m]
	if c == None || p.MethodAccess[m]&AccStatic != 0 || p.Str(p.MethodName[m])[0] == '<' {
		return nil
	}
	var out []uint32
	visited := map[uint32]bool{}
	queue := []uint32{}
	if p.ClassSuper[c] != None {
		queue = append(queue, p.ClassSuper[c])
	}
	queue = append(queue, p.Interfaces(c)...)
	for len(queue) > 0 {
		t := queue[0]
		queue = queue[1:]
		if visited[t] {
			continue
		}
		visited[t] = true
		oc := p.ClassOfType(t)
		if oc == None {
			continue
		}
		if d := p.DeclaredMethod(t, p.MethodName[m], p.MethodProto[m]); d != None {
			out = append(out, d)
		}
		if p.ClassSuper[oc] != None {
			queue = append(queue, p.ClassSuper[oc])
		}
		queue = append(queue, p.Interfaces(oc)...)
	}
	return out
}

// IsSubtype reports whether type t is sub (or equal to) super through the program's classes.
func (p *Program) IsSubtype(t, super uint32) bool {
	visited := map[uint32]bool{}
	var walk func(t uint32) bool
	walk = func(t uint32) bool {
		if t == super {
			return true
		}
		if t == None || visited[t] {
			return false
		}
		visited[t] = true
		c := p.ClassOfType(t)
		if c == None {
			return false
		}
		if walk(p.ClassSuper[c]) {
			return true
		}
		for _, i := range p.Interfaces(c) {
			if walk(i) {
				return true
			}
		}
		return false
	}
	return walk(t)
}
