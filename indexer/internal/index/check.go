package index

import (
	"fmt"
	"path/filepath"

	"dexrsnav/internal/srcmap"
)

// CheckReport counts how well the export's maps agree with the program tables. Every
// count but the *OK ones and NameDiffers should be zero when the ids are mirrored exactly.
type CheckReport struct {
	MethodsOK, MethodOutside, MethodWrongClass int
	FieldsOK, FieldOutside, FieldWrongClass    int
	ClassesOK, ClassOutside                    int
	NameDiffers                                int // printed name differs from the dex name (aliases, ctors)
	ExprOK, ExprNotInsn, ExprNoCode            int
	Examples                                   []string
}

func (r *CheckReport) example(format string, args ...any) {
	if len(r.Examples) < 20 {
		r.Examples = append(r.Examples, fmt.Sprintf(format, args...))
	}
}

// Check validates the index against its program. exprs also decodes the code of every
// method with expression spans and checks each provenance code unit is an instruction.
func (x *Index) Check(exprs bool) (*CheckReport, error) {
	p := x.Prog
	if p == nil {
		return nil, fmt.Errorf("no program")
	}
	r := &CheckReport{}
	for i, k := range x.DeclKind {
		d := uint32(i)
		id := x.DeclID[d]
		owner := None
		if o := x.DeclOuter[d]; o != None {
			owner = x.DeclID[o]
		}
		switch {
		case k == srcmap.KClass:
			if id >= uint32(len(p.ClassType)) {
				r.ClassOutside++
				r.example("class %d outside the program", id)
				continue
			}
			r.ClassesOK++
		case k == srcmap.KMethod:
			if id >= uint32(len(p.MethodClass)) || p.MethodDecl[id] == None {
				r.MethodOutside++
				r.example("method %d not declared by a program class (%s)", id, x.Files[x.DeclFile[d]])
				continue
			}
			if owner != None && p.MethodDecl[id] != owner {
				r.MethodWrongClass++
				r.example("method %s printed in class %s", p.MethodDescriptor(id), p.ClassDescriptor(owner))
				continue
			}
			r.MethodsOK++
			n := p.Str(p.MethodName[id])
			if n != x.DeclName[d] {
				r.NameDiffers++
			}
		case k == srcmap.KField:
			if id >= uint32(len(p.FieldClass)) || p.FieldDecl[id] == None {
				r.FieldOutside++
				r.example("field %d not declared by a program class", id)
				continue
			}
			if owner != None && p.FieldDecl[id] != owner {
				r.FieldWrongClass++
				r.example("field %s printed in class %s", p.FieldDescriptor(id), p.ClassDescriptor(owner))
				continue
			}
			r.FieldsOK++
			if p.Str(p.FieldName[id]) != x.DeclName[d] {
				r.NameDiffers++
			}
		}
	}
	if !exprs {
		return r, nil
	}
	starts := map[uint32]map[uint32]bool{}
	for _, rel := range x.Files {
		m, err := srcmap.ParseFile(filepath.Join(x.Root, rel+".map"))
		if err != nil {
			return nil, err
		}
		for _, s := range m.Spans {
			if s.Kind != srcmap.KExpr {
				continue
			}
			set, ok := starts[s.ID]
			if !ok {
				code, err := x.Code(s.ID)
				if err != nil {
					starts[s.ID] = nil
				} else {
					set = make(map[uint32]bool, len(code))
					for _, in := range code {
						set[in.At] = true
					}
					starts[s.ID] = set
				}
			}
			switch {
			case set == nil:
				r.ExprNoCode++
				r.example("expr of method %d (no code) in %s", s.ID, rel)
			case set[s.CU]:
				r.ExprOK++
			default:
				r.ExprNotInsn++
				r.example("expr %s @%d is not an instruction start (%s)", p.MethodDescriptor(s.ID), s.CU, rel)
			}
		}
	}
	return r, nil
}
