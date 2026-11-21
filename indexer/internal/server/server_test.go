package server

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"dexrsnav/internal/index"
	"dexrsnav/internal/srcmap"
)

func repoRoot() string {
	_, f, _, _ := runtime.Caller(0)
	return filepath.Clean(filepath.Join(filepath.Dir(f), "..", "..", ".."))
}

func open(t *testing.T, export, input string) *Server {
	t.Helper()
	fx := filepath.Join(repoRoot(), "tests", "fixture")
	if !filepath.IsAbs(export) {
		export, input = filepath.Join(fx, export), filepath.Join(fx, input)
	}
	x, _, err := index.Open(export, input, false, nil)
	if err != nil {
		t.Fatal(err)
	}
	return New(x)
}

// at returns the 0-based line and byte column of the nth occurrence (from 1) of needle in
// file, moved by delta bytes.
func at(t *testing.T, s *Server, rel, needle string, nth, delta int) (string, int, int) {
	t.Helper()
	path := filepath.Join(s.root, rel)
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	text := string(b)
	off := -1
	for range nth {
		i := strings.Index(text[off+1:], needle)
		if i < 0 {
			t.Fatalf("%q not found %d times in %s", needle, nth, rel)
		}
		off += 1 + i
	}
	off += delta
	line := strings.Count(text[:off], "\n")
	col := off - (strings.LastIndexByte(text[:off], '\n') + 1)
	return path, line, col
}

type result struct {
	Target struct {
		Kind, Descriptor, How, Outside string
		Exact                          bool
	}
	Locations []Loc
	Items     []Loc
	Lines     []string
	Note      string
}

func call(t *testing.T, s *Server, req map[string]any) result {
	t.Helper()
	b, _ := json.Marshal(req)
	resp := s.Handle(b)
	if !resp.OK {
		t.Fatalf("%s: %s", b, resp.Error)
	}
	rb, _ := json.Marshal(resp.Result)
	var r result
	if err := json.Unmarshal(rb, &r); err != nil {
		t.Fatal(err)
	}
	return r
}

func cursor(t *testing.T, s *Server, op, rel, needle string, nth, delta int, word string) result {
	t.Helper()
	f, l, c := at(t, s, rel, needle, nth, delta)
	return call(t, s, map[string]any{"op": op, "file": f, "line": l, "col": c, "word": word})
}

func wantLoc(t *testing.T, locs []Loc, rel string, lnum int, text string) {
	t.Helper()
	for _, l := range locs {
		if strings.HasSuffix(l.File, rel) && l.Lnum == lnum && strings.Contains(l.Text, text) {
			return
		}
	}
	t.Errorf("no location %s:%d %q in %+v", rel, lnum, text, locs)
}

func TestDefinitionAcrossDexFiles(t *testing.T) {
	s := open(t, "multidex", "multidex.apk")
	// Caller is in classes.dex, Callee in classes2.dex.
	r := cursor(t, s, "definition", "fixtures/multidex/Caller.java", "compute(21)", 1, 2, "compute")
	if r.Target.Descriptor != "Lfixtures/multidex/Callee;->compute(I)I" || !r.Target.Exact {
		t.Fatalf("target %+v", r.Target)
	}
	wantLoc(t, r.Locations, "fixtures/multidex/Callee.java", 6, "compute(int x)")
	if !r.Locations[0].Exact || !strings.HasPrefix(s.x.Files[0], "fixtures") {
		t.Errorf("inexact %+v", r.Locations)
	}
	// On the qualifier: the class.
	r = cursor(t, s, "definition", "fixtures/multidex/Caller.java", "Callee.compute", 1, 1, "Callee")
	if r.Target.Kind != "class" || r.Target.Descriptor != "Lfixtures/multidex/Callee;" {
		t.Fatalf("qualifier target %+v", r.Target)
	}
	wantLoc(t, r.Locations, "fixtures/multidex/Callee.java", 3, "class Callee")
	// A parameter type in a declaration: the class, from the method's descriptor.
	r = cursor(t, s, "definition", "fixtures/multidex/Caller.java", "Callee c", 1, 0, "Callee")
	if r.Target.Kind != "class" || !r.Target.Exact {
		t.Fatalf("param type target %+v", r.Target)
	}
	// new Callee(): the constructor is not printed, so the class.
	r = cursor(t, s, "definition", "fixtures/multidex/Caller.java", "new Callee()", 1, 5, "Callee")
	wantLoc(t, r.Locations, "fixtures/multidex/Callee.java", 3, "class Callee")
}

func TestDefinitionResolvesInheritedMembers(t *testing.T) {
	s := open(t, "multidex", "multidex.apk")
	// r.corners() on a Rect resolves to Square.corners (JVM lookup up the superclasses).
	r := cursor(t, s, "definition", "fixtures/shapes/ShapeUser.java", "corners()", 1, 0, "corners")
	if r.Target.Descriptor != "Lfixtures/shapes/Square;->corners()I" {
		t.Fatalf("target %+v", r.Target)
	}
	wantLoc(t, r.Locations, "fixtures/shapes/Square.java", 15, "corners()")
	// s.describe() through the interface: Shape.describe.
	r = cursor(t, s, "definition", "fixtures/shapes/ShapeUser.java", "s.describe()", 1, 2, "describe")
	if r.Target.Descriptor != "Lfixtures/shapes/Shape;->describe()Ljava/lang/String;" {
		t.Fatalf("interface target %+v", r.Target)
	}
	// A field read in another class's method: Square.side read in Rect.
	r = cursor(t, s, "definition", "fixtures/shapes/Rect.java", "this.side", 1, 5, "side")
	if r.Target.Descriptor != "Lfixtures/shapes/Square;->side:D" {
		t.Fatalf("field target %+v", r.Target)
	}
	wantLoc(t, r.Locations, "fixtures/shapes/Square.java", 4, "side")
	// A framework method: no location, said so.
	r = cursor(t, s, "definition", "fixtures/shapes/Square.java", "concat", 1, 0, "concat")
	if r.Target.Outside != "Ljava/lang/String;->concat(Ljava/lang/String;)Ljava/lang/String;" || len(r.Locations) != 0 {
		t.Fatalf("framework target %+v %+v", r.Target, r.Locations)
	}
}

func TestReferences(t *testing.T) {
	s := open(t, "multidex", "multidex.apk")
	// BaseShape.name: written in the constructor, read in describe() of BaseShape and Square.
	r := cursor(t, s, "references", "fixtures/shapes/BaseShape.java", "String name;", 1, 7, "name")
	if r.Target.Descriptor != "Lfixtures/shapes/BaseShape;->name:Ljava/lang/String;" {
		t.Fatalf("target %+v", r.Target)
	}
	kinds := map[string]int{}
	for _, it := range r.Items {
		if !it.Exact {
			t.Errorf("inexact %+v", it)
		}
		kinds[it.Kind]++
	}
	if kinds["write"] != 1 || kinds["read"] != 2 {
		t.Errorf("kinds %v in %+v", kinds, r.Items)
	}
	wantLoc(t, r.Items, "fixtures/shapes/Square.java", 20, "this.name")
	// Calls of Square.corners: through a Rect receiver too.
	r = cursor(t, s, "references", "fixtures/shapes/Square.java", "corners()", 1, 0, "corners")
	wantLoc(t, r.Items, "fixtures/shapes/ShapeUser.java", 18, "r.corners()")
	// Class references: instantiations, signatures and subclasses.
	r = cursor(t, s, "references", "fixtures/shapes/Square.java", "class Square", 1, 6, "Square")
	wantLoc(t, r.Items, "fixtures/shapes/ShapeUser.java", 5, "new Square(2.0d)")
	wantLoc(t, r.Items, "fixtures/shapes/Rect.java", 3, "extends Square")
	// Implementations of Shape.area.
	r = cursor(t, s, "implementations", "fixtures/shapes/Shape.java", "area()", 1, 0, "area")
	if len(r.Items) != 4 {
		t.Errorf("implementations %+v", r.Items)
	}
}

func TestLambdas(t *testing.T) {
	s := open(t, "indy", "indy.dex")
	rel := "fx/java/invokedynamic/InvokeDynamic.java"
	// The lambda expression: its body, printed inside capturing().
	r := cursor(t, s, "definition", rel, "x -> x + k", 1, 0, "x")
	if !strings.Contains(r.Target.Descriptor, "lambda$capturing$") {
		t.Fatalf("target %+v", r.Target)
	}
	wantLoc(t, r.Locations, rel, 30, "x -> x + k")
	// A method reference to a program method resolves through the call site.
	r = cursor(t, s, "definition", rel, "InvokeDynamic::new", 1, 15, "new")
	if r.Target.Descriptor != "Lfx/java/invokedynamic/InvokeDynamic;-><init>()V" {
		t.Fatalf("ctor ref %+v", r.Target)
	}
	// String::length is the framework's.
	r = cursor(t, s, "definition", rel, "String::length", 1, 8, "length")
	if r.Target.Outside == "" {
		t.Fatalf("expected an outside target, got %+v", r.Target)
	}
	// References of twice() include the call inside a lambda body.
	r = cursor(t, s, "references", rel, "static int twice", 1, 11, "twice")
	wantLoc(t, r.Items, rel, 50, "twice(a)")
}

func TestNameFallback(t *testing.T) {
	s := open(t, "multidex", "multidex.apk")
	rel := "fixtures/shapes/ShapeUser.java"
	// A local's type in a for-each: the method span covers it, but no instruction or
	// descriptor names it. The guess is by printed name and says so.
	r := cursor(t, s, "definition", rel, "Shape shape", 1, 0, "Shape")
	if r.Target.Exact || !strings.HasPrefix(r.Target.How, "heuristic") {
		t.Fatalf("want a heuristic target, got %+v", r.Target)
	}
	wantLoc(t, r.Locations, "fixtures/shapes/Shape.java", 3, "interface Shape")
	// The package header has no containing span at all.
	r = cursor(t, s, "definition", rel, "package", 1, 0, "Shape")
	if r.Target.Exact || !strings.HasPrefix(r.Target.How, "heuristic") {
		t.Fatalf("want a heuristic target, got %+v", r.Target)
	}
	wantLoc(t, r.Locations, "fixtures/shapes/Shape.java", 3, "interface Shape")
}

func TestInfo(t *testing.T) {
	s := open(t, "multidex", "multidex.apk")
	r := cursor(t, s, "info", "fixtures/shapes/BaseShape.java", "scaled", 1, 0, "scaled")
	joined := strings.Join(r.Lines, "\n")
	for _, want := range []string{"Lfixtures/shapes/BaseShape;->scaled(D)D", "access:      public", "called from 1 sites"} {
		if !strings.Contains(joined, want) {
			t.Errorf("info lacks %q:\n%s", want, joined)
		}
	}
}

func TestOutline(t *testing.T) {
	s := open(t, "multidex", "multidex.apk")
	f := filepath.Join(s.root, "fixtures/shapes/Square.java")
	b, _ := json.Marshal(map[string]any{"op": "outline", "file": f})
	resp := s.Handle(b)
	if !resp.OK {
		t.Fatal(resp.Error)
	}
	res := resp.Result.(map[string]any)
	if res["unit"] != "fixtures.shapes.Square" {
		t.Errorf("unit %v", res["unit"])
	}
}

// Java -> smali -> Java returns to the same expression for every expression span of a file
// whose (method, code unit) is printed once.
func TestSmaliRoundTrip(t *testing.T) {
	bin := os.Getenv("DEXRS")
	if bin == "" {
		bin = "/opt/github/dex-rs/target-user/release/dexrs"
	}
	if _, err := os.Stat(bin); err != nil {
		t.Skip("dexrs CLI not found")
	}
	s := open(t, "multidex", "multidex.apk")
	rel := "fixtures/shapes/Square.java"
	dir := filepath.Join(repoRoot(), ".scratch", "gotest", t.Name())
	os.MkdirAll(dir, 0o755)
	smaliPath := filepath.Join(dir, "Square.smali")
	out, err := exec.Command(bin, "disasm", "--class", "Lfixtures/shapes/Square;", s.x.Meta.Input).Output()
	if err != nil {
		t.Fatal(err)
	}
	os.WriteFile(smaliPath, out, 0o644)
	m, _ := srcmap.ParseFile(filepath.Join(s.root, rel+".map"))
	f := s.x.FileIndex(rel)
	tx, _ := s.text(f)
	count := map[[2]uint32]int{}
	for _, sp := range m.Spans {
		if sp.Kind == srcmap.KExpr {
			count[[2]uint32{sp.ID, sp.CU}]++
		}
	}
	checked := 0
	for _, sp := range m.Spans {
		if sp.Kind != srcmap.KExpr || count[[2]uint32{sp.ID, sp.CU}] != 1 {
			continue
		}
		l, c := tx.Pos(sp.Start)
		// innermost at the span's start must be this span for the test to be meaningful
		if i := m.Innermost(sp.Start, nil); m.Spans[i] != sp {
			continue
		}
		st := s.Handle(mustJSON(map[string]any{"op": "smali_target", "file": filepath.Join(s.root, rel), "line": l, "col": c}))
		if !st.OK {
			t.Fatal(st.Error)
		}
		tr := st.Result.(map[string]any)
		cu := int64(tr["cu"].(uint32))
		meth := tr["method"].(uint32)
		lr := s.Handle(mustJSON(map[string]any{"op": "smali_locate", "smali": smaliPath, "method": meth, "cu": cu}))
		if !lr.OK {
			t.Fatal(lr.Error)
		}
		lnum := lr.Result.(map[string]any)["lnum"].(int)
		back := call(t, s, map[string]any{"op": "from_smali", "smali": smaliPath, "line": lnum - 1})
		if len(back.Locations) != 1 || back.Locations[0].Lnum != l+1 || back.Locations[0].Col != c {
			t.Errorf("span %+v: java %d:%d -> smali %d -> %+v", sp, l+1, c, lnum, back.Locations)
		}
		checked++
	}
	if checked < 5 {
		t.Errorf("only %d spans checked", checked)
	}
}

func mustJSON(v any) []byte { b, _ := json.Marshal(v); return b }

// Coverage over every expression of every export: how many resolve to a printed
// declaration, to something outside the program, or reference nothing.
func TestCoverage(t *testing.T) {
	exports := [][2]string{{"multidex", "multidex.apk"}, {"indy", "indy.dex"}}
	for _, e := range strings.Split(os.Getenv("DEXRS_NAV_EXPORTS"), ":") {
		if a, b, ok := strings.Cut(e, "="); ok {
			exports = append(exports, [2]string{a, b})
		}
	}
	for _, ex := range exports {
		s := open(t, ex[0], ex[1])
		var inProgram, located, outside, noRef int
		for f := range s.x.Files {
			m, _ := s.srcMap(uint32(f))
			tx, _ := s.text(uint32(f))
			for _, sp := range m.Spans {
				if sp.Kind != srcmap.KExpr || s.x.Prog.SiteAt(sp.ID, sp.CU) == none {
					if sp.Kind == srcmap.KExpr {
						noRef++
					}
					continue
				}
				r, err := s.symAt(uint32(f), tx, sp.Start, "")
				if err != nil {
					t.Fatal(err)
				}
				switch {
				case r.ID != none && r.Kind != 0:
					inProgram++
					if locs, note := s.definitionLocs(r); len(locs) > 0 {
						located++
					} else {
						t.Logf("no location: %s (%s)", s.describe(r.Kind, r.ID), note)
					}
				case r.Outside != "":
					outside++
				}
			}
		}
		t.Logf("%s: reference exprs: %d to the program (%d located), %d outside; %d exprs reference nothing",
			filepath.Base(ex[0]), inProgram, located, outside, noRef)
		if located != inProgram {
			t.Errorf("%s: %d program targets without a location", ex[0], inProgram-located)
		}
	}
}
