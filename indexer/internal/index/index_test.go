package index

import (
	"bufio"
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"dexrsnav/internal/smali"
)

func repoRoot() string {
	_, f, _, _ := runtime.Caller(0)
	return filepath.Clean(filepath.Join(filepath.Dir(f), "..", "..", ".."))
}

// Fixtures are dex-rs exports committed under tests/fixture with their inputs.
var fixtures = []struct{ export, input string }{
	{"multidex", "multidex.apk"},
	{"indy", "indy.dex"},
}

func fixture(name string) (string, string) {
	r := filepath.Join(repoRoot(), "tests", "fixture")
	for _, f := range fixtures {
		if f.export == name {
			return filepath.Join(r, f.export), filepath.Join(r, f.input)
		}
	}
	panic(name)
}

// dexrsBin is the dex-rs CLI, for the tests that compare with its dump and disasm.
func dexrsBin(t *testing.T) string {
	b := os.Getenv("DEXRS")
	if b == "" {
		b = "/opt/github/dex-rs/target-user/release/dexrs"
	}
	if _, err := os.Stat(b); err != nil {
		t.Skip("dexrs CLI not found (set DEXRS)")
	}
	return b
}

func scratch(t *testing.T) string {
	d := filepath.Join(repoRoot(), ".scratch", "gotest", t.Name())
	os.RemoveAll(d)
	if err := os.MkdirAll(d, 0o755); err != nil {
		t.Fatal(err)
	}
	return d
}

// extraExports lists further exports to check, as "export=input" pairs separated by ":"
// in DEXRS_NAV_EXPORTS (for example the hink export under .scratch).
func extraExports() [][2]string {
	var out [][2]string
	for _, e := range strings.Split(os.Getenv("DEXRS_NAV_EXPORTS"), ":") {
		if a, b, ok := strings.Cut(e, "="); ok {
			out = append(out, [2]string{a, b})
		}
	}
	return out
}

func allExports() [][2]string {
	out := extraExports()
	for _, f := range fixtures {
		e, i := fixture(f.export)
		out = append(out, [2]string{e, i})
	}
	return out
}

func TestIDsMatchMaps(t *testing.T) {
	for _, ex := range allExports() {
		x, _, err := Open(ex[0], ex[1], true, nil)
		if err != nil {
			t.Fatal(err)
		}
		r, err := x.Check(true)
		if err != nil {
			t.Fatal(err)
		}
		if r.MethodOutside+r.MethodWrongClass+r.FieldOutside+r.FieldWrongClass+r.ClassOutside+r.ExprNotInsn+r.ExprNoCode != 0 {
			t.Errorf("%s: maps disagree with the program: %+v", ex[0], r)
		}
		if r.MethodsOK == 0 || r.ExprOK == 0 {
			t.Errorf("%s: nothing checked: %+v", ex[0], r)
		}
		t.Logf("%s: %d methods, %d fields, %d classes, %d exprs agree", filepath.Base(ex[0]), r.MethodsOK, r.FieldsOK, r.ClassesOK, r.ExprOK)
	}
}

var (
	dumpMethod = regexp.MustCompile(`^    (?:direct|virtual) method_ids\[\d+\] (\S+): `)
	dumpInsn   = regexp.MustCompile(`^        ([0-9a-f]{4,8}): [0-9a-f]{4}`)
)

// The decoder finds the same instruction offsets as `dexrs dump`.
func TestDecodeMatchesDump(t *testing.T) {
	bin := dexrsBin(t)
	_, input := fixture("multidex")
	x, _, err := Open(fixtures0(), input, false, nil)
	if err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(bin, "dump", "--section", "code", input).Output()
	if err != nil && len(out) == 0 {
		t.Fatal(err)
	}
	p := x.Prog
	cur := ""
	got := map[string][]uint32{}
	sc := bufio.NewScanner(bytes.NewReader(out))
	sc.Buffer(make([]byte, 1<<20), 1<<24)
	for sc.Scan() {
		l := sc.Text()
		if m := dumpMethod.FindStringSubmatch(l); m != nil {
			cur = m[1]
			if _, seen := got[cur]; seen {
				cur = "" // a later duplicate definition (the first one wins)
			} else {
				got[cur] = nil
			}
			continue
		}
		if m := dumpInsn.FindStringSubmatch(l); m != nil && cur != "" {
			v, _ := strconv.ParseUint(m[1], 16, 32)
			got[cur] = append(got[cur], uint32(v))
		}
	}
	if len(got) < 100 {
		t.Fatalf("dump parsed %d methods", len(got))
	}
	checked := 0
	for desc, offs := range got {
		cls, rest, _ := strings.Cut(desc, "->")
		name, proto, _ := strings.Cut(rest, "(")
		m := p.MethodByDescriptor(cls, name, "("+proto)
		if m == None {
			// only in a later duplicate definition of its class (classes2.dex's Dup), which
			// the program shadows
			t.Logf("%s: not a method of the program (shadowed duplicate class)", desc)
			continue
		}
		code, err := x.Code(m)
		if err != nil {
			t.Errorf("%s: %v", desc, err)
			continue
		}
		// dump lists payloads too, as instructions at their offsets
		if len(code) != len(offs) {
			t.Errorf("%s: %d insns, dump %d", desc, len(code), len(offs))
			continue
		}
		for i := range code {
			if code[i].At != offs[i] {
				t.Errorf("%s: insn %d at %d, dump %d", desc, i, code[i].At, offs[i])
				break
			}
		}
		checked++
	}
	t.Logf("%d methods agree with dexrs dump", checked)
}

func fixtures0() string { e, _ := fixture("multidex"); return e }

// Every method's smali lists as many instruction lines as its code has instructions.
func TestSmaliItemsMatchCode(t *testing.T) {
	bin := dexrsBin(t)
	for _, ex := range allExports() {
		x, _, err := Open(ex[0], ex[1], false, nil)
		if err != nil {
			t.Fatal(err)
		}
		dir := filepath.Join(scratch(t), filepath.Base(ex[0]))
		if out, err := exec.Command(bin, "disasm", "-o", dir, ex[1]).CombinedOutput(); err != nil {
			t.Fatalf("disasm: %v %s", err, out)
		}
		methods, bad := 0, 0
		filepath.WalkDir(dir, func(path string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() || !strings.HasSuffix(path, ".smali") {
				return err
			}
			b, _ := os.ReadFile(path)
			f := smali.Parse(string(b))
			for _, sm := range f.Methods {
				m := x.Prog.MethodByDescriptor(f.Class, sm.Name, sm.Proto)
				if m == None {
					// a method of a later duplicate definition, which the program shadows
					if !strings.Contains(filepath.ToSlash(path), "/classes2/") && !strings.Contains(filepath.ToSlash(path), "/classes3/") {
						t.Errorf("%s->%s%s not in the program (%s)", f.Class, sm.Name, sm.Proto, path)
					}
					continue
				}
				code, err := x.Code(m)
				if err != nil {
					continue // abstract or native
				}
				methods++
				if len(code) != len(sm.Items) {
					bad++
					if bad < 10 {
						t.Errorf("%s->%s%s: code %d insns, smali %d lines", f.Class, sm.Name, sm.Proto, len(code), len(sm.Items))
					}
				}
			}
			return nil
		})
		os.RemoveAll(dir)
		if methods == 0 {
			t.Errorf("%s: no methods checked", ex[0])
		}
		t.Logf("%s: %d methods, %d mismatched", filepath.Base(ex[0]), methods, bad)
	}
}

func TestStaleness(t *testing.T) {
	e, in := fixture("indy")
	x, _, err := Open(e, in, false, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !Fresh(x.Meta, Current(e, in)) {
		t.Fatal("a just-built index is stale")
	}
	m := x.Meta
	m.ReportSHA = "0"
	if Fresh(m, Current(e, in)) {
		t.Fatal("a changed report.json hash is not noticed")
	}
	if _, built, err := Open(e, "", false, nil); err != nil || built {
		t.Fatalf("reopen with the recorded input rebuilt (%v, %v)", built, err)
	}
}

// The subtype and type-use indexes agree with the whole-program scans they replace.
func TestHierarchyIndexes(t *testing.T) {
	for _, ex := range allExports() {
		x, _, err := Open(ex[0], ex[1], false, nil)
		if err != nil {
			t.Fatal(err)
		}
		p := x.Prog
		for c := range p.ClassType {
			ty := p.ClassType[c]
			want := map[uint32]bool{}
			for oc := range p.ClassType {
				if oc != c && p.IsSubtype(p.ClassType[oc], ty) {
					want[uint32(oc)] = true
				}
			}
			got := p.Subtypes(ty)
			if len(got) != len(want) {
				t.Fatalf("%s: %d subtypes, scan %d", p.ClassDescriptor(uint32(c)), len(got), len(want))
			}
			for _, g := range got {
				if !want[g] {
					t.Fatalf("%s: %s is not a subtype", p.ClassDescriptor(uint32(c)), p.ClassDescriptor(g))
				}
			}
			uses := 0
			for oc := range p.ClassType {
				if p.ElementType(p.ClassSuper[oc]) == ty {
					uses++
				}
				for _, i := range p.Interfaces(uint32(oc)) {
					if i == ty {
						uses++
					}
				}
				for _, m := range p.Methods(uint32(oc)) {
					r, ps := p.ProtoTypes(p.MethodProto[m])
					named := p.ElementType(r) == ty
					for _, pt := range ps {
						named = named || p.ElementType(pt) == ty
					}
					if named {
						uses++
					}
				}
				for _, f := range p.Fields(uint32(oc)) {
					if p.ElementType(p.FieldType[f]) == ty {
						uses++
					}
				}
			}
			if n := len(p.TypeUses(ty)); n != uses {
				t.Fatalf("%s: %d type uses, scan %d", p.ClassDescriptor(uint32(c)), n, uses)
			}
		}
		t.Logf("%s: %d classes agree", filepath.Base(ex[0]), len(p.ClassType))
	}
}
