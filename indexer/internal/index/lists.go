package index

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"dexrsnav/internal/srcmap"
)

// ListNames are the picker lists written beside the index.
var ListNames = map[uint8]string{srcmap.KClass: "classes.tsv", srcmap.KMethod: "methods.tsv", srcmap.KField: "fields.tsv"}

func listsExist(root string) bool {
	for _, name := range ListNames {
		if st, err := os.Stat(filepath.Join(root, Dir, name)); err != nil || !st.Mode().IsRegular() {
			return false
		}
	}
	return true
}

func clean(s string) string {
	return strings.Map(func(r rune) rune {
		if r == '\t' || r == '\n' || r == '\r' {
			return ' '
		}
		return r
	}, s)
}

// Params returns the parenthesised parameter list in a method head, or "()".
func Params(head, name string) string {
	i := strings.Index(head, name+"(")
	if i < 0 {
		i = strings.IndexByte(head, '(')
	} else {
		i += len(name)
	}
	if i < 0 {
		return "()"
	}
	depth := 0
	for j := i; j < len(head); j++ {
		switch head[j] {
		case '(':
			depth++
		case ')':
			depth--
			if depth == 0 {
				return head[i : j+1]
			}
		}
	}
	return head[i:]
}

// Display returns the picker text of declaration d.
func (x *Index) Display(d uint32) string {
	k := x.DeclKind[d]
	switch {
	case k == srcmap.KClass && !x.DeclSynth[d]:
		return x.QualifiedName(d)
	case k == srcmap.KClass: // synthesised constructor
		return x.QualifiedName(x.DeclOuter[d]) + "." + x.DeclName[d] + "() [synthesised]"
	}
	owner := ""
	if o := x.DeclOuter[d]; o != None {
		owner = x.QualifiedName(o) + "."
	}
	if k == srcmap.KMethod {
		if x.DeclName[d] == "<clinit>" {
			return owner + "static {}"
		}
		return owner + x.DeclName[d] + Params(x.DeclHead[d], x.DeclName[d])
	}
	return owner + x.DeclName[d]
}

// Descriptor returns the dex descriptor of declaration d, from nav.jsonl or the program.
func (x *Index) Descriptor(d uint32) string {
	id := x.DeclID[d]
	if n := x.Nav; n != nil {
		switch x.DeclKind[d] {
		case srcmap.KClass:
			if desc := n.ClassDesc(id); desc != "" {
				if x.DeclSynth[d] {
					return desc + "-><init>()V"
				}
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
	p := x.Prog
	if p == nil {
		return ""
	}
	switch x.DeclKind[d] {
	case srcmap.KClass:
		if x.DeclSynth[d] {
			return p.ClassDescriptor(id) + "-><init>()V"
		}
		return p.ClassDescriptor(id)
	case srcmap.KMethod:
		return p.MethodDescriptor(id)
	case srcmap.KField:
		return p.FieldDescriptor(id)
	}
	return ""
}

func (x *Index) writeLists(dir string) error {
	ws := map[uint8]*bufio.Writer{}
	var fs []*os.File
	for k, n := range ListNames {
		f, err := os.Create(filepath.Join(dir, n+".tmp"))
		if err != nil {
			return err
		}
		fs = append(fs, f)
		ws[k] = bufio.NewWriterSize(f, 1<<20)
	}
	for i := range x.DeclKind {
		d := uint32(i)
		k := x.DeclKind[d]
		list := k
		if k == srcmap.KClass && x.DeclSynth[d] {
			list = srcmap.KMethod
		}
		fmt.Fprintf(ws[list], "%s\t%s\t%s\t%d\t%d\t%d\t%s\n", srcmap.KindName(k), clean(x.Display(d)),
			x.Files[x.DeclFile[d]], x.DeclLine[d]+1, x.DeclCol[d], x.DeclID[d], clean(x.Descriptor(d)))
	}
	for _, w := range ws {
		if err := w.Flush(); err != nil {
			return err
		}
	}
	for _, f := range fs {
		if err := f.Close(); err != nil {
			return err
		}
	}
	for _, n := range ListNames {
		p := filepath.Join(dir, n)
		if err := os.Rename(p+".tmp", p); err != nil {
			return err
		}
	}
	return nil
}
