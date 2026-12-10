package dex

import (
	"archive/zip"
	"bytes"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// Entry is one logical DEX file of an artifact, in dex-rs's load order.
type Entry struct {
	Label string // "classes.dex", "classes.dex#1" for a container section, or the file name
	File  *File
}

// DexSummary is compact metadata for one DEX file.
type DexSummary struct {
	Label   string `json:"label"`
	Version string `json:"version"`
	Size    int    `json:"size"`
	Classes int    `json:"classes"`
	Methods int    `json:"methods"`
	Fields  int    `json:"fields"`
	Strings int    `json:"strings"`
}

// ArtifactInfo describes a DEX file, APK/ZIP archive, or unpacked APK directory.
type ArtifactInfo struct {
	Path      string       `json:"path"`
	Kind      string       `json:"kind"` // "apk", "dex", "unpacked_dir", "split_apk_dir"
	Size      int64        `json:"size"`
	DexCount  int          `json:"dex_count"`
	Classes   int          `json:"classes"`
	Methods   int          `json:"methods"`
	Fields    int          `json:"fields"`
	MinSDK    int          `json:"min_sdk,omitempty"`
	Package   string       `json:"package,omitempty"`
	BaseAPK   string       `json:"base_apk,omitempty"`
	Dexes     []DexSummary `json:"dexes"`
}

// PackResult describes an unpacked APK directory packed into a store-mode APK/ZIP.
type PackResult struct {
	Dir      string   `json:"dir"`
	Out      string   `json:"out"`
	DexFiles []string `json:"dex_files"`
	Bytes    int64    `json:"bytes"`
}

// classesNumber mirrors dexrs-container's classes_dex_number: classes.dex is 1 and
// classesN.dex is N for N >= 2 without a leading zero; any other name is not a multidex entry.
func classesNumber(base string) (uint32, bool) {
	d, ok := strings.CutPrefix(base, "classes")
	if !ok {
		return 0, false
	}
	d, ok = strings.CutSuffix(d, ".dex")
	if !ok {
		return 0, false
	}
	if d == "" {
		return 1, true
	}
	if d[0] == '0' {
		return 0, false
	}
	for _, c := range d {
		if c < '0' || c > '9' {
			return 0, false
		}
	}
	n, err := strconv.ParseUint(d, 10, 32)
	if err != nil || n < 2 {
		return 0, false
	}
	return uint32(n), true
}

// FindDirDexFiles finds classes*.dex files inside an unpacked APK directory in ART/dex-rs load order.
// Top-level classes*.dex take precedence over nested ones, mirroring dexrs-container.
func FindDirDexFiles(dir string) ([]string, error) {
	type cand struct {
		relDir string
		n      uint32
		full   string
	}
	var top, nested []cand
	err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p != dir && (strings.HasPrefix(d.Name(), ".") || strings.HasSuffix(d.Name(), ".dexrs")) {
				return filepath.SkipDir
			}
			// Keep search shallow enough to stay fast on large trees (max depth 3).
			if rel, rerr := filepath.Rel(dir, p); rerr == nil && strings.Count(filepath.ToSlash(rel), "/") >= 2 {
				return filepath.SkipDir
			}
			return nil
		}
		n, ok := classesNumber(d.Name())
		if !ok {
			return nil
		}
		rel, rerr := filepath.Rel(dir, p)
		if rerr != nil {
			return nil
		}
		rel = filepath.ToSlash(rel)
		rdir := ""
		if i := strings.LastIndexByte(rel, '/'); i >= 0 {
			rdir = rel[:i+1]
		}
		c := cand{relDir: rdir, n: n, full: p}
		if rdir == "" {
			top = append(top, c)
		} else {
			nested = append(nested, c)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	cands := top
	if len(top) == 0 {
		cands = nested
	}
	sort.SliceStable(cands, func(i, j int) bool {
		if cands[i].relDir != cands[j].relDir {
			return cands[i].relDir < cands[j].relDir
		}
		return cands[i].n < cands[j].n
	})
	out := make([]string, len(cands))
	for i, c := range cands {
		out[i] = c.full
	}
	return out, nil
}

// PackDir packs an unpacked APK directory's classes*.dex (and AndroidManifest.xml if present)
// into a store-mode (uncompressed) APK/ZIP archive at outPath in exact ART/dex-rs load order.
func PackDir(dir, outPath string) (PackResult, error) {
	dexFiles, err := FindDirDexFiles(dir)
	if err != nil {
		return PackResult{}, err
	}
	if len(dexFiles) == 0 {
		return PackResult{}, fmt.Errorf("%s: no classes*.dex files found", dir)
	}
	if err := os.MkdirAll(filepath.Dir(outPath), 0o755); err != nil {
		return PackResult{}, err
	}
	tmp := outPath + ".tmp"
	f, err := os.Create(tmp)
	if err != nil {
		return PackResult{}, err
	}
	zw := zip.NewWriter(f)
	addFile := func(src, name string) error {
		st, err := os.Stat(src)
		if err != nil {
			return err
		}
		hdr, err := zip.FileInfoHeader(st)
		if err != nil {
			return err
		}
		hdr.Name = name
		hdr.Method = zip.Store // zero-compression copy: fast and mmap-friendly for dexrs
		w, err := zw.CreateHeader(hdr)
		if err != nil {
			return err
		}
		in, err := os.Open(src)
		if err != nil {
			return err
		}
		defer in.Close()
		_, err = io.Copy(w, in)
		return err
	}
	var names []string
	for i, p := range dexFiles {
		name := "classes.dex"
		if i > 0 {
			name = fmt.Sprintf("classes%d.dex", i+1)
		}
		if err := addFile(p, name); err != nil {
			zw.Close()
			f.Close()
			os.Remove(tmp)
			return PackResult{}, err
		}
		names = append(names, name)
	}
	// Include AndroidManifest.xml and resources.arsc if present at root so aapt2/tools can read them.
	for _, extra := range []string{"AndroidManifest.xml", "resources.arsc"} {
		ep := filepath.Join(dir, extra)
		if st, err := os.Stat(ep); err == nil && st.Mode().IsRegular() {
			_ = addFile(ep, extra)
		}
	}
	if err := zw.Close(); err != nil {
		f.Close()
		os.Remove(tmp)
		return PackResult{}, err
	}
	if err := f.Close(); err != nil {
		os.Remove(tmp)
		return PackResult{}, err
	}
	if err := os.Rename(tmp, outPath); err != nil {
		os.Remove(tmp)
		return PackResult{}, err
	}
	st, _ := os.Stat(outPath)
	var sz int64
	if st != nil {
		sz = st.Size()
	}
	return PackResult{Dir: dir, Out: outPath, DexFiles: names, Bytes: sz}, nil
}

// InspectArtifact reads fast summary metadata from a DEX file, APK/ZIP, or unpacked APK directory.
func InspectArtifact(path string) (ArtifactInfo, error) {
	info := ArtifactInfo{Path: path}
	st, err := os.Stat(path)
	if err != nil {
		return info, err
	}
	if st.IsDir() {
		dexFiles, derr := FindDirDexFiles(path)
		if derr == nil && len(dexFiles) > 0 {
			info.Kind = "unpacked_dir"
			for _, p := range dexFiles {
				if fst, err := os.Stat(p); err == nil {
					info.Size += fst.Size()
				}
			}
			info.MinSDK = readApktoolMinSDK(path)
		} else if base := filepath.Join(path, "base.apk"); fileExists(base) {
			info.Kind = "split_apk_dir"
			info.BaseAPK = base
			if fst, err := os.Stat(base); err == nil {
				info.Size = fst.Size()
			}
			path = base
		} else {
			return info, fmt.Errorf("%s: directory contains no classes*.dex or base.apk", path)
		}
	} else {
		info.Size = st.Size()
		if strings.HasSuffix(strings.ToLower(path), ".dex") {
			info.Kind = "dex"
		} else {
			info.Kind = "apk"
		}
	}
	entries, err := OpenArtifact(path)
	if err != nil {
		return info, err
	}
	info.DexCount = len(entries)
	for _, e := range entries {
		f := e.File
		ver := fmt.Sprintf("%03d", f.Version)
		sz := int(f.FileSize)
		if sz == 0 {
			sz = len(f.B)
		}
		ds := DexSummary{
			Label:   e.Label,
			Version: ver,
			Size:    sz,
			Classes: int(f.ClassDefsSize),
			Methods: int(f.MethodIDsSize),
			Fields:  int(f.FieldIDsSize),
			Strings: int(f.StringIDsSize),
		}
		info.Classes += ds.Classes
		info.Methods += ds.Methods
		info.Fields += ds.Fields
		info.Dexes = append(info.Dexes, ds)
	}
	return info, nil
}

func fileExists(p string) bool {
	st, err := os.Stat(p)
	return err == nil && st.Mode().IsRegular()
}

func readApktoolMinSDK(dir string) int {
	b, err := os.ReadFile(filepath.Join(dir, "apktool.yml"))
	if err != nil {
		return 0
	}
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if rest, ok := strings.CutPrefix(line, "minSdkVersion:"); ok {
			rest = strings.Trim(strings.TrimSpace(rest), "'\"")
			if n, err := strconv.Atoi(rest); err == nil && n > 0 {
				return n
			}
		}
	}
	return 0
}

// OpenArtifact opens a DEX file, a version 041 container, an APK/ZIP, or an unpacked APK
// directory and returns its logical DEX files in the order dex-rs loads them
// (dexrs-container `Artifact::dex_entries`).
func OpenArtifact(path string) ([]Entry, error) {
	if st, err := os.Stat(path); err == nil && st.IsDir() {
		dexFiles, err := FindDirDexFiles(path)
		if err != nil {
			return nil, err
		}
		if len(dexFiles) == 0 {
			if base := filepath.Join(path, "base.apk"); fileExists(base) {
				return OpenArtifact(base)
			}
			return nil, fmt.Errorf("%s: directory contains no classes*.dex or base.apk", path)
		}
		var out []Entry
		for _, p := range dexFiles {
			b, err := os.ReadFile(p)
			if err != nil {
				return nil, fmt.Errorf("%s: %w", p, err)
			}
			rel, err := filepath.Rel(path, p)
			if err != nil {
				rel = baseName(p)
			}
			es, err := split(filepath.ToSlash(rel), b)
			if err != nil {
				return nil, err
			}
			out = append(out, es...)
		}
		return out, nil
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if _, ok := version(b, 0); ok {
		return split(baseName(path), b)
	}
	zr, err := zip.NewReader(bytes.NewReader(b), int64(len(b)))
	if err != nil {
		return nil, fmt.Errorf("%s: not a DEX file or archive: %w", path, err)
	}
	type cand struct {
		dir string
		n   uint32
		f   *zip.File
	}
	var top, nested []cand
	for _, f := range zr.File {
		if strings.HasSuffix(f.Name, "/") {
			continue
		}
		dir, base := "", f.Name
		if i := strings.LastIndexByte(f.Name, '/'); i >= 0 {
			dir, base = f.Name[:i+1], f.Name[i+1:]
		}
		n, ok := classesNumber(base)
		if !ok {
			continue
		}
		c := cand{dir, n, f}
		if dir == "" {
			top = append(top, c)
		} else {
			nested = append(nested, c)
		}
	}
	cands := top
	if len(top) == 0 {
		cands = nested
	}
	sort.SliceStable(cands, func(i, j int) bool {
		if cands[i].dir != cands[j].dir {
			return cands[i].dir < cands[j].dir
		}
		return cands[i].n < cands[j].n
	})
	var out []Entry
	for _, c := range cands {
		rc, err := c.f.Open()
		if err != nil {
			return nil, fmt.Errorf("%s: %w", c.f.Name, err)
		}
		data, err := io.ReadAll(rc)
		rc.Close()
		if err != nil {
			return nil, fmt.Errorf("%s: %w", c.f.Name, err)
		}
		es, err := split(c.f.Name, data)
		if err != nil {
			return nil, err
		}
		out = append(out, es...)
	}
	return out, nil
}

func baseName(p string) string {
	if i := strings.LastIndexByte(p, '/'); i >= 0 {
		return p[i+1:]
	}
	return p
}

func split(name string, b []byte) ([]Entry, error) {
	secs, err := ContainerSections(b)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}
	var out []Entry
	for i, at := range secs {
		f, err := Open(b, at)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", name, err)
		}
		label := name
		if len(secs) > 1 {
			label = fmt.Sprintf("%s#%d", name, i)
		}
		out = append(out, Entry{Label: label, File: f})
	}
	return out, nil
}
