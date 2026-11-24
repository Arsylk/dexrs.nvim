// Package nav reads dex-rs's opt-in `nav.jsonl` v1 navigation export (`dexrs export --nav`).
//
// Format (`docs/DECOMPILE.md` §12): UTF-8 NDJSON with
//   - line 1: {"kind":"header","format":"dexrs-nav","version":1,"input_sha256":"...","target":"java"|"kotlin"}
//   - ID tables: class_id, type_id, field_id, method_id (sorted by id ascending)
//   - per-file unit records (sorted by path ascending): tiers, renames, folds, refs
//
// Load streams `nav.jsonl` once to populate the ID tables, per-method tiers, rename
// provenance, per-file byte offsets (for instant on-demand ReadUnit), and a compact CSR
// reverse index of non-declaration references.
package nav

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
)

// FileName is the navigation file written beside report.json by `dexrs export --nav`.
const FileName = "nav.jsonl"

// Target kind tags in nav.jsonl `refs` entries.
const (
	TargetType   byte = 't'
	TargetClass  byte = 'c'
	TargetField  byte = 'f'
	TargetMethod byte = 'm'
)

// TierInfo is a method's exact tier record from nav.jsonl.
type TierInfo struct {
	Method  uint32   `json:"method"`
	Tier    string   `json:"tier"` // expr | stmt | listing | bytecode
	HasCode bool     `json:"has_code"`
	Hidden  *string  `json:"hidden"`
	Bottom  bool     `json:"bottom"`
	Reasons []string `json:"reasons"`
}

// RenameInfo records that a declared symbol was printed under a different name.
type RenameInfo struct {
	Kind     string `json:"kind"` // class | field | method
	ID       uint32 `json:"id"`   // TypeId for class, FieldId for field, MethodId for method
	Printed  string `json:"printed"`
	Original string `json:"original"`
}

// FoldRecord is the string-decrypt fold payload inside a FoldEntry.
type FoldRecord struct {
	At         uint32          `json:"at"`
	Kind       string          `json:"kind"`
	Value      json.RawMessage `json:"value"`
	Root       json.RawMessage `json:"root"`
	Assumption *string         `json:"assumption"`
}

// FoldEntry is one string-decrypt fold attached to a unit.
type FoldEntry struct {
	Method uint32     `json:"method"`
	At     uint32     `json:"at"`
	Start  *uint32    `json:"start"`
	End    *uint32    `json:"end"`
	Fold   FoldRecord `json:"fold"`
}

// Ref is one printed identifier span in a unit.
type Ref struct {
	S  uint32 `json:"s"`
	E  uint32 `json:"e"`
	K  string `json:"k"`
	T  string `json:"t"`
	ID uint32 `json:"id"`
}

// IsDecl reports whether r is a declaration span rather than a reference.
func (r Ref) IsDecl() bool {
	return r.K == "decl_class" || r.K == "decl_field" || r.K == "decl_method"
}

// Unit is one parsed per-file unit record from nav.jsonl.
type Unit struct {
	Path    string       `json:"path"`
	Target  string       `json:"target"`
	Tiers   []TierInfo   `json:"tiers"`
	Renames []RenameInfo `json:"renames"`
	Folds   []FoldEntry  `json:"folds"`
	Refs    []Ref        `json:"refs"`
}

// RefLoc is one resolved reference occurrence stored in the reverse index.
type RefLoc struct {
	File  uint32
	Start uint32
	End   uint32
	Kind  string
}

// RefCSR maps sorted unique target IDs to slices of Ref indices.
type RefCSR struct {
	Keys []uint32
	Off  []uint32
	Idx  []uint32
}

// Lookup returns the ref indices for target ID id.
func (c *RefCSR) Lookup(id uint32) []uint32 {
	i := sort.Search(len(c.Keys), func(j int) bool { return c.Keys[j] >= id })
	if i >= len(c.Keys) || c.Keys[i] != id {
		return nil
	}
	return c.Idx[c.Off[i]:c.Off[i+1]]
}

// Data holds the compact, gob-serializable index built from nav.jsonl.
type Data struct {
	Version  int
	InputSHA string
	Target   string

	// ID-to-descriptor tables (sorted by ID ascending, matching nav.jsonl).
	ClassIDs   []uint32
	ClassDescs []string

	TypeIDs   []uint32
	TypeDescs []string

	FieldIDs   []uint32
	FieldOwner []string
	FieldName  []string
	FieldDesc  []string

	MethodIDs   []uint32
	MethodOwner []string
	MethodName  []string
	MethodDesc  []string

	// Byte ranges of unit lines in nav.jsonl, aligned with Index.Files (-1 if absent).
	UnitOff []int64
	UnitLen []int64

	// Exact method tiers (keyed by MethodId).
	Tiers map[uint32]TierInfo

	// Rename provenance.
	ClassRenames  map[uint32]RenameInfo // keyed by TypeId
	FieldRenames  map[uint32]RenameInfo // keyed by FieldId
	MethodRenames map[uint32]RenameInfo // keyed by MethodId

	// Reverse reference index (non-declaration refs only).
	KindNames  []string
	RefFile    []uint32
	RefStart   []uint32
	RefEnd     []uint32
	RefKind    []uint8
	ClassRefs  RefCSR
	TypeRefs   RefCSR
	FieldRefs  RefCSR
	MethodRefs RefCSR

	// Derived at load time.
	descToClass map[string]uint32
	descToType  map[string]uint32
	elemTypes   map[string][]uint32 // element descriptor (e.g. "Lcom/x/A;") -> matching TypeIds (plain + array dims)
}

// Derive rebuilds transient lookup maps after loading from gob.
func (d *Data) Derive() {
	d.descToClass = make(map[string]uint32, len(d.ClassIDs))
	for i, id := range d.ClassIDs {
		d.descToClass[d.ClassDescs[i]] = id
	}
	d.descToType = make(map[string]uint32, len(d.TypeIDs))
	d.elemTypes = make(map[string][]uint32, len(d.TypeIDs))
	for i, id := range d.TypeIDs {
		desc := d.TypeDescs[i]
		d.descToType[desc] = id
		elem := strings.TrimLeft(desc, "[")
		d.elemTypes[elem] = append(d.elemTypes[elem], id)
	}
}

func searchU32(ids []uint32, id uint32) int {
	i := sort.Search(len(ids), func(j int) bool { return ids[j] >= id })
	if i < len(ids) && ids[i] == id {
		return i
	}
	return -1
}

// ClassDesc returns the DEX descriptor of ClassId, or "".
func (d *Data) ClassDesc(id uint32) string {
	if i := searchU32(d.ClassIDs, id); i >= 0 {
		return d.ClassDescs[i]
	}
	return ""
}

// TypeDesc returns the DEX descriptor of TypeId, or "".
func (d *Data) TypeDesc(id uint32) string {
	if i := searchU32(d.TypeIDs, id); i >= 0 {
		return d.TypeDescs[i]
	}
	return ""
}

// FieldDescriptor returns "Lowner;->name:desc" for FieldId, or "".
func (d *Data) FieldDescriptor(id uint32) string {
	if i := searchU32(d.FieldIDs, id); i >= 0 {
		return d.FieldOwner[i] + "->" + d.FieldName[i] + ":" + d.FieldDesc[i]
	}
	return ""
}

// FieldParts returns owner, name, desc for FieldId.
func (d *Data) FieldParts(id uint32) (owner, name, desc string, ok bool) {
	if i := searchU32(d.FieldIDs, id); i >= 0 {
		return d.FieldOwner[i], d.FieldName[i], d.FieldDesc[i], true
	}
	return "", "", "", false
}

// MethodDescriptor returns "Lowner;->name(params)ret" for MethodId, or "".
func (d *Data) MethodDescriptor(id uint32) string {
	if i := searchU32(d.MethodIDs, id); i >= 0 {
		return d.MethodOwner[i] + "->" + d.MethodName[i] + d.MethodDesc[i]
	}
	return ""
}

// MethodParts returns owner, name, proto for MethodId.
func (d *Data) MethodParts(id uint32) (owner, name, proto string, ok bool) {
	if i := searchU32(d.MethodIDs, id); i >= 0 {
		return d.MethodOwner[i], d.MethodName[i], d.MethodDesc[i], true
	}
	return "", "", "", false
}

// ClassByDesc returns the ClassId for a class descriptor (stripping array dims), or (0, false).
func (d *Data) ClassByDesc(desc string) (uint32, bool) {
	elem := strings.TrimLeft(desc, "[")
	id, ok := d.descToClass[elem]
	return id, ok
}

// TypeByDesc returns the TypeId for an exact type descriptor, or (0, false).
func (d *Data) TypeByDesc(desc string) (uint32, bool) {
	id, ok := d.descToType[desc]
	return id, ok
}

// TypeIDsForElement returns all TypeIds whose element descriptor equals elem (including arrays).
func (d *Data) TypeIDsForElement(elem string) []uint32 {
	return d.elemTypes[strings.TrimLeft(elem, "[")]
}

// MethodByDesc returns the MethodId matching owner, name, proto, or (0, false).
func (d *Data) MethodByDesc(owner, name, proto string) (uint32, bool) {
	for i, id := range d.MethodIDs {
		if d.MethodOwner[i] == owner && d.MethodName[i] == name && d.MethodDesc[i] == proto {
			return id, true
		}
	}
	return 0, false
}

// RefsForTarget returns all non-declaration references targeting (targetKind, id).
func (d *Data) RefsForTarget(targetKind byte, id uint32) []RefLoc {
	var csr *RefCSR
	switch targetKind {
	case TargetClass:
		csr = &d.ClassRefs
	case TargetType:
		csr = &d.TypeRefs
	case TargetField:
		csr = &d.FieldRefs
	case TargetMethod:
		csr = &d.MethodRefs
	default:
		return nil
	}
	idxs := csr.Lookup(id)
	if len(idxs) == 0 {
		return nil
	}
	out := make([]RefLoc, len(idxs))
	for i, r := range idxs {
		out[i] = RefLoc{
			File:  d.RefFile[r],
			Start: d.RefStart[r],
			End:   d.RefEnd[r],
			Kind:  d.KindNames[d.RefKind[r]],
		}
	}
	return out
}

// RefCountForTarget returns the number of non-declaration references targeting (targetKind, id).
func (d *Data) RefCountForTarget(targetKind byte, id uint32) int {
	switch targetKind {
	case TargetClass:
		return len(d.ClassRefs.Lookup(id))
	case TargetType:
		return len(d.TypeRefs.Lookup(id))
	case TargetField:
		return len(d.FieldRefs.Lookup(id))
	case TargetMethod:
		return len(d.MethodRefs.Lookup(id))
	}
	return 0
}

type rawLine struct {
	Kind string `json:"kind"`
	// header
	Format      string `json:"format"`
	Version     int    `json:"version"`
	InputSHA256 string `json:"input_sha256"`
	Target      string `json:"target"`
	// id tables
	ID    uint32 `json:"id"`
	Desc  string `json:"desc"`
	Owner string `json:"owner"`
	Name  string `json:"name"`
	// unit
	Path    string       `json:"path"`
	Tiers   []TierInfo   `json:"tiers"`
	Renames []RenameInfo `json:"renames"`
	Refs    []Ref        `json:"refs"`
}

type refPair struct {
	key uint32
	idx uint32
}

func buildCSR(pairs []refPair) RefCSR {
	if len(pairs) == 0 {
		return RefCSR{}
	}
	sort.Slice(pairs, func(i, j int) bool {
		if pairs[i].key != pairs[j].key {
			return pairs[i].key < pairs[j].key
		}
		return pairs[i].idx < pairs[j].idx
	})
	keys := make([]uint32, 0, len(pairs)/2+1)
	off := make([]uint32, 1, len(pairs)/2+2)
	idx := make([]uint32, len(pairs))
	for i, p := range pairs {
		idx[i] = p.idx
		if len(keys) == 0 || keys[len(keys)-1] != p.key {
			if len(keys) > 0 {
				off = append(off, uint32(i))
			}
			keys = append(keys, p.key)
		}
	}
	off = append(off, uint32(len(pairs)))
	return RefCSR{Keys: keys, Off: off, Idx: idx}
}

// Load streams navPath and indexes it against fileIndex (mapping relative slash paths to Index.Files indices).
func Load(navPath string, numFiles int, fileIndex map[string]uint32, progress func(done, total int)) (*Data, error) {
	f, err := os.Open(navPath)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	d := &Data{
		UnitOff:       make([]int64, numFiles),
		UnitLen:       make([]int64, numFiles),
		Tiers:         map[uint32]TierInfo{},
		ClassRenames:  map[uint32]RenameInfo{},
		FieldRenames:  map[uint32]RenameInfo{},
		MethodRenames: map[uint32]RenameInfo{},
	}
	for i := range d.UnitOff {
		d.UnitOff[i] = -1
	}

	kindIdx := map[string]uint8{}
	internKind := func(k string) uint8 {
		if idx, ok := kindIdx[k]; ok {
			return idx
		}
		idx := uint8(len(d.KindNames))
		d.KindNames = append(d.KindNames, k)
		kindIdx[k] = idx
		return idx
	}

	var cPairs, tPairs, fPairs, mPairs []refPair

	r := bufio.NewReaderSize(f, 1<<20)
	var offset int64
	lineNo := 0
	unitsDone := 0
	for {
		raw, err := r.ReadBytes('\n')
		if err != nil && err != io.EOF {
			return nil, fmt.Errorf("nav.jsonl line %d: %w", lineNo+1, err)
		}
		n := int64(len(raw))
		if n == 0 && err == io.EOF {
			break
		}
		lineStart := offset
		offset += n
		lineNo++

		trimmed := strings.TrimRight(string(raw), "\r\n")
		if trimmed == "" {
			if err == io.EOF {
				break
			}
			continue
		}
		var rec rawLine
		if jerr := json.Unmarshal([]byte(trimmed), &rec); jerr != nil {
			return nil, fmt.Errorf("nav.jsonl line %d: %w", lineNo, jerr)
		}
		if lineNo == 1 {
			if rec.Kind != "header" || rec.Format != "dexrs-nav" || rec.Version != 1 {
				return nil, fmt.Errorf("nav.jsonl line 1: unsupported header (kind=%q format=%q version=%d)", rec.Kind, rec.Format, rec.Version)
			}
			d.Version = rec.Version
			d.InputSHA = rec.InputSHA256
			d.Target = rec.Target
			continue
		}
		switch rec.Kind {
		case "class_id":
			d.ClassIDs = append(d.ClassIDs, rec.ID)
			d.ClassDescs = append(d.ClassDescs, rec.Desc)
		case "type_id":
			d.TypeIDs = append(d.TypeIDs, rec.ID)
			d.TypeDescs = append(d.TypeDescs, rec.Desc)
		case "field_id":
			d.FieldIDs = append(d.FieldIDs, rec.ID)
			d.FieldOwner = append(d.FieldOwner, rec.Owner)
			d.FieldName = append(d.FieldName, rec.Name)
			d.FieldDesc = append(d.FieldDesc, rec.Desc)
		case "method_id":
			d.MethodIDs = append(d.MethodIDs, rec.ID)
			d.MethodOwner = append(d.MethodOwner, rec.Owner)
			d.MethodName = append(d.MethodName, rec.Name)
			d.MethodDesc = append(d.MethodDesc, rec.Desc)
		case "unit":
			unitsDone++
			fi, hasFile := fileIndex[rec.Path]
			if hasFile {
				d.UnitOff[fi] = lineStart
				d.UnitLen[fi] = int64(len(trimmed))
			}
			for _, ti := range rec.Tiers {
				d.Tiers[ti.Method] = ti
			}
			for _, rn := range rec.Renames {
				switch rn.Kind {
				case "class":
					d.ClassRenames[rn.ID] = rn
				case "field":
					d.FieldRenames[rn.ID] = rn
				case "method":
					d.MethodRenames[rn.ID] = rn
				}
			}
			if hasFile {
				for _, ref := range rec.Refs {
					if ref.IsDecl() || len(ref.T) != 1 {
						continue
					}
					idx := uint32(len(d.RefFile))
					d.RefFile = append(d.RefFile, fi)
					d.RefStart = append(d.RefStart, ref.S)
					d.RefEnd = append(d.RefEnd, ref.E)
					d.RefKind = append(d.RefKind, internKind(ref.K))
					switch ref.T[0] {
					case TargetClass:
						cPairs = append(cPairs, refPair{key: ref.ID, idx: idx})
					case TargetType:
						tPairs = append(tPairs, refPair{key: ref.ID, idx: idx})
					case TargetField:
						fPairs = append(fPairs, refPair{key: ref.ID, idx: idx})
					case TargetMethod:
						mPairs = append(mPairs, refPair{key: ref.ID, idx: idx})
					}
				}
			}
			if progress != nil && (unitsDone%500 == 0 || unitsDone == numFiles) {
				progress(unitsDone, numFiles)
			}
		}
		if err == io.EOF {
			break
		}
	}
	if lineNo == 0 {
		return nil, fmt.Errorf("nav.jsonl is empty")
	}

	d.ClassRefs = buildCSR(cPairs)
	d.TypeRefs = buildCSR(tPairs)
	d.FieldRefs = buildCSR(fPairs)
	d.MethodRefs = buildCSR(mPairs)
	d.Derive()
	return d, nil
}

// ReadUnit reads and decodes a single file's unit record from navPath using its stored byte range.
func ReadUnit(navPath string, off, length int64) (*Unit, error) {
	if off < 0 || length <= 0 {
		return nil, nil
	}
	f, err := os.Open(navPath)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	buf := make([]byte, length)
	if _, err := f.ReadAt(buf, off); err != nil {
		return nil, err
	}
	var u Unit
	if err := json.Unmarshal(buf, &u); err != nil {
		return nil, err
	}
	return &u, nil
}

// InnermostRef returns the innermost Ref covering UTF-16 offset pos, preferring non-decl over
// decl only when their ranges are identical; returns nil when none covers pos.
func (u *Unit) InnermostRef(pos uint32) *Ref {
	if u == nil {
		return nil
	}
	best := -1
	bestLen := ^uint32(0)
	for i := range u.Refs {
		r := &u.Refs[i]
		if r.S > pos {
			break // refs are sorted by s ascending
		}
		if pos < r.E {
			l := r.E - r.S
			if best < 0 || l < bestLen || (l == bestLen && u.Refs[best].IsDecl() && !r.IsDecl()) {
				best, bestLen = i, l
			}
		}
	}
	if best < 0 {
		return nil
	}
	return &u.Refs[best]
}

// FoldsAt returns all fold entries in u whose printed range covers UTF-16 offset pos.
func (u *Unit) FoldsAt(pos uint32) []FoldEntry {
	if u == nil {
		return nil
	}
	var out []FoldEntry
	for _, fe := range u.Folds {
		if fe.Start != nil && fe.End != nil && *fe.Start <= pos && pos < *fe.End {
			out = append(out, fe)
		}
	}
	return out
}

// FoldsForMethod returns all fold entries in u belonging to method mid.
func (u *Unit) FoldsForMethod(mid uint32) []FoldEntry {
	if u == nil {
		return nil
	}
	var out []FoldEntry
	for _, fe := range u.Folds {
		if fe.Method == mid {
			out = append(out, fe)
		}
	}
	return out
}
