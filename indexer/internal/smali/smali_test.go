package smali

import "testing"

func TestParseOffsets(t *testing.T) {
	src := `.class public Ldemo/Foo;
.super Ljava/lang/Object;

.method public static bar(D)I
    .registers 4

    const-string v0, "not a # @0x999 comment"    # @0x0

    const-wide/high16 v1, 0x3ff0000000000000L    # @0x2; 1.0

    packed-switch v0, :pswitch_data_0    # @0x4
    return v0    # @0x7

    :pswitch_data_0
    .packed-switch 0x0    # @0x10
        :pswitch_0
    .end packed-switch
.end method
`
	f := Parse(src)
	m := f.Find("bar", "(D)I")
	if m == nil {
		t.Fatal("method bar not found")
	}
	if !m.HasOffsets {
		t.Fatalf("expected HasOffsets=true, got offsets=%v", m.Offsets)
	}
	wantOffs := []int64{0x0, 0x2, 0x4, 0x7, 0x10}
	if len(m.Offsets) != len(wantOffs) {
		t.Fatalf("got %d offsets (%v), want %d", len(m.Offsets), m.Offsets, len(wantOffs))
	}
	for i, w := range wantOffs {
		if m.Offsets[i] != w {
			t.Errorf("offset[%d] = 0x%x, want 0x%x", i, m.Offsets[i], w)
		}
		line, ok := m.LineOfOffset(w)
		if !ok || line != m.Items[i] {
			t.Errorf("LineOfOffset(0x%x) = (%d, %v), want (%d, true)", w, line, ok, m.Items[i])
		}
		got, ok := m.OffsetAt(line)
		if !ok || got != w {
			t.Errorf("OffsetAt(%d) = (0x%x, %v), want (0x%x, true)", line, got, ok, w)
		}
	}
}

func TestParseWithoutOffsets(t *testing.T) {
	src := `.class public Ldemo/Plain;
.method public f()V
    .registers 1
    return-void
.end method
`
	f := Parse(src)
	m := f.Find("f", "()V")
	if m == nil {
		t.Fatal("method f not found")
	}
	if m.HasOffsets {
		t.Fatalf("expected HasOffsets=false")
	}
	if _, ok := m.LineOfOffset(0); ok {
		t.Fatalf("expected LineOfOffset false when offsets absent")
	}
}
