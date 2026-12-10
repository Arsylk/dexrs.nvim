// Package index builds, stores and loads the navigation index of one dex-rs export.
//
// The index lives in `<export>/.dexrs-nvim/`: index.gob (declarations, absorptions, the
// file of each method's expressions, and the program tables when the input is known),
// meta.json (what it was built from) and classes.tsv / methods.tsv / fields.tsv for the
// pickers. It is stale when report.json's size, mtime or SHA-256, the input artifact's size
// or mtime, or the index version changes.
package index

import (
	"bufio"
	"crypto/sha256"
	"encoding/gob"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"dexrsnav/internal/dex"
	"dexrsnav/internal/nav"
	"dexrsnav/internal/program"
	"dexrsnav/internal/srcmap"
)

// Version is bumped whenever the index layout or its meaning changes.
const Version = 4

// Dir is the cache directory inside an export.
const Dir = ".dexrs-nvim"

// None marks an absent id.
const None = program.None

// Meta says what an index was built from.
type Meta struct {
	Version     int    `json:"version"`
	Input       string `json:"input"`
	InputSize   int64  `json:"input_size"`
	InputMtime  int64  `json:"input_mtime"`
	ReportSize  int64  `json:"report_size"`
	ReportMtime int64  `json:"report_mtime"`
	ReportSHA   string `json:"report_sha256"`
	HasNav      bool   `json:"has_nav"`
	NavSize     int64  `json:"nav_size,omitempty"`
	NavMtime    int64  `json:"nav_mtime,omitempty"`
	NavSHA      string `json:"nav_sha256,omitempty"`
	InputSHA    string `json:"input_sha256,omitempty"`
	Target      string `json:"target,omitempty"`
	BuiltAt     string `json:"built_at"`
	BuildMillis int64  `json:"build_ms"`
	Files       int    `json:"files"`
	Decls       int    `json:"decls"`
	Sites       int    `json:"sites"`
	Refs        int    `json:"refs,omitempty"`
	Classes     int    `json:"classes"`
	Methods     int    `json:"methods"`
	Fields      int    `json:"fields"`
	Unresolved  int    `json:"map_ids_outside_program"`
}

// Index is the loaded index.
type Index struct {
	Meta Meta
	Root string

	Files []string // source files relative to the root, sorted

	// Declarations: one entry per class/field/method span of every map.
	DeclKind    []uint8
	DeclSynth   []bool
	DeclID      []uint32
	DeclFile    []uint32
	DeclStart   []uint32 // UTF-16
	DeclEnd     []uint32
	DeclLine    []uint32 // 0-based
	DeclCol     []uint32 // 0-based byte column
	DeclEndLine []uint32
	DeclEndCol  []uint32
	DeclName    []string // printed simple name
	DeclOuter   []uint32 // the enclosing class declaration, or None
	DeclHead    []string // the declaration head as printed, for methods

	// Absorptions over all maps.
	AbsHidden, AbsBy []srcmap.Member

	// ExprMethod (sorted) -> ExprFile: the file holding a method's expression spans.
	ExprMethod, ExprFile []uint32

	Prog *program.Program
	Nav  *nav.Data

	// derived at load
	declsOf map[srcmap.Member][]uint32
	absBy   map[srcmap.Member]srcmap.Member
	byName  map[string][]uint32

	codeOnce sync.Once
	entries  []dex.Entry
	codeErr  error
}

// Paths of the cache files.
func Paths(root string) (dir, gobPath, metaPath string) {
	dir = filepath.Join(root, Dir)
	return dir, filepath.Join(dir, "index.gob"), filepath.Join(dir, "meta.json")
}

// InputFile is where the export's input artifact path is recorded.
func InputFile(root string) string { return filepath.Join(root, Dir, "input") }

// WriteInput records the input artifact of an export.
func WriteInput(root, input string) error {
	if err := os.MkdirAll(filepath.Join(root, Dir), 0o755); err != nil {
		return err
	}
	return os.WriteFile(InputFile(root), []byte(input+"\n"), 0o644)
}

// ReadInput returns the recorded input artifact of an export, or "".
func ReadInput(root string) string {
	b, err := os.ReadFile(InputFile(root))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(strings.SplitN(string(b), "\n", 2)[0])
}

func fileStamp(p string) (int64, int64) {
	st, err := os.Stat(p)
	if err != nil {
		return -1, -1
	}
	if st.IsDir() {
		dexFiles, err := dex.FindDirDexFiles(p)
		if err == nil && len(dexFiles) > 0 {
			var total int64
			var maxMtime int64
			for _, df := range dexFiles {
				if dst, derr := os.Stat(df); derr == nil {
					total += dst.Size()
					if mt := dst.ModTime().UnixNano(); mt > maxMtime {
						maxMtime = mt
					}
				}
			}
			return total, maxMtime
		}
		if base := filepath.Join(p, "base.apk"); true {
			if bst, berr := os.Stat(base); berr == nil {
				return bst.Size(), bst.ModTime().UnixNano()
			}
		}
	}
	return st.Size(), st.ModTime().UnixNano()
}

// AutoDiscoverInput looks for an obvious associated APK/DEX or unpacked APK directory
// when .dexrs-nvim/input has not been recorded yet.
func AutoDiscoverInput(root string) string {
	// 1. Packed artifact created from an unpacked APK directory.
	packed := filepath.Join(root, Dir, "source.apk")
	if st, err := os.Stat(packed); err == nil && st.Mode().IsRegular() {
		return packed
	}
	// 2. Sibling artifact when export dir is named <artifact>.dexrs.
	cleanRoot := filepath.Clean(root)
	if strings.HasSuffix(cleanRoot, ".dexrs") {
		cand := strings.TrimSuffix(cleanRoot, ".dexrs")
		if st, err := os.Stat(cand); err == nil {
			if st.Mode().IsRegular() {
				return cand
			}
			if st.IsDir() {
				if dfs, err := dex.FindDirDexFiles(cand); err == nil && len(dfs) > 0 {
					return cand
				}
				if base := filepath.Join(cand, "base.apk"); func() bool {
					bst, berr := os.Stat(base)
					return berr == nil && bst.Mode().IsRegular()
				}() {
					return base
				}
			}
		}
	}
	// 3. Export placed directly inside an unpacked APK dir (e.g., <unpacked>/.dexrs or <unpacked>/dexrs).
	base := filepath.Base(cleanRoot)
	if base == ".dexrs" || base == "dexrs" || base == ".dexrs-out" {
		parent := filepath.Dir(cleanRoot)
		if dfs, err := dex.FindDirDexFiles(parent); err == nil && len(dfs) > 0 {
			return parent
		}
		if baseApk := filepath.Join(parent, "base.apk"); func() bool {
			bst, berr := os.Stat(baseApk)
			return berr == nil && bst.Mode().IsRegular()
		}() {
			return baseApk
		}
	}
	return ""
}

func sha(p string) string {
	f, err := os.Open(p)
	if err != nil {
		return ""
	}
	defer f.Close()
	h := sha256.New()
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return ""
	}
	io.Copy(h, f)
	return hex.EncodeToString(h.Sum(nil))
}

// Current computes the Meta stamp the index of root should carry.
func Current(root, input string) Meta {
	m := Meta{Version: Version, Input: input}
	rp := filepath.Join(root, "report.json")
	m.ReportSize, m.ReportMtime = fileStamp(rp)
	m.ReportSHA = sha(rp)
	np := filepath.Join(root, nav.FileName)
	if sz, mt := fileStamp(np); sz >= 0 {
		m.HasNav = true
		m.NavSize, m.NavMtime = sz, mt
		// Avoid hashing multi-hundred-MB nav.jsonl on every open unless small; size+mtime+report_sha already detect changes.
		if sz <= 64<<20 {
			m.NavSHA = sha(np)
		}
	}
	if input != "" {
		m.InputSize, m.InputMtime = fileStamp(input)
	}
	return m
}

// Fresh reports whether the stored meta matches the current stamp.
func Fresh(stored, cur Meta) bool {
	return stored.Version == cur.Version && stored.Input == cur.Input &&
		stored.InputSize == cur.InputSize && stored.InputMtime == cur.InputMtime &&
		stored.ReportSize == cur.ReportSize && stored.ReportMtime == cur.ReportMtime && stored.ReportSHA == cur.ReportSHA &&
		stored.HasNav == cur.HasNav && stored.NavSize == cur.NavSize && stored.NavMtime == cur.NavMtime && stored.NavSHA == cur.NavSHA
}

// ReadMeta reads the stored meta.json of root.
func ReadMeta(root string) (Meta, error) {
	_, _, mp := Paths(root)
	var m Meta
	b, err := os.ReadFile(mp)
	if err != nil {
		return m, err
	}
	err = json.Unmarshal(b, &m)
	return m, err
}

// Progress receives build progress: a phase name and done/total counts.
type Progress func(phase string, done, total int)

type fileResult struct {
	err    error
	decls  []decl
	abs    []srcmap.Absorbed
	exprMs []uint32
}

type decl struct {
	kind                       uint8
	synth                      bool
	id                         uint32
	start, end                 uint32
	line, col, endLine, endCol uint32
	name, head                 string
	outer                      int // index within the file's decls, or -1
}

// FindSources lists the source files of an export (those with a map beside them).
func FindSources(root string) ([]string, error) {
	var files []string
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if d.Name() == Dir || (strings.HasPrefix(d.Name(), ".") && p != root) {
				return filepath.SkipDir
			}
			return nil
		}
		n := d.Name()
		if strings.HasSuffix(n, ".java.map") || strings.HasSuffix(n, ".kt.map") {
			rel, _ := filepath.Rel(root, strings.TrimSuffix(p, ".map"))
			files = append(files, filepath.ToSlash(rel))
		}
		return nil
	})
	sort.Strings(files)
	return files, err
}

func scanFile(root, rel string) fileResult {
	var r fileResult
	m, err := srcmap.ParseFile(filepath.Join(root, rel+".map"))
	if err != nil {
		r.err = fmt.Errorf("%s.map: %w", rel, err)
		return r
	}
	src, err := os.ReadFile(filepath.Join(root, rel))
	if err != nil {
		r.err = err
		return r
	}
	t := srcmap.NewText(string(src))
	kotlin := strings.HasSuffix(rel, ".kt")
	r.abs = m.Absorbed
	var stack []int // open class decls (indices into r.decls)
	var lastExpr uint32 = None
	for _, s := range m.Spans {
		if s.Kind == srcmap.KExpr {
			if s.ID != lastExpr {
				r.exprMs = append(r.exprMs, s.ID)
				lastExpr = s.ID
			}
			continue
		}
		for len(stack) > 0 && r.decls[stack[len(stack)-1]].end <= s.Start {
			stack = stack[:len(stack)-1]
		}
		l, c := t.Pos(s.Start)
		el, ec := t.Pos(s.End)
		text := t.Slice(s.Start, s.End)
		d := decl{kind: s.Kind, synth: s.Synth, id: s.ID, start: s.Start, end: s.End,
			line: uint32(l), col: uint32(c), endLine: uint32(el), endCol: uint32(ec), outer: -1}
		if len(stack) > 0 {
			d.outer = stack[len(stack)-1]
		}
		switch {
		case s.Synth && s.Kind == srcmap.KClass:
			// the constructor dex-rs synthesised (DECOMPILE §9): its span carries the class id
			d.name = DeclNameOfOuter(r.decls, d.outer)
			d.head = srcmap.Head(text)
		default:
			d.name = srcmap.DeclName(s.Kind, text, kotlin)
			if s.Kind != srcmap.KClass {
				d.head = srcmap.Head(text)
			}
		}
		r.decls = append(r.decls, d)
		if s.Kind == srcmap.KClass && !s.Synth {
			stack = append(stack, len(r.decls)-1)
		}
	}
	return r
}

// DeclNameOfOuter returns the name of decl i or "".
func DeclNameOfOuter(ds []decl, i int) string {
	if i < 0 {
		return ""
	}
	return ds[i].name
}

// Build builds the index of the export at root. input may be "" (map-only index).
func Build(root, input string, progress Progress) (*Index, error) {
	t0 := time.Now()
	if progress == nil {
		progress = func(string, int, int) {}
	}
	if _, err := os.Stat(filepath.Join(root, "report.json")); err != nil {
		return nil, fmt.Errorf("%s is not a dex-rs export (no report.json)", root)
	}
	files, err := FindSources(root)
	if err != nil {
		return nil, err
	}
	idx := &Index{Root: root, Files: files}

	// The program and nav.jsonl, in parallel with the maps.
	var prog *program.Program
	var progErr error
	var wgProg sync.WaitGroup
	if input != "" {
		wgProg.Add(1)
		go func() {
			defer wgProg.Done()
			prog, progErr = program.Load(input)
		}()
	}

	var navData *nav.Data
	var navErr error
	var wgNav sync.WaitGroup
	navPath := filepath.Join(root, nav.FileName)
	if _, err := os.Stat(navPath); err == nil {
		fileMap := make(map[string]uint32, len(files))
		for i, rel := range files {
			fileMap[rel] = uint32(i)
		}
		wgNav.Add(1)
		go func() {
			defer wgNav.Done()
			navData, navErr = nav.Load(navPath, len(files), fileMap, func(done, total int) {
				progress("nav", done, total)
			})
		}()
	}

	results := make([]fileResult, len(files))
	jobs := make(chan int)
	var wg sync.WaitGroup
	var mu sync.Mutex
	done := 0
	workers := min(runtime.NumCPU(), 4)
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range jobs {
				results[i] = scanFile(root, files[i])
				mu.Lock()
				done++
				if done%500 == 0 || done == len(files) {
					progress("maps", done, len(files))
				}
				mu.Unlock()
			}
		}()
	}
	for i := range files {
		jobs <- i
	}
	close(jobs)
	wg.Wait()
	progress("program", 0, 1)
	wgProg.Wait()
	if progErr != nil {
		return nil, fmt.Errorf("input %s: %w", input, progErr)
	}
	wgNav.Wait()
	if navErr != nil {
		return nil, fmt.Errorf("%s: %w", nav.FileName, navErr)
	}
	idx.Prog = prog
	idx.Nav = navData

	type em struct{ m, f uint32 }
	var exprs []em
	for fi, r := range results {
		if r.err != nil {
			return nil, r.err
		}
		base := uint32(len(idx.DeclKind))
		for _, d := range r.decls {
			idx.DeclKind = append(idx.DeclKind, d.kind)
			idx.DeclSynth = append(idx.DeclSynth, d.synth)
			idx.DeclID = append(idx.DeclID, d.id)
			idx.DeclFile = append(idx.DeclFile, uint32(fi))
			idx.DeclStart = append(idx.DeclStart, d.start)
			idx.DeclEnd = append(idx.DeclEnd, d.end)
			idx.DeclLine = append(idx.DeclLine, d.line)
			idx.DeclCol = append(idx.DeclCol, d.col)
			idx.DeclEndLine = append(idx.DeclEndLine, d.endLine)
			idx.DeclEndCol = append(idx.DeclEndCol, d.endCol)
			idx.DeclName = append(idx.DeclName, d.name)
			idx.DeclHead = append(idx.DeclHead, d.head)
			if d.outer >= 0 {
				idx.DeclOuter = append(idx.DeclOuter, base+uint32(d.outer))
			} else {
				idx.DeclOuter = append(idx.DeclOuter, None)
			}
		}
		for _, a := range r.abs {
			idx.AbsHidden = append(idx.AbsHidden, a.Hidden)
			idx.AbsBy = append(idx.AbsBy, a.By)
		}
		for _, m := range r.exprMs {
			exprs = append(exprs, em{m, uint32(fi)})
		}
	}
	sort.SliceStable(exprs, func(i, j int) bool { return exprs[i].m < exprs[j].m })
	for i, e := range exprs {
		if i > 0 && exprs[i-1].m == e.m {
			continue // the first file (in path order) holding the method's expressions
		}
		idx.ExprMethod = append(idx.ExprMethod, e.m)
		idx.ExprFile = append(idx.ExprFile, e.f)
	}
	idx.derive()

	idx.Meta = Current(root, input)
	idx.Meta.BuiltAt = time.Now().UTC().Format(time.RFC3339)
	idx.Meta.Files = len(files)
	idx.Meta.Decls = len(idx.DeclKind)
	if navData != nil {
		idx.Meta.InputSHA = navData.InputSHA
		idx.Meta.Target = navData.Target
		idx.Meta.Refs = len(navData.RefFile)
		if idx.Meta.Classes == 0 {
			idx.Meta.Classes = len(navData.ClassIDs)
		}
		if idx.Meta.Methods == 0 {
			idx.Meta.Methods = len(navData.MethodIDs)
		}
		if idx.Meta.Fields == 0 {
			idx.Meta.Fields = len(navData.FieldIDs)
		}
	}
	if prog != nil {
		idx.Meta.Sites = len(prog.SiteCU)
		idx.Meta.Classes = len(prog.ClassType)
		idx.Meta.Methods = len(prog.MethodClass)
		idx.Meta.Fields = len(prog.FieldClass)
		for i, k := range idx.DeclKind {
			if !idx.idInProgram(k, idx.DeclID[i]) {
				idx.Meta.Unresolved++
			}
		}
	}
	progress("write", 0, 1)
	if err := idx.save(); err != nil {
		return nil, err
	}
	idx.Meta.BuildMillis = time.Since(t0).Milliseconds()
	if err := idx.writeMeta(); err != nil {
		return nil, err
	}
	progress("done", 1, 1)
	return idx, nil
}

func (x *Index) idInProgram(k uint8, id uint32) bool {
	p := x.Prog
	switch k {
	case srcmap.KClass:
		return id < uint32(len(p.ClassType))
	case srcmap.KMethod:
		return id < uint32(len(p.MethodClass)) && p.MethodDecl[id] != None
	case srcmap.KField:
		return id < uint32(len(p.FieldClass)) && p.FieldDecl[id] != None
	}
	return true
}

func (x *Index) derive() {
	x.declsOf = make(map[srcmap.Member][]uint32, len(x.DeclKind))
	x.byName = make(map[string][]uint32)
	for i, k := range x.DeclKind {
		key := srcmap.Member{Kind: k, ID: x.DeclID[i]}
		if x.DeclSynth[i] {
			continue // a synthesised constructor is not the class's declaration
		}
		x.declsOf[key] = append(x.declsOf[key], uint32(i))
		if n := x.DeclName[i]; n != "" {
			x.byName[n] = append(x.byName[n], uint32(i))
		}
	}
	x.absBy = make(map[srcmap.Member]srcmap.Member, len(x.AbsHidden))
	for i, h := range x.AbsHidden {
		if _, ok := x.absBy[h]; !ok {
			x.absBy[h] = x.AbsBy[i]
		}
	}
	if x.Nav != nil {
		x.Nav.Derive()
	}
}

func (x *Index) save() error {
	dir, gp, _ := Paths(x.Root)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp := gp + ".tmp"
	f, err := os.Create(tmp)
	if err != nil {
		return err
	}
	w := bufio.NewWriterSize(f, 1<<20)
	if err := gob.NewEncoder(w).Encode(x); err != nil {
		f.Close()
		return err
	}
	if err := w.Flush(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := x.writeLists(dir); err != nil {
		return err
	}
	return os.Rename(tmp, gp)
}

func (x *Index) writeMeta() error {
	_, _, mp := Paths(x.Root)
	b, _ := json.MarshalIndent(x.Meta, "", "  ")
	return os.WriteFile(mp, append(b, '\n'), 0o644)
}

// Load reads the stored index of root.
func Load(root string) (*Index, error) {
	_, gp, _ := Paths(root)
	f, err := os.Open(gp)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	x := &Index{}
	if err := gob.NewDecoder(bufio.NewReaderSize(f, 1<<20)).Decode(x); err != nil {
		return nil, fmt.Errorf("%s: %w", gp, err)
	}
	if x.Meta.Version != Version {
		return nil, errors.New("index version differs")
	}
	if m, err := ReadMeta(root); err == nil {
		x.Meta.BuildMillis = m.BuildMillis
	}
	x.Root = root
	x.derive()
	return x, nil
}

// Open loads the index of root, rebuilding it when stale or missing. input "" means the
// recorded input (.dexrs-nvim/input), when there is one.
func Open(root, input string, force bool, progress Progress) (*Index, bool, error) {
	given := input != ""
	if input == "" {
		input = ReadInput(root)
	}
	if input == "" {
		if m, err := ReadMeta(root); err == nil {
			input = m.Input
		}
	}
	if input == "" {
		input = AutoDiscoverInput(root)
	}
	if input != "" {
		if abs, err := filepath.Abs(input); err == nil {
			input = abs
		}
		if _, err := os.Stat(input); err != nil {
			return nil, false, fmt.Errorf("input %s: %w", input, err)
		}
		if given {
			if err := WriteInput(root, input); err != nil {
				return nil, false, err
			}
		}
	}
	if !force {
		if stored, err := ReadMeta(root); err == nil && Fresh(stored, Current(root, input)) {
			if x, err := Load(root); err == nil && Fresh(x.Meta, stored) && listsExist(root) {
				return x, false, nil
			}
		}
	}
	x, err := Build(root, input, progress)
	return x, true, err
}

// ---- queries over declarations ----

// Decls returns the declaration entries of a member.
func (x *Index) Decls(k uint8, id uint32) []uint32 { return x.declsOf[srcmap.Member{Kind: k, ID: id}] }

// Absorber follows absorptions from m to the printed member that absorbed it.
func (x *Index) Absorber(m srcmap.Member) (srcmap.Member, bool) {
	moved := false
	for range 64 {
		by, ok := x.absBy[m]
		if !ok || by == m {
			break
		}
		m, moved = by, true
	}
	return m, moved
}

// ByName returns declarations with printed simple name n.
func (x *Index) ByName(n string) []uint32 { return x.byName[n] }

// ExprFileOf returns the file holding method m's expression spans, or None.
func (x *Index) ExprFileOf(m uint32) uint32 {
	i := sort.Search(len(x.ExprMethod), func(i int) bool { return x.ExprMethod[i] >= m })
	if i < len(x.ExprMethod) && x.ExprMethod[i] == m {
		return x.ExprFile[i]
	}
	return None
}

// FileIndex returns the index of a relative path, or None.
func (x *Index) FileIndex(rel string) uint32 {
	i := sort.SearchStrings(x.Files, rel)
	if i < len(x.Files) && x.Files[i] == rel {
		return uint32(i)
	}
	return None
}

// QualifiedName returns the printed dotted name of declaration d: the package from its
// file's directory, then the enclosing classes.
func (x *Index) QualifiedName(d uint32) string {
	var parts []string
	for c := d; c != None; c = x.DeclOuter[c] {
		parts = append([]string{x.DeclName[c]}, parts...)
	}
	pkg := filepath.ToSlash(filepath.Dir(x.Files[x.DeclFile[d]]))
	name := strings.Join(parts, ".")
	if pkg == "." || pkg == "" {
		return name
	}
	return strings.ReplaceAll(pkg, "/", ".") + "." + name
}

// ClassOf returns the nearest enclosing class declaration of d (d itself for a class).
func (x *Index) ClassOf(d uint32) uint32 {
	if x.DeclKind[d] == srcmap.KClass && !x.DeclSynth[d] {
		return d
	}
	return x.DeclOuter[d]
}

// Code returns the instructions of method m, reading the input artifact on first use.
func (x *Index) Code(m uint32) ([]dex.Insn, error) {
	p := x.Prog
	if p == nil {
		return nil, errors.New("no input artifact")
	}
	x.codeOnce.Do(func() { x.entries, x.codeErr = dex.OpenArtifact(x.Meta.Input) })
	if x.codeErr != nil {
		return nil, x.codeErr
	}
	if m >= uint32(len(p.MethodCodeDex)) || p.MethodCodeDex[m] == None {
		return nil, fmt.Errorf("%s has no code", p.MethodDescriptor(m))
	}
	f := x.entries[p.MethodCodeDex[m]].File
	var out []dex.Insn
	dex.Decode(f.Insns(p.MethodCodeOff[m]), func(in dex.Insn) { out = append(out, in) })
	return out, nil
}
