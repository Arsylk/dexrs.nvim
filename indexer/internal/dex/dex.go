// Package dex reads the parts of a DEX file the navigator needs: the id tables, the class
// definitions with their class data, code items, call sites and method handles.
//
// It follows the DEX format as dex-rs's dexrs-format reads it. A version 041 container holds
// several logical files whose offsets are relative to the container's start; File keeps
// the whole buffer and the header offset of its section.
package dex

import (
	"encoding/binary"
	"errors"
	"fmt"
)

// NoIndex marks an absent index (superclass, source file, ...).
const NoIndex = 0xffffffff

// File is one logical DEX file.
type File struct {
	B         []byte // the whole buffer (the container for version 041)
	HeaderOff uint32
	Version   int

	StringIDsSize, StringIDsOff uint32
	TypeIDsSize, TypeIDsOff     uint32
	ProtoIDsSize, ProtoIDsOff   uint32
	FieldIDsSize, FieldIDsOff   uint32
	MethodIDsSize, MethodIDsOff uint32
	ClassDefsSize, ClassDefsOff uint32
	MapOff                      uint32
	FileSize                    uint32

	CallSiteIDsSize, CallSiteIDsOff     uint32
	MethodHandlesSize, MethodHandlesOff uint32
}

// ErrFormat is wrapped by every format error.
var ErrFormat = errors.New("dex format")

func formatErr(format string, args ...any) error {
	return fmt.Errorf("%w: %s", ErrFormat, fmt.Sprintf(format, args...))
}

func (f *File) u16(off uint32) uint16 {
	if uint64(off)+2 > uint64(len(f.B)) {
		return 0
	}
	return binary.LittleEndian.Uint16(f.B[off:])
}

func (f *File) u32(off uint32) uint32 {
	if uint64(off)+4 > uint64(len(f.B)) {
		return 0
	}
	return binary.LittleEndian.Uint32(f.B[off:])
}

// IsContainer reports whether b starts with the header of a version 041 (or later) DEX.
func IsContainer(b []byte) bool {
	v, ok := version(b, 0)
	return ok && v >= 41
}

func version(b []byte, at uint32) (int, bool) {
	if uint64(at)+8 > uint64(len(b)) {
		return 0, false
	}
	h := b[at : at+8]
	if h[0] != 'd' || h[1] != 'e' || h[2] != 'x' || h[3] != '\n' || h[7] != 0 {
		return 0, false
	}
	v := 0
	for _, c := range h[4:7] {
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v*10 + int(c-'0')
	}
	return v, true
}

// Open reads the header of the logical DEX file at headerOff of b.
func Open(b []byte, headerOff uint32) (*File, error) {
	v, ok := version(b, headerOff)
	if !ok {
		return nil, formatErr("no DEX magic at %#x", headerOff)
	}
	if uint64(headerOff)+0x70 > uint64(len(b)) {
		return nil, formatErr("truncated header")
	}
	f := &File{B: b, HeaderOff: headerOff, Version: v}
	h := headerOff
	f.FileSize = f.u32(h + 0x20)
	f.MapOff = f.u32(h + 0x34)
	f.StringIDsSize, f.StringIDsOff = f.u32(h+0x38), f.u32(h+0x3c)
	f.TypeIDsSize, f.TypeIDsOff = f.u32(h+0x40), f.u32(h+0x44)
	f.ProtoIDsSize, f.ProtoIDsOff = f.u32(h+0x48), f.u32(h+0x4c)
	f.FieldIDsSize, f.FieldIDsOff = f.u32(h+0x50), f.u32(h+0x54)
	f.MethodIDsSize, f.MethodIDsOff = f.u32(h+0x58), f.u32(h+0x5c)
	f.ClassDefsSize, f.ClassDefsOff = f.u32(h+0x60), f.u32(h+0x64)
	for _, t := range []struct {
		size, off uint32
		rec       uint32
		what      string
	}{
		{f.StringIDsSize, f.StringIDsOff, 4, "string_ids"},
		{f.TypeIDsSize, f.TypeIDsOff, 4, "type_ids"},
		{f.ProtoIDsSize, f.ProtoIDsOff, 12, "proto_ids"},
		{f.FieldIDsSize, f.FieldIDsOff, 8, "field_ids"},
		{f.MethodIDsSize, f.MethodIDsOff, 8, "method_ids"},
		{f.ClassDefsSize, f.ClassDefsOff, 32, "class_defs"},
	} {
		if uint64(t.off)+uint64(t.size)*uint64(t.rec) > uint64(len(b)) {
			return nil, formatErr("%s outside the file", t.what)
		}
	}
	f.readMap()
	return f, nil
}

// ContainerSections returns the header offsets of the logical files of a version 041
// container, or {0} for an older file.
func ContainerSections(b []byte) ([]uint32, error) {
	v, ok := version(b, 0)
	if !ok {
		return nil, formatErr("no DEX magic")
	}
	if v < 41 {
		return []uint32{0}, nil
	}
	if len(b) < 0x78 {
		return nil, formatErr("truncated container header")
	}
	container := binary.LittleEndian.Uint32(b[0x70:])
	if uint64(container) > uint64(len(b)) {
		return nil, formatErr("container_size beyond the input")
	}
	var out []uint32
	at := uint32(0)
	for at < container {
		if _, ok := version(b, at); !ok || uint64(at)+0x78 > uint64(len(b)) {
			return nil, formatErr("bad section header at %#x", at)
		}
		size := binary.LittleEndian.Uint32(b[at+0x20:])
		if size == 0 || uint64(at)+uint64(size) > uint64(container) {
			return nil, formatErr("bad section size at %#x", at)
		}
		out = append(out, at)
		at += size
	}
	return out, nil
}

func (f *File) readMap() {
	off := f.MapOff
	if off == 0 || uint64(off)+4 > uint64(len(f.B)) {
		return
	}
	n := f.u32(off)
	for i := range n {
		e := off + 4 + i*12
		if uint64(e)+12 > uint64(len(f.B)) {
			return
		}
		typ := f.u16(e)
		size, at := f.u32(e+4), f.u32(e+8)
		switch typ {
		case 0x0007:
			f.CallSiteIDsSize, f.CallSiteIDsOff = size, at
		case 0x0008:
			f.MethodHandlesSize, f.MethodHandlesOff = size, at
		}
	}
}

// ULEB128 reads an unsigned LEB128 at off and returns it with the offset after it.
func (f *File) ULEB128(off uint32) (uint32, uint32) {
	var v uint32
	for i := range 5 {
		if int(off) >= len(f.B) {
			return v, off
		}
		c := f.B[off]
		off++
		v |= uint32(c&0x7f) << (7 * i)
		if c&0x80 == 0 {
			break
		}
	}
	return v, off
}

// StringData returns the MUTF-8 bytes of string i (without the terminating NUL).
func (f *File) StringData(i uint32) []byte {
	if i >= f.StringIDsSize {
		return nil
	}
	off := f.u32(f.StringIDsOff + 4*i)
	_, p := f.ULEB128(off)
	end := p
	for int(end) < len(f.B) && f.B[end] != 0 {
		end++
	}
	if int(p) > len(f.B) {
		return nil
	}
	return f.B[p:end]
}

// TypeDescIdx returns the string index of type i's descriptor.
func (f *File) TypeDescIdx(i uint32) uint32 { return f.u32(f.TypeIDsOff + 4*i) }

// Proto is a proto_id_item.
type Proto struct {
	Shorty, Return uint32
	Params         []uint32 // type indices
}

// ProtoAt reads proto i.
func (f *File) ProtoAt(i uint32) Proto {
	r := f.ProtoIDsOff + 12*i
	p := Proto{Shorty: f.u32(r), Return: f.u32(r + 4)}
	if off := f.u32(r + 8); off != 0 {
		p.Params = f.TypeList(off)
	}
	return p
}

// TypeList reads a type_list at off.
func (f *File) TypeList(off uint32) []uint32 {
	n := f.u32(off)
	if uint64(off)+4+2*uint64(n) > uint64(len(f.B)) {
		return nil
	}
	out := make([]uint32, n)
	for i := range n {
		out[i] = uint32(f.u16(off + 4 + 2*i))
	}
	return out
}

// FieldID is a field_id_item.
type FieldID struct{ Class, Type, Name uint32 }

// FieldAt reads field_id i.
func (f *File) FieldAt(i uint32) FieldID {
	r := f.FieldIDsOff + 8*i
	return FieldID{Class: uint32(f.u16(r)), Type: uint32(f.u16(r + 2)), Name: f.u32(r + 4)}
}

// MethodID is a method_id_item.
type MethodID struct{ Class, Proto, Name uint32 }

// MethodAt reads method_id i.
func (f *File) MethodAt(i uint32) MethodID {
	r := f.MethodIDsOff + 8*i
	return MethodID{Class: uint32(f.u16(r)), Proto: uint32(f.u16(r + 2)), Name: f.u32(r + 4)}
}

// ClassDef is a class_def_item.
type ClassDef struct {
	Class, Access, Super, InterfacesOff, SourceFile, AnnotationsOff, DataOff, StaticValuesOff uint32
}

// ClassDefAt reads class_def i.
func (f *File) ClassDefAt(i uint32) ClassDef {
	r := f.ClassDefsOff + 32*i
	return ClassDef{
		Class: f.u32(r), Access: f.u32(r + 4), Super: f.u32(r + 8), InterfacesOff: f.u32(r + 12),
		SourceFile: f.u32(r + 16), AnnotationsOff: f.u32(r + 20), DataOff: f.u32(r + 24),
		StaticValuesOff: f.u32(r + 28),
	}
}

// EncodedField is one field of class data.
type EncodedField struct {
	FieldIdx, Access uint32
	Static           bool
}

// EncodedMethod is one method of class data.
type EncodedMethod struct {
	MethodIdx, Access, CodeOff uint32
	Direct                     bool
}

// ClassData is a class_data_item.
type ClassData struct {
	Fields  []EncodedField
	Methods []EncodedMethod
}

// ClassDataAt reads the class data at off.
func (f *File) ClassDataAt(off uint32) (ClassData, error) {
	var cd ClassData
	if off == 0 {
		return cd, nil
	}
	if int(off) >= len(f.B) {
		return cd, formatErr("class data outside the file")
	}
	var sizes [4]uint32
	p := off
	for i := range sizes {
		sizes[i], p = f.ULEB128(p)
	}
	total := uint64(sizes[0]) + uint64(sizes[1]) + uint64(sizes[2]) + uint64(sizes[3])
	if total > uint64(len(f.B)) {
		return cd, formatErr("class data member counts exceed the file")
	}
	for k := range 2 {
		idx := uint32(0)
		for range sizes[k] {
			var d, acc uint32
			d, p = f.ULEB128(p)
			acc, p = f.ULEB128(p)
			idx += d
			cd.Fields = append(cd.Fields, EncodedField{FieldIdx: idx, Access: acc, Static: k == 0})
		}
	}
	for k := range 2 {
		idx := uint32(0)
		for range sizes[2+k] {
			var d, acc, code uint32
			d, p = f.ULEB128(p)
			acc, p = f.ULEB128(p)
			code, p = f.ULEB128(p)
			idx += d
			cd.Methods = append(cd.Methods, EncodedMethod{MethodIdx: idx, Access: acc, CodeOff: code, Direct: k == 0})
		}
	}
	return cd, nil
}

// Insns returns the instructions of the code item at off, as 16-bit code units.
func (f *File) Insns(off uint32) []uint16 {
	if off == 0 || uint64(off)+16 > uint64(len(f.B)) {
		return nil
	}
	n := f.u32(off + 12)
	start := off + 16
	if uint64(start)+2*uint64(n) > uint64(len(f.B)) {
		return nil
	}
	out := make([]uint16, n)
	for i := range n {
		out[i] = binary.LittleEndian.Uint16(f.B[start+2*i:])
	}
	return out
}

// MethodHandle is a method_handle_item.
type MethodHandle struct {
	Kind     uint16 // 0..3 field accessors, 4..8 invokes
	MemberID uint32 // field or method index
}

// IsField reports whether the handle names a field.
func (h MethodHandle) IsField() bool { return h.Kind <= 3 }

// MethodHandleAt reads method handle i.
func (f *File) MethodHandleAt(i uint32) (MethodHandle, bool) {
	if i >= f.MethodHandlesSize {
		return MethodHandle{}, false
	}
	r := f.MethodHandlesOff + 8*i
	return MethodHandle{Kind: f.u16(r), MemberID: uint32(f.u16(r + 4))}, true
}

// CallSiteHandles returns the method handles a call site lists: the bootstrap method
// handle first, then every method handle among its extra arguments, in order.
func (f *File) CallSiteHandles(i uint32) (bootstrap uint32, args []uint32, ok bool) {
	if i >= f.CallSiteIDsSize {
		return 0, nil, false
	}
	off := f.u32(f.CallSiteIDsOff + 4*i)
	n, p := f.ULEB128(off)
	bootstrap = NoIndex
	for k := range n {
		if int(p) >= len(f.B) {
			return 0, nil, false
		}
		head := f.B[p]
		p++
		typ, arg := head&0x1f, uint32(head>>5)
		var v uint32
		size := uint32(0)
		switch typ {
		case 0x1c, 0x1d: // array, annotation: not expected in call sites
			return bootstrap, args, bootstrap != NoIndex
		case 0x1e, 0x1f: // null, boolean
		default:
			size = arg + 1
			for b := range size {
				if int(p+b) < len(f.B) {
					v |= uint32(f.B[p+b]) << (8 * b)
				}
			}
		}
		p += size
		if typ == 0x16 { // method handle
			if k == 0 {
				bootstrap = v
			} else {
				args = append(args, v)
			}
		}
	}
	return bootstrap, args, bootstrap != NoIndex
}
