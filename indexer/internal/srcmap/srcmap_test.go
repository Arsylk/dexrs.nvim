package srcmap

import (
	"strings"
	"testing"
)

func TestUTF16Positions(t *testing.T) {
	// "é" is one UTF-16 unit (two bytes), "𝄞" two units (four bytes).
	src := "ab\né𝄞x\nlast"
	tx := NewText(src)
	cases := []struct {
		off       uint32
		line, col int
	}{
		{0, 0, 0}, {2, 0, 2}, {3, 1, 0}, {4, 1, 2}, {6, 1, 6}, {7, 1, 7}, {8, 2, 0}, {12, 2, 4},
	}
	for _, c := range cases {
		l, col := tx.Pos(c.off)
		if l != c.line || col != c.col {
			t.Errorf("Pos(%d) = %d:%d, want %d:%d", c.off, l, col, c.line, c.col)
		}
		if c.off != 12 {
			if back := tx.Offset(c.line, c.col); back != c.off {
				t.Errorf("Offset(%d,%d) = %d, want %d", c.line, c.col, back, c.off)
			}
		}
	}
	if s := tx.Slice(4, 7); s != "𝄞x" {
		t.Errorf("Slice = %q", s)
	}
}

func TestParse(t *testing.T) {
	m, err := Parse(strings.NewReader("dexrs-java-map 1\nclass 0 100 1\nmethod 10 90 7\nexpr 20 25 7 4\nclass 90 92 1\nsynthesised class 90 92 1\nabsorbed method 9 method 7\n"))
	if err != nil {
		t.Fatal(err)
	}
	if len(m.Spans) != 4 || !m.Spans[3].Synth || m.Spans[0].Synth || len(m.Absorbed) != 1 {
		t.Fatalf("%+v", m)
	}
	if i := m.Innermost(21, nil); m.Spans[i].Kind != KExpr || m.Spans[i].CU != 4 {
		t.Errorf("innermost %d", i)
	}
	if _, err := Parse(strings.NewReader("nope\n")); err == nil {
		t.Error("bad header accepted")
	}
	if _, err := Parse(strings.NewReader("dexrs-kotlin-map 1\nfield 1 2 3\n")); err != nil {
		t.Errorf("kotlin header: %v", err)
	}
}

func TestDeclName(t *testing.T) {
	cases := []struct {
		kind   uint8
		text   string
		kotlin bool
		want   string
	}{
		{KClass, "public final class Foo<T extends Bar> extends Baz {", false, "Foo"},
		{KClass, "@Deprecated(since = \"1\")\npublic @interface Ann {", false, "Ann"},
		{KClass, "enum Color implements Shade {", false, "Color"},
		{KMethod, "@Override\npublic <T> java.util.List<T> get(int i) {", false, "get"},
		{KMethod, "static {\n x = 1;\n}", false, "<clinit>"},
		{KMethod, "public Foo(@Ann(x = \"(\") int a) {", false, "Foo"},
		{KField, "public static final Map<String, Integer> CACHE = new HashMap();", false, "CACHE"},
		{KField, "RED(1, \"r\")", false, "RED"},
		{KField, "GREEN,", false, "GREEN"},
		{KField, "int[] data;", false, "data"},
		{KField, "private val count: Int = 0", true, "count"},
		{KClass, "data class Point(val x: Int)", true, "Point"},
		{KMethod, "fun <T> List<T>.second(): T", true, "second"},
	}
	for _, c := range cases {
		if got := DeclName(c.kind, c.text, c.kotlin); got != c.want {
			t.Errorf("DeclName(%q) = %q, want %q", c.text, got, c.want)
		}
	}
}

func TestCommentBefore(t *testing.T) {
	src := "x;\n\n    /*\n     * dex-rs deobf: 1 folds\n     */\n    public void m() {}"
	b := strings.Index(src, "public")
	if c := CommentBefore(src, b); !strings.Contains(c, "dex-rs deobf") {
		t.Errorf("block comment %q", c)
	}
	src = "x;\n    // a\n    // b\n    int f;"
	if c := CommentBefore(src, strings.Index(src, "int")); c != "// a\n// b" {
		t.Errorf("line comments %q", c)
	}
	if c := CommentBefore("x;\n    int f;", 7); c != "" {
		t.Errorf("no comment: %q", c)
	}
}
