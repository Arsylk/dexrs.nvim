package dex

import (
	"archive/zip"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func repoRoot() string {
	_, file, _, _ := runtime.Caller(0)
	return filepath.Dir(filepath.Dir(filepath.Dir(filepath.Dir(file))))
}

func extractAPKToDir(t *testing.T, apkPath, dstDir string) {
	t.Helper()
	zr, err := zip.OpenReader(apkPath)
	if err != nil {
		t.Fatal(err)
	}
	defer zr.Close()
	for _, f := range zr.File {
		if f.FileInfo().IsDir() {
			continue
		}
		out := filepath.Join(dstDir, filepath.FromSlash(f.Name))
		if err := os.MkdirAll(filepath.Dir(out), 0o755); err != nil {
			t.Fatal(err)
		}
		rc, err := f.Open()
		if err != nil {
			t.Fatal(err)
		}
		w, err := os.Create(out)
		if err != nil {
			rc.Close()
			t.Fatal(err)
		}
		_, err = io.Copy(w, rc)
		rc.Close()
		w.Close()
		if err != nil {
			t.Fatal(err)
		}
	}
}

func TestUnpackedDirOpenPackAndInspect(t *testing.T) {
	apk := filepath.Join(repoRoot(), "tests", "fixture", "multidex.apk")
	unpacked := t.TempDir()
	extractAPKToDir(t, apk, unpacked)

	// Add a fake apktool.yml to verify minSdkVersion parsing
	if err := os.WriteFile(filepath.Join(unpacked, "apktool.yml"), []byte("sdkInfo:\n  minSdkVersion: '24'\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	origEntries, err := OpenArtifact(apk)
	if err != nil {
		t.Fatal(err)
	}
	dirEntries, err := OpenArtifact(unpacked)
	if err != nil {
		t.Fatal(err)
	}
	if len(dirEntries) != len(origEntries) {
		t.Fatalf("entry count mismatch: dir=%d apk=%d", len(dirEntries), len(origEntries))
	}
	for i := range origEntries {
		if dirEntries[i].Label != origEntries[i].Label {
			t.Errorf("entry %d label mismatch: dir=%q apk=%q", i, dirEntries[i].Label, origEntries[i].Label)
		}
		if dirEntries[i].File.ClassDefsSize != origEntries[i].File.ClassDefsSize {
			t.Errorf("entry %d classes mismatch", i)
		}
	}

	// InspectArtifact on unpacked dir
	info, err := InspectArtifact(unpacked)
	if err != nil {
		t.Fatal(err)
	}
	if info.Kind != "unpacked_dir" {
		t.Errorf("expected kind=unpacked_dir, got %q", info.Kind)
	}
	if info.DexCount != len(origEntries) {
		t.Errorf("expected dex_count=%d, got %d", len(origEntries), info.DexCount)
	}
	if info.MinSDK != 24 {
		t.Errorf("expected min_sdk=24 from apktool.yml, got %d", info.MinSDK)
	}
	if info.Classes == 0 || info.Methods == 0 {
		t.Errorf("expected non-zero classes/methods, got %+v", info)
	}

	// PackDir produces a valid store-mode APK with identical DEX entries
	packed := filepath.Join(t.TempDir(), "packed.apk")
	res, err := PackDir(unpacked, packed)
	if err != nil {
		t.Fatal(err)
	}
	if len(res.DexFiles) != len(origEntries) {
		t.Fatalf("packed dex count=%d want=%d", len(res.DexFiles), len(origEntries))
	}
	packedEntries, err := OpenArtifact(packed)
	if err != nil {
		t.Fatal(err)
	}
	if len(packedEntries) != len(origEntries) {
		t.Fatalf("reopened packed entries=%d want=%d", len(packedEntries), len(origEntries))
	}
}
