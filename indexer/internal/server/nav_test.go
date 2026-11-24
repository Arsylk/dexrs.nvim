package server

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"dexrsnav/internal/index"
	"dexrsnav/internal/nav"
)

const dexrsUserBin = "/opt/github/dex-rs/target-user/release/dexrs"

func requireDexrs(t *testing.T) string {
	t.Helper()
	if _, err := os.Stat(dexrsUserBin); err != nil {
		t.Skip("dexrs user CLI not present at " + dexrsUserBin)
	}
	return dexrsUserBin
}

func runDexrsExport(t *testing.T, args ...string) string {
	t.Helper()
	bin := requireDexrs(t)
	out := t.TempDir()
	full := append([]string{"export", "-o", out, "--nav"}, args...)
	cmd := exec.Command(bin, full...)
	if b, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("dexrs %v failed: %v\n%s", full, err, string(b))
	}
	if _, err := os.Stat(filepath.Join(out, nav.FileName)); err != nil {
		t.Fatalf("expected %s to exist: %v", nav.FileName, err)
	}
	return out
}

func TestNavJSONLWithoutInputAndZeroApprox(t *testing.T) {
	fx := filepath.Join(repoRoot(), "tests", "fixture", "multidex.apk")
	out := runDexrsExport(t, fx)

	// Open WITHOUT passing input APK: nav.jsonl alone must give exact definition, references, and info!
	x, built, err := index.Open(out, "", false, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !built || x.Nav == nil || !x.Meta.HasNav {
		t.Fatalf("expected built nav index, got built=%v hasNav=%v", built, x.Meta.HasNav)
	}
	if x.Prog != nil {
		t.Fatalf("expected Prog==nil when input is omitted")
	}
	s := New(x)

	// Definition on Caller.java -> Callee.compute (exact via nav.jsonl)
	r := cursor(t, s, "definition", "fixtures/multidex/Caller.java", "Callee.compute", 1, len("Callee."), "compute")
	if !r.Target.Exact || !strings.Contains(r.Target.How, "nav.jsonl") {
		t.Fatalf("expected exact nav.jsonl target, got %+v", r.Target)
	}
	wantLoc(t, r.Locations, "fixtures/multidex/Callee.java", 6, "compute")

	// References on Callee.compute: exact identifier range, zero inexact/[approx]
	rr := cursor(t, s, "references", "fixtures/multidex/Callee.java", "int compute(", 1, len("int "), "compute")
	if len(rr.Items) == 0 {
		t.Fatalf("expected references to Callee.compute, got 0 (note=%q)", rr.Note)
	}
	for _, item := range rr.Items {
		if !item.Exact {
			t.Errorf("expected Exact=true from nav.jsonl, got %+v", item)
		}
	}
	wantLoc(t, rr.Items, "fixtures/multidex/Caller.java", 5, "compute")

	// Info on Callee.compute: must report exact tier ("expr") and descriptor even without APK
	ri := cursor(t, s, "info", "fixtures/multidex/Callee.java", "int compute(", 1, len("int "), "compute")
	joined := strings.Join(ri.Lines, "\n")
	if !strings.Contains(joined, "tier:        expr") {
		t.Errorf("expected exact tier: expr in info, got:\n%s", joined)
	}
	if !strings.Contains(joined, "Lfixtures/multidex/Callee;->compute") {
		t.Errorf("expected DEX descriptor from nav.jsonl in info, got:\n%s", joined)
	}

	// Reload cached gob index and verify it stays fresh and retains Nav data.
	x2, built2, err := index.Open(out, "", false, nil)
	if err != nil {
		t.Fatal(err)
	}
	if built2 || x2.Nav == nil {
		t.Fatalf("expected cached reload with Nav, got built=%v nav=%v", built2, x2.Nav != nil)
	}
}

func TestNavRenamesAndFoldsAndKotlinAndSmaliOffsets(t *testing.T) {
	bin := requireDexrs(t)

	// 1. Deobf + rename provenance in hover
	deobfDex := "/opt/github/dex-rs/fixtures/dex/deobf-overhaul.dex"
	if _, err := os.Stat(deobfDex); err == nil {
		out := runDexrsExport(t, "--rename-short", "--plugins", "string-decrypt,smart-naming", "--no-jdk-helper", deobfDex)
		x, _, err := index.Open(out, deobfDex, false, nil)
		if err != nil {
			t.Fatal(err)
		}
		s := New(x)
		if len(x.Nav.MethodRenames) == 0 {
			t.Fatalf("expected method renames in nav.jsonl")
		}
		for mid, rn := range x.Nav.MethodRenames {
			ri := call(t, s, map[string]any{"op": "info", "target": map[string]any{"kind": "method", "id": mid}})
			joined := strings.Join(ri.Lines, "\n")
			if !strings.Contains(joined, "renamed:     from "+rn.Original) {
				t.Errorf("expected rename provenance for %d (%s), got:\n%s", mid, rn.Original, joined)
			}
			break
		}
		// Check fold hover on a method that has folds in nav.jsonl
		foundFold := false
		for fi := range x.Files {
			u, err := s.navUnit(uint32(fi))
			if err != nil || u == nil || len(u.Folds) == 0 {
				continue
			}
			fe := u.Folds[0]
			ri := call(t, s, map[string]any{"op": "info", "target": map[string]any{"kind": "method", "id": fe.Method}})
			joined := strings.Join(ri.Lines, "\n")
			if strings.Contains(joined, "fold") {
				foundFold = true
				break
			}
		}
		if !foundFold {
			t.Errorf("expected at least one method info output to include string-decrypt fold details")
		}
	}

	// 2. Kotlin --target kotlin --nav export
	ktDex := "/opt/github/dex-rs/fixtures/dex/kotlin-basics.dex"
	if _, err := os.Stat(ktDex); err == nil {
		out := runDexrsExport(t, "--target", "kotlin", ktDex)
		x, _, err := index.Open(out, ktDex, false, nil)
		if err != nil {
			t.Fatal(err)
		}
		if x.Nav == nil || x.Nav.Target != "kotlin" {
			t.Fatalf("expected kotlin nav target, got %+v", x.Nav)
		}
		hasKt := false
		for _, f := range x.Files {
			if strings.HasSuffix(f, ".kt") {
				hasKt = true
				break
			}
		}
		if !hasKt {
			t.Fatalf("expected .kt files in kotlin export, got %v", x.Files)
		}
	}

	// 3. disasm --offsets exact round trip
	fx := filepath.Join(repoRoot(), "tests", "fixture", "multidex.apk")
	out := runDexrsExport(t, fx)
	x, _, err := index.Open(out, fx, false, nil)
	if err != nil {
		t.Fatal(err)
	}
	s := New(x)
	f, l, c := at(t, s, "fixtures/multidex/Caller.java", "Callee.compute", 1, len("Callee."))
	tgt := call(t, s, map[string]any{"op": "smali_target", "file": f, "line": l, "col": c, "word": "compute"})
	_ = tgt
	// Raw handle for smali_target fields
	raw := s.Handle([]byte(`{"id":1,"op":"smali_target","file":"` + f + `","line":4,"col":22,"word":"compute"}`))
	if !raw.OK {
		t.Fatalf("smali_target failed: %s", raw.Error)
	}
	tm := raw.Result.(map[string]any)
	smPath := filepath.Join(t.TempDir(), "Caller.smali")
	cmd := exec.Command(bin, "disasm", "--offsets", "--class", tm["class"].(string), fx)
	sb, err := cmd.Output()
	if err != nil {
		t.Fatalf("disasm --offsets failed: %v", err)
	}
	if !strings.Contains(string(sb), "# @0x") {
		t.Fatalf("expected # @0x tags in disasm --offsets output")
	}
	if err := os.WriteFile(smPath, sb, 0o644); err != nil {
		t.Fatal(err)
	}
	locResp := s.Handle([]byte(`{"id":2,"op":"smali_locate","method":` + jsonNum(tm["method"]) + `,"cu":` + jsonNum(tm["cu"]) + `,"smali":"` + smPath + `"}`))
	if !locResp.OK {
		t.Fatalf("smali_locate failed: %s", locResp.Error)
	}
	lm := locResp.Result.(map[string]any)
	if !lm["exact"].(bool) {
		t.Fatalf("expected exact smali_locate with --offsets, got %+v", lm)
	}
	lnum := lm["lnum"].(int)
	backResp := s.Handle([]byte(`{"id":3,"op":"from_smali","smali":"` + smPath + `","line":` + jsonNum(lnum-1) + `}`))
	if !backResp.OK {
		t.Fatalf("from_smali failed: %s", backResp.Error)
	}
}

func jsonNum(v any) string {
	switch n := v.(type) {
	case uint32:
		return itoa(int64(n))
	case int:
		return itoa(int64(n))
	case int64:
		return itoa(n)
	}
	return "0"
}

func itoa(n int64) string {
	if n == 0 {
		return "0"
	}
	neg := n < 0
	if neg {
		n = -n
	}
	var buf [24]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	if neg {
		i--
		buf[i] = '-'
	}
	return string(buf[i:])
}
