#pragma once

// The script file format, SCR_XXX (Docs/Services/Script.md "File Format").
//
// This header owns every offset, size and code the specification gives for the file, so the
// loader (Core/Services/ScriptLoader.h) and, next, the interpreter cannot disagree about the
// layout. It is device-free on purpose - no flash, no Register, no Log - so the native suite
// (test/native/script_loader_test.cpp) exercises the same code the core runs.
//
// The spec's names are `SCRIPT_REFUSE_*` / `SCRIPT_WARN_*`; here they are `SCR_REFUSE_*` /
// `SCR_WARN_*` because `SCRIPT_*` belongs to the previous format's ScriptDefs.h until that
// service is deleted. The NUMBERS are the spec's, and they are what crosses the wire.
//
// ===== Readings =====
// Where the spec fixes a rule but not a detail, the reading this file implements is marked
// READING and stated once, here, at the point it matters. Everything else is the spec verbatim.
//
// ===== File layout (spec "Script File") =====
//
//   32 B header | library table | entry table | code | data | bindings | desc
//
// Sizes: the library table is 2 B per file id, an entry 4 B, an instruction 4 B (an opcode word
// and a parameter word), a data word 4 B, a binding record 12 B.
//
// The two tables are exclusive by kind, so the layout has one shape: a script states 0 in
// `FunctionCount` and carries no entry table, a library states 0 in `LibraryCount` and carries no
// library table. Either way the header, the tables and the code run together; with an odd
// `LibraryCount` the code lands at 2 mod 4 and the ONE 2-byte round-up lands once, before the
// code. A library's entry table therefore starts at offset 32, directly behind its header, and a
// script's code starts at 32 + its library table rounded up to 4 B. Every part behind the code is
// a whole number of 4-byte units, so nothing follows one of them that needs aligning, and the
// data section starts 4 x InstructionCount bytes after the code's start.
//
// A script has no function-record part at all: a local function is compiled into the body and a
// `Call` carries its instruction index (spec "Function Entries"). The entry table a library
// carries is what a `CallLib` links to, and it is read at load - a loaded slot keeps no copy.

#ifdef USE_SCRIPTS // the previous service's gate; the loader rides with it
#ifndef SCR_FORMAT_H
#define SCR_FORMAT_H

#include <cstdint>
#include <cstring>

#include "Core/Functions/Bootloader.h" // CRC32 (the same helper the image CRC uses)
#include "Core/Functions/MemoryTypes.h" // ValueInfo

// ---- Sizes (spec "File Format") --------------------------------------------
#define SCR_HEADER_SIZE 32
#define SCR_LIBRARY_ENTRY_SIZE 2
// One entry of a library's own table: entry (uint16), in_count (uint8), out_count (uint8).
#define SCR_FUNCTION_SIZE 4
// A `CallLib` carries the library slot in the high 4 bits, so a file names at most 16 libraries
// (spec "Instruction Format", load order steps 2 and 8).
#define SCR_MAX_LIBRARIES 16
#define SCR_LIB_SLOT_SHIFT 12
#define SCR_LIB_INDEX_MASK 0x0FFFu
// One instruction is an opcode word and a parameter word, 2 B each and 4 B together: the file
// sizes the code part as InstructionCount x 4 B, and the RAM copy holds the same two words.
#define SCR_INSTRUCTION_SIZE 4
#define SCR_DATA_WORD_SIZE 4
#define SCR_LINK_DESC_SIZE 8
#define SCR_DESCRIPTION_HASH_SIZE 4

// The stack is a constant of 32 cells, 128 B per loaded script (spec "Stack").
#define SCR_STACK_CELLS 32
// The call stack holds 8 return words; a ninth nested call faults (spec "Stack").
#define SCR_CALL_DEPTH 8

// A file id is 0x000-0xFFF, and slots are 0..MAX_SCRIPTS-1 (spec "Management Commands").
#define SCR_MAX_FILES 4096
#ifndef MAX_SCRIPTS
#define MAX_SCRIPTS 256
#endif
#define SCR_MAX_SLOTS MAX_SCRIPTS

// This target's cell budget: the largest CellCount a load may declare (spec load order step 5,
// "CellCount is above this target's cell budget"). It is a per-target number the spec does not
// give, so it is a build knob here, not a format rule - 4,096 cells is 16 KB for one script's
// cell space, well inside the core's heap and far above any script the rig runs.
#ifndef SCR_CELL_BUDGET
#define SCR_CELL_BUDGET 4096
#endif

// A branch target and a function entry are u16 instruction indices, the loaded body holds at
// most 65,535 instructions, and a constant is a u16 data-word offset - so the LOADED body
// (every linked library appended) must fit those two spaces as well as each file does. A file's
// own InstructionCount is a u16 too, so it cannot exceed 65,535 on its own.
#define SCR_MAX_INSTRUCTIONS 65535u
#define SCR_MAX_DATA_WORDS 65535u

// The distance in bytes between the end of one part and the start of the next part, whose
// start is always 4-byte aligned.
#define SCR_PART_ALIGN 4
inline uint32_t ScrAlign(uint32_t Bytes) { return (Bytes + (SCR_PART_ALIGN - 1u)) & ~(uint32_t)(SCR_PART_ALIGN - 1u); }
inline uint64_t ScrAlign64(uint64_t Bytes) { return (Bytes + (SCR_PART_ALIGN - 1u)) & ~(uint64_t)(SCR_PART_ALIGN - 1u); }

// ---- Properties (spec "Header", the flag table) -----------------------------
#define SCR_PROP_LOAD_ON_BOOT (1u << 0)
#define SCR_PROP_RUN_ON_LOAD (1u << 1)
#define SCR_PROP_FUNCTION_LIBRARY (1u << 2)
// Bit 3 is set by this format; a file without it is the previous instruction format, which is
// refused rather than decoded (spec "Header" and load order step 3).
#define SCR_PROP_ENCODING (1u << 3)
#define SCR_PROP_SLOT_SHIFT 8
#define SCR_PROP_SLOT_MASK 0xFFu

inline bool ScrPropEncoding(uint16_t Properties) { return (Properties & SCR_PROP_ENCODING) != 0; }
inline bool ScrPropRunOnLoad(uint16_t Properties) { return (Properties & SCR_PROP_RUN_ON_LOAD) != 0; }
inline bool ScrPropLibrary(uint16_t Properties) { return (Properties & SCR_PROP_FUNCTION_LIBRARY) != 0; }
inline uint8_t ScrPropSlot(uint16_t Properties) { return (uint8_t)((Properties >> SCR_PROP_SLOT_SHIFT) & SCR_PROP_SLOT_MASK); }

// ---- Refusal and warning codes (spec "Refusal and Fault Codes") -------------
// A refusal is the load result: 0 means the script loaded, anything else names the kind, and the
// result also carries the offending item as a uint16.
#define SCR_REFUSE_NONE 0
#define SCR_REFUSE_ID 1
#define SCR_REFUSE_HEADER 2
#define SCR_REFUSE_ENCODING 3
#define SCR_REFUSE_OCCUPIED 4
#define SCR_REFUSE_STACK 5
#define SCR_REFUSE_LIBRARY 6
#define SCR_REFUSE_TARGET 7
#define SCR_REFUSE_OPERAND 8
#define SCR_REFUSE_CONSTANT 9
#define SCR_REFUSE_CONSTANT_HASH 10
// 11 is reserved: no load produces it.
#define SCR_REFUSE_BINDING 12
#define SCR_REFUSE_BINDING_TYPE 13
#define SCR_REFUSE_MEMORY 14
// 15 names the FIELD half of a binding's resolution apart from code 12's block half, so a refused
// load says which of the three things failed: the block is not registered (12), the block is there
// and has no such field or key (15), or the field's type or length is not the alias's (13). The
// item is the binding record index in all three, which is what the app resolves against its own copy
// of the file (Docs/Services/Script.md "Refusal and Fault Codes"; the code is the card's
// 2026-12-05 rule that a mismatch names which of the three it was).
#define SCR_REFUSE_BINDING_FIELD 15

// Logged at load, and the load proceeds (spec "Refusal and Fault Codes", warning table).
#define SCR_WARN_BODY_CHANGED 0x81

// The item a refusal carries. One uint16 crosses the wire, so the loader fills it with the
// offending thing, by these rules (the spec says "the offending item" without fixing a field):
//   ID 1                 the file id
//   HEADER 2             the file id whose header or part table failed (the main file, or the
//                        library file that failed at load-order step 12)
//   ENCODING 3           the instruction index of the offending instruction; for a file-level
//                        failure (properties bit 3 clear) the file id of the file the failure
//                        belongs to: the one being loaded, or a library it links
//   OCCUPIED 4           the slot
//   STACK 5              the value that failed (StackDepth, CellCount, LocalCellCount, or a
//                        library's StackDepth), or the binding cell index in a range refusal
//   LIBRARY 6            the absent library file id
//   TARGET 7             the branch target, the Call target, a library entry, or the CallLib
//                        parameter word (a pair the named library cannot resolve)
//   OPERAND 8            the cell index, constant offset or slot
//   CONSTANT 9/10        the constant file id
//   BINDING 12/13/15     the binding record index
//   MEMORY 14            the bytes the load asked for, saturated to 0xFFFF
// The rule above is why the record layout below carries these codes and no message: the app
// resolves the item against its own copy of the file.

// ---- The header (spec "Header") ---------------------------------------------
//
//   offset size field
//   0      2    Properties
//   2      2    CellCount
//   4      2    LocalCellCount
//   6      1    StackDepth            1-32
//   7      1    FunctionCount         entries in this file's entry table: a library's own
//                                      functions, 0 in a script
//   8      1    Reserved              0
//   9      1    LibraryCount          files in the library table, 0 in a library, at most 16
//   10     1    BindingCount          records in the binding table
//   11     1    Reserved              0
//   12     2    InstructionCount      this file's own instructions, 4 B each, at most 65,535
//   14     2    Reserved              0
//   16     2    DataCount             data words, 4 B each
//   18     2    ConstantFileId        0xFFFF when the script shares no constant file
//   20     4    DescriptionLength     0 when the description block is absent
//   24     4    ConstantHash          0 when ConstantFileId is 0xFFFF
//   28     4    Reserved              0
struct ScrHeader {
    uint16_t Properties;
    uint16_t CellCount;
    uint16_t LocalCellCount;
    uint8_t StackDepth;
    uint8_t FunctionCount;
    uint8_t Reserved8;
    uint8_t LibraryCount;
    uint8_t BindingCount;
    uint8_t Reserved;
    uint16_t InstructionCount;
    uint16_t Reserved16;
    uint16_t DataCount;
    uint16_t ConstantFileId;
    uint32_t DescriptionLength;
    uint32_t ConstantHash;
    uint32_t Reserved32;
};

inline uint16_t ScrRd16(const uint8_t *P) { return (uint16_t)(P[0] | ((uint16_t)P[1] << 8)); }
inline uint32_t ScrRd32(const uint8_t *P) {
    return (uint32_t)P[0] | ((uint32_t)P[1] << 8) | ((uint32_t)P[2] << 16) | ((uint32_t)P[3] << 24);
}

// Reads the 32-byte header. `P` must point at at least SCR_HEADER_SIZE bytes; the caller checks
// the file's length first (load order step 2), so this never has to.
inline ScrHeader ScrReadHeader(const uint8_t *P) {
    ScrHeader H;
    H.Properties = ScrRd16(P + 0);
    H.CellCount = ScrRd16(P + 2);
    H.LocalCellCount = ScrRd16(P + 4);
    H.StackDepth = P[6];
    H.FunctionCount = P[7];
    H.Reserved8 = P[8];
    H.LibraryCount = P[9];
    H.BindingCount = P[10];
    H.Reserved = P[11];
    H.InstructionCount = ScrRd16(P + 12);
    H.Reserved16 = ScrRd16(P + 14);
    H.DataCount = ScrRd16(P + 16);
    H.ConstantFileId = ScrRd16(P + 18);
    H.DescriptionLength = ScrRd32(P + 20);
    H.ConstantHash = ScrRd32(P + 24);
    H.Reserved32 = ScrRd32(P + 28);
    return H;
}

// The instruction count of a body is the header's own `InstructionCount`: the file counts
// 4-byte instructions, not 16-bit words, so there is no unit to convert.

// ---- The parts (spec "Script File") -----------------------------------------
struct ScrParts {
    uint32_t LibraryOffset;
    uint32_t EntryOffset; // this file's own entry table: a library's functions, absent in a script
    uint32_t CodeOffset;
    uint32_t DataOffset;
    uint32_t BindingOffset;
    uint32_t DescriptionOffset;
    uint32_t End; // one past the last part; anything beyond it is not part of the file
};

// The offsets the spec computes. A header whose counts imply a part past 4 GB cannot describe a
// file, so the arithmetic saturates at 0xFFFFFFFF and the "parts inside the file" check then
// refuses it - no 32-bit multiplication here can wrap into a small, plausible offset.
//
// The entry table belongs to a library and the library table to a script (load order step 2), so
// only one of the two is ever non-empty and the same two sums describe both kinds: a library's
// entries start at 32 behind its header, a script's code starts behind its library table.
inline ScrParts ScrLayout(const ScrHeader &H) {
    const uint64_t Header = SCR_HEADER_SIZE;
    const uint64_t LibraryOffset = Header;
    const uint64_t EntryOffset = LibraryOffset + (uint64_t)H.LibraryCount * SCR_LIBRARY_ENTRY_SIZE;
    const uint64_t CodeOffset = ScrAlign64(EntryOffset + (uint64_t)H.FunctionCount * SCR_FUNCTION_SIZE);
    // Every part behind the code is a whole number of 4-byte units, so the data section needs no
    // alignment of its own: it starts exactly InstructionCount x 4 B after the code's start.
    const uint64_t DataOffset = CodeOffset + (uint64_t)H.InstructionCount * SCR_INSTRUCTION_SIZE;
    const uint64_t BindingOffset = DataOffset + (uint64_t)H.DataCount * SCR_DATA_WORD_SIZE;
    const uint64_t DescriptionOffset = BindingOffset + (uint64_t)H.BindingCount * SCR_LINK_DESC_SIZE;
    const uint64_t End = DescriptionOffset + (uint64_t)H.DescriptionLength;

    ScrParts P;
    P.LibraryOffset = (uint32_t)LibraryOffset;
    P.EntryOffset = (uint32_t)(EntryOffset > 0xFFFFFFFFu ? 0xFFFFFFFFu : EntryOffset);
    P.CodeOffset = (uint32_t)CodeOffset;
    P.DataOffset = (uint32_t)(DataOffset > 0xFFFFFFFFu ? 0xFFFFFFFFu : DataOffset);
    P.BindingOffset = (uint32_t)(BindingOffset > 0xFFFFFFFFu ? 0xFFFFFFFFu : BindingOffset);
    P.DescriptionOffset = (uint32_t)(DescriptionOffset > 0xFFFFFFFFu ? 0xFFFFFFFFu : DescriptionOffset);
    P.End = (uint32_t)(End > 0xFFFFFFFFu ? 0xFFFFFFFFu : End);
    return P;
}

// ---- A library entry (spec "Function Entries") ------------------------------
// entry: the instruction index of the body's first instruction, in the library's own array.
// in_count/out_count: the words the caller pushes and the callee leaves (spec "Function Entries").
// Only a library file carries a table of these; a local function is compiled into the body and a
// `Call` names its first instruction directly.
struct ScrFunction {
    uint16_t Entry;
    uint8_t InCount;  // words the caller pushes before the call
    uint8_t OutCount; // words the callee leaves on the stack
};
static_assert(sizeof(ScrFunction) == SCR_FUNCTION_SIZE, "a library entry is 4 bytes");

inline ScrFunction ScrReadFunction(const uint8_t *P) {
    ScrFunction F;
    F.Entry = ScrRd16(P + 0);
    F.InCount = P[2];
    F.OutCount = P[3];
    return F;
}

// ---- A link description (spec "Binding Record", settled 2026-12-05) --------
// 8 bytes, one per link a file declares:
//
//   0  u16 Block    the block index: type (10 bits) << 6 | instance (6 bits)
//   2  u16 Field    the block table's Field&Key: field (8 bits) << 8 | key (8 bits)
//   4  u16 Offset   byte offset into the field's value - 4 per cell
//   6  u16 Length   the bytes this link covers, 1 .. the field's length
//
// There is no type and no kind byte. The type is the block's own: its ValueInfo answers when the
// link is resolved, so a description cannot state a type the block has moved away from, and a
// length change is the one layout fact a description does state. The instruction says whether it
// reads or writes, so a record does not.
//
// A link is an ADDRESS, not a copy: the loader resolves it once into the slot's address table (one
// pointer per link, 4 B each, per slot and never shared), and an access instruction dereferences
// that pointer. The description outlives resolution for exactly two things:
//   - the load check: the block is registered, the block has the field and key, and the field's
//     value covers [Offset, Offset + Length) - three failures, three codes (12, 15, 13);
//   - re-resolution: when the registry changes, a link whose BLOCK INDEX is in the dynamic range is
//     resolved again (the registry knows its own ranges; a static block's address cannot move), so
//     a description is what lets a dynamic link find its field a second time.
//
// Whether to drop a static link's description after its first resolution is a size trade: 8 B per
// link against a branch in the re-resolve walk. Kept here - a handful of links is not worth the
// branch, and a fault record can then name the block and field of any link.
#define SCR_LINK_SIZE 8
#define SCR_LINK_BLOCK_SHIFT 6
#define SCR_LINK_INSTANCE_MASK 0x3Fu

struct ScrLink {
    uint16_t Block;  // type << 6 | instance
    uint16_t Field;  // (field << 8) | key, the block table's own Field&Key
    uint16_t Offset; // bytes into the field's value
    uint16_t Length; // bytes the link covers
};
static_assert(sizeof(ScrLink) == SCR_LINK_SIZE, "a link description is 8 bytes");

inline ScrLink ScrReadLink(const uint8_t *P) {
    ScrLink L;
    L.Block = ScrRd16(P + 0);
    L.Field = ScrRd16(P + 2);
    L.Offset = ScrRd16(P + 4);
    L.Length = ScrRd16(P + 6);
    return L;
}

inline uint16_t ScrBlockType(uint16_t Block) { return (uint16_t)(Block >> SCR_LINK_BLOCK_SHIFT); }
inline uint8_t ScrBlockInstance(uint16_t Block) { return (uint8_t)(Block & SCR_LINK_INSTANCE_MASK); }
inline uint16_t ScrBlockIndex(uint16_t Type, uint8_t Instance) {
    return (uint16_t)((Type << SCR_LINK_BLOCK_SHIFT) | (Instance & SCR_LINK_INSTANCE_MASK));
}
// The BlockInfo the Register speaks, from a block index and a Field&Key: the BlockInfo's own layout
// is type << 22 | instance << 16 | field << 8 | key, which is exactly (Block << 16) | Field.
inline uint32_t ScrLinkTarget(const ScrLink &L) { return ((uint32_t)L.Block << 16) | L.Field; }
inline uint16_t ScrLinkBlock(uint32_t Target) { return (uint16_t)(Target >> 16); }

// The cells a link covers: cells are 4 bytes, a container has no padding between elements, and a
// Char holds one byte in the low 8 bits of its own cell (spec "Cell Space").
inline uint16_t ScrCellSpan(uint32_t Size) { return (uint16_t)((Size + 3u) / 4u); }
inline uint16_t ScrLinkCells(const ScrLink &L) { return ScrCellSpan(L.Length); }

// ---- The access operand (spec "Instruction Set": ReadField and WriteField) ---
// A read or a write is ONE INSTRUCTION over a link's cells, and the parameter word is the access
// operand:
//
//   bits 15-8   the link's index in this file's table, 0..LinkCount-1
//   bits  7-0   the cells to move, 1..ScrLinkCells(link)
//
// The instruction names a LINK, never a block: the link's description carries the block index, the
// field, the byte offset and the byte length, and the address table carries where that landed. So
// "link, offset, length" is the triple that decides what an access touches, with offset and length
// in the description where they belong - the instruction has 16 bits and a block index alone would
// take 16.
//
// A multi-cell field moves in one instruction, so a 4-cell read followed by a 4-cell write is two
// instructions nothing can interleave: the main loop is cooperative and no other service runs
// between two instructions of one pass. That is what makes a multi-cell write atomic.
//
// An access with no alias declared (`@Panel.Brightness = 100`) is the same instruction: the app
// emits a link for the field it touches, so every access in a file is checked at load and listed in
// the file. Two scripts naming one field is not an error and nothing arbitrates between them.
//
// Stack cost: a read pushes `Cells` and a write pops `Cells`, so the compiler proves `Cells` against
// SCRIPT_STACK_CELLS (32) before it writes the file; a field wider than the stack is a compile-time
// refusal and a file that declares a count past its own StackDepth is refused at load.
#define SCR_ACCESS_SHIFT 8
#define SCR_ACCESS_CELL_MASK 0xFFu
inline uint16_t ScrAccessOperand(uint8_t Link, uint8_t Cells) {
    return (uint16_t)(((uint16_t)Link << SCR_ACCESS_SHIFT) | (Cells & SCR_ACCESS_CELL_MASK));
}
inline uint8_t ScrAccessLink(uint16_t Param) { return (uint8_t)(Param >> SCR_ACCESS_SHIFT); }
inline uint8_t ScrAccessCells(uint16_t Param) { return (uint8_t)(Param & SCR_ACCESS_CELL_MASK); }

// ---- Description block (spec "Description Block") --------------------------
// Offset 0 is the body hash: uint32 over the file's bytes from offset 0 through the last binding
// record, i.e. over [0, BindingOffset + BindingCount x 8). The payload is app-only and opaque
// to the device.
//
// The hash algorithm is OPEN in the spec. This build uses CRC-32/ISO-HDLC - reflected poly
// 0xEDB88320, init 0xFFFFFFFF, final xor 0xFFFFFFFF, which is zlib.crc32's value and the
// firmware's existing CRC (Core/Functions/Bootloader.h, the image CRC). The app must use the
// same: one algorithm for the description hash and the constant-file hash, so a mismatch means
// bytes changed, not that two implementations disagree.

// ---- Instructions (spec "Instruction Set") ---------------------------------
// An opcode is one byte in bits 15-8 of the opcode word; bits 7-0 are 0. The category is in bits
// 7-5 and the instruction number in bits 4-0, so the byte is category << 5 | number. A retired
// or unassigned opcode is refused at load and never executed.
//
// The values below are the spec's "Opcode word" column with the low byte dropped (0x0500 -> 5).
enum ScrOp : uint8_t {
    ScrOpModulo = 0x05, ScrOpMinimum = 0x06, ScrOpMaximum = 0x07,
    ScrOpAbsolute = 0x09, ScrOpLimit = 0x0A, ScrOpTransform = 0x0B,
    ScrOpAdd = 0x0C, ScrOpSubtract = 0x0D, ScrOpMultiply = 0x0E, ScrOpDivide = 0x0F,
    ScrOpPower = 0x10, ScrOpNegate = 0x11,
    ScrOpAddV = 0x12, ScrOpSubV = 0x13, ScrOpMulV = 0x14, ScrOpDivV = 0x15,
    ScrOpMinV = 0x16, ScrOpMaxV = 0x17,

    ScrOpSelect = 0x2C, ScrOpAnd = 0x2D, ScrOpOr = 0x2E, ScrOpXor = 0x2F, ScrOpNot = 0x30,
    ScrOpEqual = 0x31, ScrOpNotEqual = 0x32, ScrOpLess = 0x33, ScrOpLessOrEqual = 0x34,
    ScrOpGreater = 0x35, ScrOpGreaterOrEqual = 0x36,

    ScrOpIf = 0x40, ScrOpWhile = 0x41, ScrOpJump = 0x43, ScrOpCall = 0x44,
    ScrOpReturn = 0x45, ScrOpHalt = 0x46, ScrOpCallLib = 0x47,

    ScrOpDelay = 0x60, ScrOpWaitUntil = 0x61, ScrOpGetTime = 0x62, ScrOpYield = 0x63,

    ScrOpLog = 0x80, ScrOpReadField = 0x81, ScrOpWriteField = 0x82, ScrOpNop = 0x84,
    ScrOpReadFieldForeign = 0x85, ScrOpWriteFieldForeign = 0x86,
    ScrOpLoadScript = 0x87, ScrOpUnloadScript = 0x88,
    ScrOpStart = 0x89, ScrOpStop = 0x8A, ScrOpPause = 0x8B, ScrOpResume = 0x8C,
    ScrOpError = 0x8D, ScrOpReportInfo = 0x8E,
    ScrOpRenderRead = 0x90, ScrOpRenderWrite = 0x91, ScrOpRenderPush = 0x92,
    ScrOpRenderPull = 0x93,

    ScrOpDrop = 0xC0, ScrOpPush = 0xC1, ScrOpStore = 0xC2, ScrOpPushConst = 0xC3,
    ScrOpPushImm = 0xC4, ScrOpCopy = 0xC5, ScrOpPushN = 0xC6, ScrOpPullN = 0xC7,
    ScrOpCopyFromConst = 0xC8,

    ScrOpIntToNumber = 0xE0, ScrOpNumberToInt = 0xE1, ScrOpToBool = 0xE2,
    ScrOpByteGet = 0xE3, ScrOpBytePut = 0xE4
};

// What a parameter word MEANS ("the opcode fixes its space and its width", spec "Instruction
// Format"). The kind decides the load check and the relocation:
//   - a branch target is an instruction index in this body;
//   - a Call target is the callee's instruction index in this body (a local function is compiled
//     into the body, so a Call is patched like a branch, spec "Function Entries");
//   - a library reference is a CallLib pair - library slot in the high 4 bits, function index in
//     the low 12 - which the loader resolves against the library's own entry table and replaces
//     with the instruction index of the entry, so nothing after the load reads a pair;
//   - a cell index is a cell in the body's own space, a constant offset a data-word offset in the
//     body's own data section.
//
// A Count and a Literal carry no space to check: the count is bounded by the stack, and the
// literal is the parameter word sign-extended into a 32-bit cell, so both are in range by
// construction. A cell index and a constant offset that the SCRIPT forms on the stack (the
// source and destination of a Copy, the index of a PushN or PullN, the constant offset under a
// CopyFromConst) are not parameters and are not rebased (spec "Body").
enum ScrParam : uint8_t {
    ScrParamNone = 0,
    ScrParamCount,
    ScrParamLiteral,
    ScrParamBranch,
    ScrParamCall,
    ScrParamLib,
    ScrParamCell,
    ScrParamConst,
    // The access operand (ScriptFile.h, "The access operand"): a binding record index and the cell
    // within its field. ReadField and WriteField carry it, so a block is reached by an id the
    // loader checked, never by a data-word target or an address.
    ScrParamAccess
};

// A CallLib parameter word: the library slot is its high 4 bits and the function index its low 12
// (spec "Instruction Format"). The app emits ScrLibOperand and the loader decodes it; nothing
// else touches the pair's shape.
inline uint8_t ScrLibSlot(uint16_t Param) { return (uint8_t)(Param >> SCR_LIB_SLOT_SHIFT); }
inline uint16_t ScrLibIndex(uint16_t Param) { return (uint16_t)(Param & SCR_LIB_INDEX_MASK); }
inline uint16_t ScrLibOperand(uint8_t Slot, uint16_t Index) {
    return (uint16_t)(((uint16_t)(Slot & 0x0Fu) << SCR_LIB_SLOT_SHIFT) | (Index & SCR_LIB_INDEX_MASK));
}

// The parameter kind of an assigned opcode, or false when the opcode byte is retired, reserved
// or unassigned - which is a load refusal (SCR_REFUSE_ENCODING) and never an execution.
inline bool ScrOpParamKind(uint8_t Op, ScrParam &Kind) {
    switch (Op) {
        case ScrOpModulo: Kind = ScrParamNone; return true;
        case ScrOpMinimum: Kind = ScrParamCount; return true;
        case ScrOpMaximum: Kind = ScrParamCount; return true;
        case ScrOpAbsolute: Kind = ScrParamNone; return true;
        case ScrOpLimit: Kind = ScrParamNone; return true;
        case ScrOpTransform: Kind = ScrParamNone; return true;
        case ScrOpAdd: Kind = ScrParamCount; return true;
        case ScrOpSubtract: Kind = ScrParamCount; return true;
        case ScrOpMultiply: Kind = ScrParamCount; return true;
        case ScrOpDivide: Kind = ScrParamCount; return true;
        case ScrOpPower: Kind = ScrParamNone; return true;
        case ScrOpNegate: Kind = ScrParamNone; return true;
        case ScrOpAddV: Kind = ScrParamCount; return true;
        case ScrOpSubV: Kind = ScrParamCount; return true;
        case ScrOpMulV: Kind = ScrParamCount; return true;
        case ScrOpDivV: Kind = ScrParamCount; return true;
        case ScrOpMinV: Kind = ScrParamCount; return true;
        case ScrOpMaxV: Kind = ScrParamCount; return true;

        case ScrOpSelect: Kind = ScrParamNone; return true;
        case ScrOpAnd: Kind = ScrParamCount; return true;
        case ScrOpOr: Kind = ScrParamCount; return true;
        case ScrOpXor: Kind = ScrParamNone; return true;
        case ScrOpNot: Kind = ScrParamNone; return true;
        case ScrOpEqual: Kind = ScrParamNone; return true;
        case ScrOpNotEqual: Kind = ScrParamNone; return true;
        case ScrOpLess: Kind = ScrParamNone; return true;
        case ScrOpLessOrEqual: Kind = ScrParamNone; return true;
        case ScrOpGreater: Kind = ScrParamNone; return true;
        case ScrOpGreaterOrEqual: Kind = ScrParamNone; return true;

        case ScrOpIf: Kind = ScrParamBranch; return true;
        case ScrOpWhile: Kind = ScrParamBranch; return true;
        case ScrOpJump: Kind = ScrParamBranch; return true;
        case ScrOpCall: Kind = ScrParamCall; return true;
        case ScrOpReturn: Kind = ScrParamNone; return true;
        case ScrOpHalt: Kind = ScrParamNone; return true;
        case ScrOpCallLib: Kind = ScrParamLib; return true;

        case ScrOpDelay: Kind = ScrParamLiteral; return true;
        case ScrOpWaitUntil: Kind = ScrParamBranch; return true;
        case ScrOpGetTime: Kind = ScrParamNone; return true;
        case ScrOpYield: Kind = ScrParamNone; return true;

        case ScrOpLog: Kind = ScrParamNone; return true;
        case ScrOpReadField: Kind = ScrParamAccess; return true;
        case ScrOpWriteField: Kind = ScrParamAccess; return true;
        case ScrOpNop: Kind = ScrParamNone; return true;
        case ScrOpReadFieldForeign: Kind = ScrParamConst; return true;
        case ScrOpWriteFieldForeign: Kind = ScrParamConst; return true;
        case ScrOpLoadScript: Kind = ScrParamNone; return true;
        case ScrOpUnloadScript: Kind = ScrParamNone; return true;
        case ScrOpStart: Kind = ScrParamNone; return true;
        case ScrOpStop: Kind = ScrParamNone; return true;
        case ScrOpPause: Kind = ScrParamNone; return true;
        case ScrOpResume: Kind = ScrParamNone; return true;
        case ScrOpError: Kind = ScrParamLiteral; return true;
        case ScrOpReportInfo: Kind = ScrParamNone; return true;

        // The render editing operations (Script.md, the Service rows 0x9000-0x9300): a read, a
        // write and a pull carry no parameter, and a push carries the instruction's operand-word
        // count. The buffer index, the handle and the word offset are stack cells, not parameters.
        case ScrOpRenderRead: Kind = ScrParamNone; return true;
        case ScrOpRenderWrite: Kind = ScrParamNone; return true;
        case ScrOpRenderPush: Kind = ScrParamCount; return true;
        case ScrOpRenderPull: Kind = ScrParamNone; return true;

        case ScrOpDrop: Kind = ScrParamNone; return true;
        case ScrOpPush: Kind = ScrParamCell; return true;
        case ScrOpStore: Kind = ScrParamCell; return true;
        case ScrOpPushConst: Kind = ScrParamConst; return true;
        case ScrOpPushImm: Kind = ScrParamLiteral; return true;
        case ScrOpCopy: Kind = ScrParamCount; return true;
        case ScrOpPushN: Kind = ScrParamCount; return true;
        case ScrOpPullN: Kind = ScrParamCount; return true;
        case ScrOpCopyFromConst: Kind = ScrParamCount; return true;

        case ScrOpIntToNumber: Kind = ScrParamNone; return true;
        case ScrOpNumberToInt: Kind = ScrParamNone; return true;
        case ScrOpToBool: Kind = ScrParamNone; return true;
        case ScrOpByteGet: Kind = ScrParamNone; return true;
        case ScrOpBytePut: Kind = ScrParamNone; return true;

        default: return false; // retired (0x00-0x04, 0x08, 0x20-0x2B, 0x42, 0x83, 0xA0-0xBF) or unassigned
    }
}

// The opcode byte of an opcode word, and whether that word is well formed: bits 7-0 must be 0.
inline uint8_t ScrOpcodeByte(uint16_t OpcodeWord) { return (uint8_t)(OpcodeWord >> 8); }
inline bool ScrOpcodeWordWellFormed(uint16_t OpcodeWord) { return (OpcodeWord & 0x00FFu) == 0; }

#endif // SCR_FORMAT_H
#endif // USE_SCRIPTS
