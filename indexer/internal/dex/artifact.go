package dex

import (
	"archive/zip"
	"bytes"
	"fmt"
	"io"
	"os"
	"sort"
	"strconv"
	"strings"
)

// Entry is one logical DEX file of an artifact, in dex-rs's load order.
type Entry struct {
	Label string // "classes.dex", "classes.dex#1" for a container section, or the file name
	File  *File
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

// OpenArtifact opens a DEX file, a version 041 container or an APK/ZIP and returns its
// logical DEX files in the order dex-rs loads them (dexrs-container `Artifact::dex_entries`).
func OpenArtifact(path string) ([]Entry, error) {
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
