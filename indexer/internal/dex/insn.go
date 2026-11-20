package dex

// RefKind says what an instruction's index operand names.
type RefKind uint8

const (
	RefNone         RefKind = iota
	RefString               // const-string
	RefType                 // const-class, check-cast, instance-of, new-instance, new-array, filled-new-array
	RefFieldRead            // iget*, sget*
	RefFieldWrite           // iput*, sput*
	RefMethod               // invoke-*, invoke-polymorphic
	RefCallSite             // invoke-custom
	RefMethodHandle         // const-method-handle
	RefProto                // const-method-type
)

// Insn is one decoded instruction: its code-unit offset, its width in code units, its
// opcode (the low byte; a payload is reported with Payload set) and its index operand.
type Insn struct {
	At      uint32
	Width   uint32
	Op      uint8
	Payload uint16 // 0x0100 packed-switch, 0x0200 sparse-switch, 0x0300 fill-array-data, else 0
	Ref     RefKind
	Index   uint32
	// Invoke is the invoke kind for RefMethod: 'v' virtual, 's' super, 'd' direct, 't' static,
	// 'i' interface, 'p' polymorphic.
	Invoke byte
	// Reg0 is the first register operand of new-instance (vAA), invoke-direct ({vC, ..}) and
	// invoke-direct/range ({vCCCC ..}); 0 for other opcodes.
	Reg0 uint32
}

// width of each opcode's format in code units; 0 for the payload-bearing nop, which
// Decode handles.
var widths = func() [256]uint8 {
	var w [256]uint8
	set := func(lo, hi int, n uint8) {
		for i := lo; i <= hi; i++ {
			w[i] = n
		}
	}
	set(0x00, 0xff, 1) // unused opcodes count as one unit, as 10x
	set(0x02, 0x02, 2)
	set(0x03, 0x03, 3)
	set(0x05, 0x05, 2)
	set(0x06, 0x06, 3)
	set(0x08, 0x08, 2)
	set(0x09, 0x09, 3)
	set(0x13, 0x13, 2)
	set(0x14, 0x14, 3)
	set(0x15, 0x16, 2)
	set(0x17, 0x17, 3)
	set(0x18, 0x18, 5)
	set(0x19, 0x1a, 2)
	set(0x1b, 0x1b, 3)
	set(0x1c, 0x1c, 2)
	set(0x1f, 0x20, 2)
	set(0x22, 0x23, 2)
	set(0x24, 0x26, 3)
	set(0x29, 0x29, 2)
	set(0x2a, 0x2c, 3)
	set(0x2d, 0x3d, 2)
	set(0x44, 0x6d, 2)
	set(0x6e, 0x72, 3)
	set(0x74, 0x78, 3)
	set(0x90, 0xaf, 2)
	set(0xd0, 0xe2, 2)
	set(0xfa, 0xfb, 4)
	set(0xfc, 0xfd, 3)
	set(0xfe, 0xff, 2)
	return w
}()

func refOf(op uint8) (RefKind, byte) {
	switch {
	case op == 0x1a || op == 0x1b:
		return RefString, 0
	case op == 0x1c || op == 0x1f || op == 0x20 || op == 0x22 || op == 0x23 || op == 0x24 || op == 0x25:
		return RefType, 0
	case op >= 0x52 && op <= 0x58, op >= 0x60 && op <= 0x66:
		return RefFieldRead, 0
	case op >= 0x59 && op <= 0x5f, op >= 0x67 && op <= 0x6d:
		return RefFieldWrite, 0
	case op >= 0x6e && op <= 0x72:
		return RefMethod, "vsdti"[op-0x6e]
	case op >= 0x74 && op <= 0x78:
		return RefMethod, "vsdti"[op-0x74]
	case op == 0xfa || op == 0xfb:
		return RefMethod, 'p'
	case op == 0xfc || op == 0xfd:
		return RefCallSite, 0
	case op == 0xfe:
		return RefMethodHandle, 0
	case op == 0xff:
		return RefProto, 0
	}
	return RefNone, 0
}

// Decode walks the instructions of insns in order and calls fn for each one, payloads
// included. It stops at the end or at a payload that runs past it.
func Decode(insns []uint16, fn func(Insn)) {
	n := uint32(len(insns))
	for at := uint32(0); at < n; {
		u := insns[at]
		op := uint8(u)
		in := Insn{At: at, Op: op}
		if op == 0x00 && u != 0 && u>>8 <= 3 {
			in.Payload = u
			switch u {
			case 0x0100:
				if at+1 < n {
					in.Width = 4 + 2*uint32(insns[at+1])
				}
			case 0x0200:
				if at+1 < n {
					in.Width = 2 + 4*uint32(insns[at+1])
				}
			case 0x0300:
				if at+3 < n {
					ew := uint32(insns[at+1])
					size := uint32(insns[at+2]) | uint32(insns[at+3])<<16
					in.Width = 4 + uint32((uint64(size)*uint64(ew)+1)/2)
				}
			}
			if in.Width == 0 || at+in.Width > n {
				return
			}
		} else {
			in.Width = uint32(widths[op])
			if at+in.Width > n {
				return
			}
			in.Ref, in.Invoke = refOf(op)
			switch op {
			case 0x22:
				in.Reg0 = uint32(u >> 8)
			case 0x70:
				in.Reg0 = uint32(insns[at+2] & 0xf)
			case 0x76:
				in.Reg0 = uint32(insns[at+2])
			}
			switch in.Ref {
			case RefNone:
			default:
				if op == 0x1b { // const-string/jumbo: 32-bit index
					in.Index = uint32(insns[at+1]) | uint32(insns[at+2])<<16
				} else {
					in.Index = uint32(insns[at+1])
				}
			}
		}
		fn(in)
		at += in.Width
	}
}

// OpName returns a short mnemonic of the opcode family, for messages.
func OpName(op uint8, payload uint16) string {
	switch payload {
	case 0x0100:
		return "packed-switch-payload"
	case 0x0200:
		return "sparse-switch-payload"
	case 0x0300:
		return "array-payload"
	}
	switch {
	case op == 0x1a || op == 0x1b:
		return "const-string"
	case op == 0x1c:
		return "const-class"
	case op == 0x1f:
		return "check-cast"
	case op == 0x20:
		return "instance-of"
	case op == 0x22:
		return "new-instance"
	case op == 0x23:
		return "new-array"
	case op == 0x24 || op == 0x25:
		return "filled-new-array"
	case op >= 0x52 && op <= 0x58:
		return "iget"
	case op >= 0x59 && op <= 0x5f:
		return "iput"
	case op >= 0x60 && op <= 0x66:
		return "sget"
	case op >= 0x67 && op <= 0x6d:
		return "sput"
	case op == 0x6e || op == 0x74:
		return "invoke-virtual"
	case op == 0x6f || op == 0x75:
		return "invoke-super"
	case op == 0x70 || op == 0x76:
		return "invoke-direct"
	case op == 0x71 || op == 0x77:
		return "invoke-static"
	case op == 0x72 || op == 0x78:
		return "invoke-interface"
	case op == 0xfa || op == 0xfb:
		return "invoke-polymorphic"
	case op == 0xfc || op == 0xfd:
		return "invoke-custom"
	case op == 0xfe:
		return "const-method-handle"
	case op == 0xff:
		return "const-method-type"
	case op >= 0x01 && op <= 0x09:
		return "move"
	case op >= 0x0a && op <= 0x0c:
		return "move-result"
	case op == 0x0d:
		return "move-exception"
	case op >= 0x0e && op <= 0x11:
		return "return"
	case op >= 0x12 && op <= 0x19:
		return "const"
	case op >= 0x32 && op <= 0x3d:
		return "if"
	case op >= 0x28 && op <= 0x2a:
		return "goto"
	case op == 0x2b || op == 0x2c:
		return "switch"
	case op >= 0x44 && op <= 0x51:
		return "array-access"
	case op == 0x21:
		return "array-length"
	case op == 0x27:
		return "throw"
	case op >= 0x7b && op <= 0xe2:
		return "arithmetic"
	}
	return "insn"
}
