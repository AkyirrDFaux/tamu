#pragma once

#ifdef USE_SCRIPTS
#ifndef SCR_LOADER_H
#define SCR_LOADER_H

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>

#include "Core/Services/ScriptFile.h"

// The script loader (Docs/Services/Script.md "Load Order").
//
// A load reads one SCR_XXX file through a byte source, checks it in the spec's order, allocates
// the slot the caller names, copies the body into RAM and links every library body behind this
// file's own. It executes nothing: the interpreter (the next piece) starts at
// `ScrSlotOpcode`/`ScrSlotParam` over the copy this file leaves behind.
//
// The checks are the spec's numbered list, in its order, first failure wins. Each one returns a
// refusal code and the offending item; the item rules are in ScriptFile.h. Nothing is allocated
// before step 14, so a refused load cannot leak, and a slot that was named but refused keeps a
// record carrying the refusal only ("Load-failed" state, no cells, no stack, no words) - which is
// what Management CID 3 reports: Error = the refusal code, Word = the item.
//
// The byte source is an interface, not Storage: the device binds it to the file reader, the
// native suite to an in-RAM table, and neither the checks nor the linker below know the
// difference. `ScrIo.Store` additionally proves a binding against the Register's metadata, which
// is the one check that needs the device.

// ---- What the loader needs from the world -----------------------------------
//
// Size:    false when there is no such file (the spec's "absent"); a present file reports its
//          byte length even when that is shorter than a header.
// Read:    exactly Len bytes at Offset, false on a short read or a backend error.
// Resolve: a LINK's block and Field&Key against the Register: true when the field exists, with its
//          metadata and a pointer to its value (the block's own memory, which the address table
//          keeps). When it is false, `Why` says which half failed - SCR_BIND_NO_BLOCK (the block is
//          not registered) or SCR_BIND_NO_FIELD (it is, and the field or key is not on it) - so the
//          load can say which of the three a mismatch was. A Length the field does not cover is the
//          loader's own check, so it needs no reason here. Null means "links cannot be resolved",
//          and a file that declares links is then refused with SCR_REFUSE_BINDING.
// Warn:    the one load-time warning (SCR_WARN_BODY_CHANGED). Null logs nothing.
// Alloc:   null uses malloc/free; the native suite substitutes a failing allocator to reach
//          SCR_REFUSE_MEMORY.
#define SCR_BIND_OK 0
#define SCR_BIND_NO_BLOCK 1
#define SCR_BIND_NO_FIELD 2

// One link's flags in the slot's LinkFlags table. Writability is not in the description - the
// block's own ValueInfo answers it - so it is recorded where the link resolves.
#define SCR_LINK_WRITABLE 0x01u

struct ScrIo {
    void *Ctx = nullptr;
    bool (*Size)(void *Ctx, uint16_t FileId, uint32_t &Bytes) = nullptr;
    bool (*Read)(void *Ctx, uint16_t FileId, uint32_t Offset, void *Dst, uint32_t Len) = nullptr;
    bool (*ResolveLink)(void *Ctx, uint16_t Block, uint16_t Field, ValueInfo &Meta, uint8_t *&Data,
                        uint8_t &Why) = nullptr;
    void (*Warn)(void *Ctx, uint8_t Code, uint16_t Item) = nullptr;
    void *(*Alloc)(void *Ctx, uint32_t Bytes) = nullptr;
    void (*Free)(void *Ctx, void *Ptr) = nullptr;
};

inline void *ScrMemAlloc(const ScrIo &Io, uint32_t Bytes) {
    if (Io.Alloc) return Io.Alloc(Io.Ctx, Bytes);
    return std::malloc((size_t)Bytes);
}
inline void ScrMemFree(const ScrIo &Io, void *Ptr) {
    if (!Ptr) return;
    if (Io.Free) Io.Free(Io.Ctx, Ptr);
    else std::free(Ptr);
}

// ---- A cached sequential reader --------------------------------------------
// Every check below walks a file's parts in order, so a small cache turns "one read per word"
// into "one read per 64 bytes" without the loader ever holding a whole file. Bulk copies (the
// body, the data section) go straight to the source.
#define SCR_READ_CACHE 64
#define SCR_HASH_CHUNK 64

struct ScrReader {
    const ScrIo *Io = nullptr;
    uint16_t FileId = 0;
    uint32_t Bytes = 0;
    uint32_t CacheOffset = 0;
    uint32_t CacheLen = 0;
    uint8_t Cache[SCR_READ_CACHE];

    bool U8(uint32_t Offset, uint8_t &V) {
        if (!At(Offset, 1)) return false;
        V = Cache[Offset - CacheOffset];
        return true;
    }
    bool U16(uint32_t Offset, uint16_t &V) {
        if (!At(Offset, 2)) return false;
        V = ScrRd16(Cache + (Offset - CacheOffset));
        return true;
    }
    bool U32(uint32_t Offset, uint32_t &V) {
        if (!At(Offset, 4)) return false;
        V = ScrRd32(Cache + (Offset - CacheOffset));
        return true;
    }
    // A bulk read straight from the source: the body, the data section, a whole record table.
    bool Copy(uint32_t Offset, void *Dst, uint32_t Len) {
        if (Len == 0) return true;
        if (Offset >= Bytes || Len > Bytes - Offset) return false;
        return Io->Read(Io->Ctx, FileId, Offset, Dst, Len);
    }

private:
    bool At(uint32_t Offset, uint32_t Len) {
        if (CacheLen && Offset >= CacheOffset && Offset < CacheOffset + CacheLen &&
            Len <= CacheOffset + CacheLen - Offset)
            return true;
        if (Offset >= Bytes) return false;
        uint32_t Chunk = Bytes - Offset;
        if (Chunk > SCR_READ_CACHE) Chunk = SCR_READ_CACHE;
        if (Chunk < Len) return false;
        if (!Io->Read(Io->Ctx, FileId, Offset, Cache, Chunk)) {
            CacheLen = 0;
            return false;
        }
        CacheOffset = Offset;
        CacheLen = Chunk;
        return true;
    }
};

// CRC-32/ISO-HDLC over Len bytes of a file, streamed - the algorithm ScriptFile.h names for both
// the description block's body hash and a constant file's hash.
inline bool ScrHashFile(const ScrIo &Io, uint16_t FileId, uint32_t Len, uint32_t &Hash) {
    uint8_t Buf[SCR_HASH_CHUNK];
    uint32_t Crc = Bootloader::Crc32Start();
    for (uint32_t Off = 0; Off < Len;) {
        uint32_t N = Len - Off;
        if (N > SCR_HASH_CHUNK) N = SCR_HASH_CHUNK;
        if (!Io.Read(Io.Ctx, FileId, Off, Buf, N)) return false;
        Crc = Bootloader::Crc32Update(Crc, Buf, N);
        Off += N;
    }
    Hash = Bootloader::Crc32Finish(Crc);
    return true;
}

// ---- A loaded slot (spec "Loaded Script") ----------------------------------
//
// The cell space, the 32-cell stack, the fault record and the RAM copy of the body: this file's
// instructions, data words and binding records, plus the instructions and data of every linked
// body. Allocated once, here, and never resized or shared - rewriting the stored file under a
// running script cannot reach any of it.
//
// There is no function table in a loaded slot: a `Call` names the callee's instruction index and
// each `CallLib` pair was replaced by one at load, so a call is one jump whichever opcode names
// it (spec "Body", step 14).
//
// The interpreter enters at `Words[2 * Ip]` (opcode) and `Words[2 * Ip + 1]` (parameter), with
// `Ip` an instruction index into the loaded body - see ScrSlotOpcode/ScrSlotParam below.
enum class ScrState : uint8_t {
    Stopped = 0,
    Running = 1,
    Paused = 2,
    Waiting = 3,
    Finished = 4,
    Error = 5,
    ReservedNotReady = 6,
    LoadFailed = 7
};

// No fault: the record's instruction word (spec "Report Record": "a fault outside any
// instruction reports Word = 0xFFFF").
#define SCR_NO_INSTRUCTION 0xFFFFu

// What a Waiting slot is parked on (spec "Waiting"): a Delay's wake time, or a WaitUntil's
// condition. The interpreter owns these; the loader leaves them 0.
#define SCR_WAIT_NONE 0
#define SCR_WAIT_TIME 1
#define SCR_WAIT_CONDITION 2

struct ScrSlot {
    // Identity.
    uint16_t Slot = 0;
    uint16_t FileId = 0;
    uint8_t State = (uint8_t)ScrState::Stopped;
    uint16_t Properties = 0;

    // Sizes: this file's own bodies plus every linked body.
    uint16_t CellCount = 0;
    uint16_t LocalCellCount = 0;
    uint8_t StackDepth = 0;
    uint8_t LibraryCount = 0;
    uint16_t LinkCount = 0;
    uint32_t DataCount = 0;        // data words, own + linked
    uint32_t InstructionCount = 0; // instructions, own + linked

    // The body copy. Null at a load-failed slot. There is no function table: a `Call` names an
    // instruction index and every `CallLib` pair was replaced by one at load (spec "Body").
    uint32_t *Cells = nullptr;      // CellCount cells
    uint32_t *Stack = nullptr;      // SCR_STACK_CELLS cells
    uint16_t *Words = nullptr;      // 2 x InstructionCount words: opcode, parameter, per instruction
    uint32_t *Data = nullptr;       // DataCount data words
    ScrLink *Links = nullptr;       // LinkCount descriptions, this slot's own copy
    // The address table: one resolved pointer per link, 4 B each, this slot's own and never shared
    // (settled 2026-12-05). Null for a link whose block is gone: the next access faults.
    uint8_t **LinkAddr = nullptr;
    // One byte per link: SCR_LINK_WRITABLE when the field the link resolved to is writable. The load
    // refuses a WriteField naming a read-only field (step 11c), so this is the run-time guard for
    // the one thing a load cannot see - a field that became read-only after the slot loaded. It is
    // filled by the same resolution that fills LinkAddr, so it costs 1 B per link and no lookup.
    uint8_t *LinkFlags = nullptr;

    // The fault record. At a load-failed slot FaultCode is the refusal code and FaultIp its item
    // (spec "Report Record": Error and Word). An access fault (SCR_ERR_ACCESS) additionally names
    // the link it ran and the block and field that link described - the record names them, so an
    // app reads a fault without holding the slot's description table. They stay 0 for every other
    // fault, and Start/Stop clear them with the rest of the record.
    uint32_t FaultCode = SCR_REFUSE_NONE;
    uint16_t FaultIp = SCR_NO_INSTRUCTION;
    uint8_t FaultDepth = 0;
    uint8_t FaultLink = 0;
    uint8_t FaultReason = 0;
    uint16_t FaultBlock = 0;
    uint16_t FaultField = 0;

    // The execution cursor, owned by the interpreter.
    uint16_t Ip = 0;
    uint8_t StackTop = 0;
    uint8_t CallDepth = 0;
    uint16_t CallStack[SCR_CALL_DEPTH] = {};
    // What a Waiting slot is parked on: SCR_WAIT_NONE, SCR_WAIT_TIME (Delay) or
    // SCR_WAIT_CONDITION (WaitUntil), and a Delay's wake time.
    uint8_t WaitKind = SCR_WAIT_NONE;
    uint32_t WakeMs = 0;
    // The instructions the last dispatch executed (the budget is 2,048, so a uint16 holds it).
    // A dispatch that faults BUDGET leaves exactly SCR_INSTR_BUDGET here, which is what makes a
    // loop the app failed to yield visible in a report.
    uint16_t Executed = 0;

    // The one allocation the body lives in (null at a load-failed slot).
    void *Block = nullptr;
};

// The opcode byte and the parameter word of instruction `Ip` in the loaded copy.
inline uint8_t ScrSlotOpcode(const ScrSlot &S, uint32_t Ip) { return ScrOpcodeByte(S.Words[2u * Ip]); }
inline uint16_t ScrSlotParam(const ScrSlot &S, uint32_t Ip) { return S.Words[2u * Ip + 1u]; }

// The loaded-script registry: one pointer per SLOT and nothing else, so an empty device pays
// SCR_MAX_SLOTS pointers (1 KB at 256) rather than a record per slot; a slot's record is
// allocated when it is loaded and freed when it is unloaded. A slot that was refused keeps its
// record (state LoadFailed) until an explicit unload clears it, exactly as the state table says.
struct ScrSlotTable {
    ScrSlot *Entry[SCR_MAX_SLOTS] = {};
};

// ---- The load result (spec "Management Commands", CID 1) --------------------
struct ScrResult {
    uint8_t Code = SCR_REFUSE_NONE; // 0 loaded, otherwise SCR_REFUSE_*
    uint16_t Item = 0;              // the offending item, by the rules in ScriptFile.h
    ScrSlot *Slot = nullptr;        // the record the load created (loaded or load-failed)
};

// ---- Body checks ------------------------------------------------------------
// One pass over a body's instruction words, shared by step 8/9/10 of the load order for this
// file and by step 13 for each library: a body is always checked against its OWN spaces (its own
// cell count, its own data count, its own record table, its own instruction count), and the
// linkage below is what adds the bases.
struct ScrBodyError {
    bool Ok = true;
    uint8_t Code = SCR_REFUSE_NONE;
    uint16_t Item = 0;
};

inline ScrBodyError ScrBodyOk() { return ScrBodyError(); }
inline ScrBodyError ScrBodyFail(uint8_t Code, uint16_t Item) {
    ScrBodyError E;
    E.Ok = false;
    E.Code = Code;
    E.Item = Item;
    return E;
}

// Branch targets, Call targets and CallLib slots (load order step 8, and the same for a library
// body at step 13). A branch target and a `Call` target are both instruction indices in this
// body; a `CallLib` pair's slot indexes the library table of the file that owns the body, so a
// library body - which states `LibraryCount` 0 - can carry none. The test's entry table, if any,
// is checked separately (ScrCheckEntries), and a CallLib's function index belongs to that
// library's own count, which is step 13's check.
inline ScrBodyError ScrCheckTargets(ScrReader &R, uint32_t CodeOffset, uint32_t InstrCount,
                                    uint8_t LibraryCount, uint16_t FileId) {
    for (uint32_t i = 0; i < InstrCount; ++i) {
        uint16_t OpWord = 0, Param = 0;
        if (!R.U16(CodeOffset + i * 4u, OpWord) || !R.U16(CodeOffset + i * 4u + 2u, Param))
            return ScrBodyFail(SCR_REFUSE_HEADER, FileId);
        if (!ScrOpcodeWordWellFormed(OpWord)) continue; // an unassigned word is step 9's failure
        ScrParam Kind;
        if (!ScrOpParamKind(ScrOpcodeByte(OpWord), Kind)) continue;
        if (Kind == ScrParamBranch || Kind == ScrParamCall) {
            if (Param >= InstrCount) return ScrBodyFail(SCR_REFUSE_TARGET, Param);
        } else if (Kind == ScrParamLib) {
            if (ScrLibSlot(Param) >= LibraryCount) return ScrBodyFail(SCR_REFUSE_TARGET, Param);
        }
    }
    return ScrBodyOk();
}

// A file's own entry table (spec "Header": "a library's `entry` indexes that library's own
// instruction array, so the loader checks an entry against the array it belongs to"). A library
// carries `FunctionCount` 4-byte entries behind its library table; a script carries none.
inline ScrBodyError ScrCheckEntries(ScrReader &R, uint32_t EntryOffset, uint8_t EntryCount,
                                    uint32_t InstrCount, uint16_t FileId) {
    for (uint8_t i = 0; i < EntryCount; ++i) {
        uint16_t Entry = 0;
        if (!R.U16(EntryOffset + (uint32_t)i * SCR_FUNCTION_SIZE, Entry))
            return ScrBodyFail(SCR_REFUSE_HEADER, FileId);
        if (Entry >= InstrCount) return ScrBodyFail(SCR_REFUSE_TARGET, Entry);
    }
    return ScrBodyOk();
}

// Every `CallLib` in a body that names library `LibSlot` (load order step 13: "every `CallLib`
// into it names a function index below its `FunctionCount`"). The item is the parameter word, so
// the app resolves the pair against its own copy of the file (spec "Refusal and Fault Codes").
inline ScrBodyError ScrCheckLibRefs(ScrReader &R, uint32_t CodeOffset, uint32_t InstrCount,
                                    uint8_t LibSlot, uint8_t LibFunctions, uint16_t FileId) {
    for (uint32_t i = 0; i < InstrCount; ++i) {
        uint16_t OpWord = 0, Param = 0;
        if (!R.U16(CodeOffset + i * 4u, OpWord) || !R.U16(CodeOffset + i * 4u + 2u, Param))
            return ScrBodyFail(SCR_REFUSE_HEADER, FileId);
        if (ScrOpcodeByte(OpWord) != ScrOpCallLib) continue;
        if (ScrLibSlot(Param) != LibSlot) continue;
        if (ScrLibIndex(Param) >= LibFunctions) return ScrBodyFail(SCR_REFUSE_TARGET, Param);
    }
    return ScrBodyOk();
}

// Every instruction decodes (step 9): the opcode word is well formed, the opcode is assigned,
// and a cell index lies inside this body's space. A constant offset is step 10's check, a branch
// or Call target and a CallLib slot were step 8's, and a library entry its table's.
inline ScrBodyError ScrCheckDecode(ScrReader &R, uint32_t CodeOffset, uint32_t InstrCount,
                                   uint16_t CellCount, uint16_t FileId) {
    for (uint32_t i = 0; i < InstrCount; ++i) {
        uint16_t OpWord = 0, Param = 0;
        if (!R.U16(CodeOffset + i * 4u, OpWord) || !R.U16(CodeOffset + i * 4u + 2u, Param))
            return ScrBodyFail(SCR_REFUSE_HEADER, FileId);
        // The item of an encoding refusal is the offending instruction's index in its own body
        // (spec "Refusal and Fault Codes", the item table's row 3).
        if (!ScrOpcodeWordWellFormed(OpWord)) return ScrBodyFail(SCR_REFUSE_ENCODING, (uint16_t)i);
        ScrParam Kind;
        if (!ScrOpParamKind(ScrOpcodeByte(OpWord), Kind))
            return ScrBodyFail(SCR_REFUSE_ENCODING, (uint16_t)i);
        if (Kind == ScrParamCell && Param >= CellCount) return ScrBodyFail(SCR_REFUSE_OPERAND, Param);
    }
    return ScrBodyOk();
}

// Every constant offset is below DataCount (step 10). The instructions whose parameter is a
// constant offset are PushConst and the four field operations; CopyFromConst's offset is formed
// on the stack and is checked at run time (spec "Body").
inline ScrBodyError ScrCheckConsts(ScrReader &R, uint32_t CodeOffset, uint32_t InstrCount,
                                   uint16_t DataCount, uint16_t FileId) {
    for (uint32_t i = 0; i < InstrCount; ++i) {
        uint16_t OpWord = 0, Param = 0;
        if (!R.U16(CodeOffset + i * 4u, OpWord) || !R.U16(CodeOffset + i * 4u + 2u, Param))
            return ScrBodyFail(SCR_REFUSE_HEADER, FileId);
        ScrParam Kind;
        if (!ScrOpParamKind(ScrOpcodeByte(OpWord), Kind)) continue; // step 9 already refused it
        if (Kind == ScrParamConst && Param >= DataCount) return ScrBodyFail(SCR_REFUSE_OPERAND, Param);
    }
    return ScrBodyOk();
}

// ---- Block accesses (the access operand, ScriptFile.h) ----------------------
// Every ReadField and WriteField names a link this file declares and moves between 1 and that
// link's cells, and a read fits its own StackDepth (it pushes Cells values - equality is legal: a
// 32-cell field read at depth 0 needs all 32 cells and none more). A write additionally names a
// link whose field is WRITABLE (code 12, spec's "a write binding names a read-only field"), which
// is the one check that needs the registry rather than the file, so `Io` is passed in. The item is
// the parameter word for the file-local checks and the link index for the writability one, where it
// is the link - not the count - that is wrong.
//
// A library body is checked with LinkCount 0 - a library carries no link table (spec "Body": a
// library that declares binding records is refused), so any access in one names a link that does
// not exist and is refused here.
inline ScrBodyError ScrCheckAccesses(const ScrIo &Io, ScrReader &R, uint32_t CodeOffset,
                                     uint32_t InstrCount, uint32_t LinkOffset, uint16_t LinkCount,
                                     uint8_t StackDepth, uint16_t FileId) {
    // One bit per link whose writability this walk already resolved, so a file that writes the same
    // link many times costs one registry lookup, not one per instruction.
    uint8_t Checked[32] = {};
    for (uint32_t i = 0; i < InstrCount; ++i) {
        uint16_t OpWord = 0, Param = 0;
        if (!R.U16(CodeOffset + i * 4u, OpWord) || !R.U16(CodeOffset + i * 4u + 2u, Param))
            return ScrBodyFail(SCR_REFUSE_HEADER, FileId);
        const uint8_t Op = ScrOpcodeByte(OpWord);
        if (Op != ScrOpReadField && Op != ScrOpWriteField) continue;
        const uint16_t Index = ScrAccessLink(Param);
        const uint8_t Cells = ScrAccessCells(Param);
        if (Index >= LinkCount) return ScrBodyFail(SCR_REFUSE_OPERAND, Param);
        // "count larger than the stack has room for": a count of 0 has nothing to move at all.
        if (Cells == 0 || (uint32_t)Cells > StackDepth) return ScrBodyFail(SCR_REFUSE_OPERAND, Param);
        uint8_t Buf[SCR_LINK_DESC_SIZE];
        if (!R.Copy(LinkOffset + (uint32_t)Index * SCR_LINK_DESC_SIZE, Buf, SCR_LINK_DESC_SIZE))
            return ScrBodyFail(SCR_REFUSE_HEADER, FileId);
        const ScrLink L = ScrReadLink(Buf);
        // "count larger than the field's declared length": the length the link declares, which the
        // registry agreed with at step 11.
        if (Cells > ScrLinkCells(L)) return ScrBodyFail(SCR_REFUSE_OPERAND, Param);
        // A write binds a writable field (code 12). Step 11 proved the link resolves, so a failure
        // here is the file naming a link the load already refused; the read-only field is the case
        // that matters, and it is the alias (the link index) that is wrong.
        if (Op == ScrOpWriteField) {
            const uint8_t Bit = (uint8_t)(1u << (Index & 7u));
            if (!(Checked[Index >> 3] & Bit)) {
                ValueInfo Meta;
                uint8_t *Data = nullptr;
                uint8_t Why = SCR_BIND_OK;
                if (!Io.ResolveLink || !Io.ResolveLink(Io.Ctx, L.Block, L.Field, Meta, Data, Why) ||
                    ValueIsReadOnly(Meta))
                    return ScrBodyFail(SCR_REFUSE_BINDING, Index);
                Checked[Index >> 3] |= Bit;
            }
        }
    }
    return ScrBodyOk();
}

// ---- The library link (spec "Body", "A library body is linked, not copied") --
// Every reference a parameter carries is rebased on the appended range: a branch target or a
// `Call` target by the instruction base, a cell index by the cell base, and a constant offset by
// the data base. An address the body forms on the stack (Copy, PushN, PullN, CopyFromConst) is a
// cell value, not a parameter, and is not rebased - the app writes those against the whole
// loaded cell space. A `CallLib` pair is not an address at all: it is resolved, not rebased, and
// the resolution happens once every library's base is known (SCR_LINK_RESOLVE below).
inline void ScrRelocate(uint16_t *Words, uint32_t FirstInstr, uint32_t Count, uint16_t InstrBase,
                        uint16_t DataBase, uint16_t CellBase) {
    for (uint32_t i = 0; i < Count; ++i) {
        const uint32_t Word = 2u * (FirstInstr + i);
        ScrParam Kind;
        if (!ScrOpParamKind(ScrOpcodeByte(Words[Word]), Kind)) continue; // refused at load
        uint16_t &Param = Words[Word + 1u];
        switch (Kind) {
            case ScrParamBranch:
            case ScrParamCall: Param = (uint16_t)(Param + InstrBase); break;
            case ScrParamCell: Param = (uint16_t)(Param + CellBase); break;
            case ScrParamConst: Param = (uint16_t)(Param + DataBase); break;
            default: break; // a count, a literal or a CallLib pair moves unchanged
        }
    }
}

// ---- Resolving a link --------------------------------------------------------
// The address a link names: the field's value plus the link's byte offset, or null when the block or
// the field is gone, the field has no value, or the field no longer covers the link's length. Null is
// what an access turns into an SCR_ERR_ACCESS fault, so a link that lost its field is never read or
// written at a stale address.
inline uint8_t *ScrLinkResolve(const ScrIo &Io, const ScrLink &L, bool *Writable = nullptr) {
    if (Writable) *Writable = false;
    if (!Io.ResolveLink) return nullptr;
    ValueInfo Meta;
    uint8_t *Data = nullptr;
    uint8_t Why = SCR_BIND_OK;
    if (!Io.ResolveLink(Io.Ctx, L.Block, L.Field, Meta, Data, Why)) return nullptr;
    if (!Data || !ValueReadable(Meta)) return nullptr;
    if ((uint32_t)L.Offset + (uint32_t)L.Length > (uint32_t)Meta.Size) return nullptr;
    // Writability is the field's own, so it is recorded at the same moment the address is: a field
    // that became read-only since the load is what the interpreter's write guard refuses.
    if (Writable) *Writable = !ValueIsReadOnly(Meta);
    return Data + L.Offset;
}

// ---- The load ---------------------------------------------------------------
// Create the record a refusal leaves behind: the slot's entry, state LoadFailed, the refusal in
// its fault record. Null when the record itself cannot be allocated - the refusal is still
// returned, it is just not stored.
inline ScrSlot *ScrSlotRecordNew(const ScrIo &Io) {
    ScrSlot *S = (ScrSlot *)ScrMemAlloc(Io, sizeof(ScrSlot));
    if (S) *S = ScrSlot();
    return S;
}

inline ScrResult ScrRefused(const ScrIo &Io, ScrSlotTable &Slots, uint16_t FileId, uint16_t Slot,
                            uint8_t Code, uint16_t Item) {
    ScrResult R;
    R.Code = Code;
    R.Item = Item;
    if (Slot < SCR_MAX_SLOTS && Slots.Entry[Slot] == nullptr) {
        ScrSlot *S = ScrSlotRecordNew(Io);
        if (S) {
            S->Slot = Slot;
            S->FileId = FileId;
            S->State = (uint8_t)ScrState::LoadFailed;
            S->FaultCode = Code;
            S->FaultIp = Item;
            Slots.Entry[Slot] = S;
            R.Slot = S;
        }
    }
    return R;
}

inline void ScrSlotBodyFree(const ScrIo &Io, ScrSlot &S) {
    ScrMemFree(Io, S.Block);
    S.Block = nullptr;
    S.Cells = nullptr;
    S.Stack = nullptr;
    S.Words = nullptr;
    S.Data = nullptr;
    S.Links = nullptr;
    S.LinkAddr = nullptr;
    S.LinkFlags = nullptr;
}

// A present file's header and part table, or false when it is absent, too short for a header, or
// declares a part outside itself. Used for a library at steps 12 and 13, where all three are the
// same refusal (SCR_REFUSE_HEADER).
inline bool ScrReadFileHeader(const ScrIo &Io, uint16_t FileId, ScrHeader &H, ScrParts &P, uint32_t &Bytes) {
    if (!Io.Size(Io.Ctx, FileId, Bytes) || Bytes < SCR_HEADER_SIZE) return false;
    uint8_t Buf[SCR_HEADER_SIZE];
    if (!Io.Read(Io.Ctx, FileId, 0, Buf, SCR_HEADER_SIZE)) return false;
    H = ScrReadHeader(Buf);
    P = ScrLayout(H);
    return P.End <= Bytes;
}

inline ScrResult ScrLoad(const ScrIo &Io, ScrSlotTable &Slots, uint16_t FileId, uint16_t Slot) {
    auto Refuse = [&](uint8_t Code, uint16_t Item) {
        return ScrRefused(Io, Slots, FileId, Slot, Code, Item);
    };

    // 1. The file id is inside the file table and the file is present.
    uint32_t FileBytes = 0;
    if (FileId >= SCR_MAX_FILES || !Io.Size || !Io.Read || !Io.Size(Io.Ctx, FileId, FileBytes))
        return Refuse(SCR_REFUSE_ID, FileId);

    // 2. The header is complete and the parts its counts imply are inside the file.
    if (FileBytes < SCR_HEADER_SIZE) return Refuse(SCR_REFUSE_HEADER, FileId);
    uint8_t HeaderBytes[SCR_HEADER_SIZE];
    if (!Io.Read(Io.Ctx, FileId, 0, HeaderBytes, SCR_HEADER_SIZE)) return Refuse(SCR_REFUSE_HEADER, FileId);
    const ScrHeader H = ScrReadHeader(HeaderBytes);
    const ScrParts P = ScrLayout(H);
    if (P.End > FileBytes) return Refuse(SCR_REFUSE_HEADER, FileId);
    // READING: the header's three Reserved fields carry 0 (spec "Header"). A file that disagrees
    // with its own table is inconsistent, and consistency is what this step refuses.
    if (H.Reserved8 != 0 || H.Reserved != 0 || H.Reserved16 != 0 || H.Reserved32 != 0)
        return Refuse(SCR_REFUSE_HEADER, FileId);
    // READING: the description block starts with its 4-byte hash, so a length of 1-3 cannot be a
    // description block ("Absent when the length is 0", spec "Script File").
    if (H.DescriptionLength != 0 && H.DescriptionLength < SCR_DESCRIPTION_HASH_SIZE)
        return Refuse(SCR_REFUSE_HEADER, FileId);
    // READING: "its counts fit its kind: a script states 0 in `FunctionCount`, a library states 0
    // in `LibraryCount`, and no file names more than 16 libraries" (load order step 2). The entry
    // table belongs to a library and the library table to a script, so one of the two is empty and
    // the file's layout has exactly the shape ScrLayout computes for it.
    if (H.LibraryCount > SCR_MAX_LIBRARIES) return Refuse(SCR_REFUSE_HEADER, FileId);
    if (ScrPropLibrary(H.Properties) ? (H.LibraryCount != 0) : (H.FunctionCount != 0))
        return Refuse(SCR_REFUSE_HEADER, FileId);

    // 3. Properties bit 3 is set: a previous-format file is refused rather than decoded.
    if (!ScrPropEncoding(H.Properties)) return Refuse(SCR_REFUSE_ENCODING, FileId);

    // 4. The named slot is free. A slot outside the slot space is an argument outside its space
    //    (CID 1's own refusal, SCR_REFUSE_OPERAND), and it does not create a slot record.
    if (Slot >= SCR_MAX_SLOTS) return Refuse(SCR_REFUSE_OPERAND, Slot);
    if (Slots.Entry[Slot] != nullptr) {
        ScrResult R;
        R.Code = SCR_REFUSE_OCCUPIED;
        R.Item = Slot;
        return R; // the occupant is not disturbed
    }

    // 5. CellCount and StackDepth fit this target, and LocalCellCount fits inside CellCount.
    if (H.StackDepth < 1 || H.StackDepth > SCR_STACK_CELLS) return Refuse(SCR_REFUSE_STACK, H.StackDepth);
    if (H.CellCount > SCR_CELL_BUDGET) return Refuse(SCR_REFUSE_STACK, H.CellCount);
    if (H.LocalCellCount > H.CellCount) return Refuse(SCR_REFUSE_STACK, H.LocalCellCount);

    ScrReader R;
    R.Io = &Io;
    R.FileId = FileId;
    R.Bytes = FileBytes;

    // 6. Every library file in the table is present.
    for (uint8_t i = 0; i < H.LibraryCount; ++i) {
        uint16_t LibId = 0;
        if (!R.U16(P.LibraryOffset + (uint32_t)i * SCR_LIBRARY_ENTRY_SIZE, LibId))
            return Refuse(SCR_REFUSE_HEADER, FileId);
        uint32_t LibBytes = 0;
        if (!Io.Size(Io.Ctx, LibId, LibBytes)) return Refuse(SCR_REFUSE_LIBRARY, LibId);
    }

    // 7. The constant file is present and hashes to ConstantHash. 0xFFFF shares none.
    if (H.ConstantFileId != 0xFFFF) {
        uint32_t ConstBytes = 0;
        if (!Io.Size(Io.Ctx, H.ConstantFileId, ConstBytes)) return Refuse(SCR_REFUSE_CONSTANT, H.ConstantFileId);
        uint32_t Hash = 0;
        if (!ScrHashFile(Io, H.ConstantFileId, ConstBytes, Hash)) return Refuse(SCR_REFUSE_CONSTANT, H.ConstantFileId);
        if (Hash != H.ConstantHash) return Refuse(SCR_REFUSE_CONSTANT_HASH, H.ConstantFileId);
    }

    // 8. Every branch target, every Call target and every CallLib slot lies inside its space; a
    //    Call target is the callee's instruction index, checked like a branch's (spec "Function
    //    Entries": a local function is compiled into the body). A library this file names is
    //    checked at step 12, and the entry its table holds at step 13.
    const uint32_t InstrCount = H.InstructionCount;
    ScrBodyError E = ScrCheckTargets(R, P.CodeOffset, InstrCount, H.LibraryCount, FileId);
    if (!E.Ok) return Refuse(E.Code, E.Item);
    // The entry table of this file, when it is a library - "a library's `entry` indexes that
    // library's own instruction array, so the loader checks an entry against the array it belongs
    // to" (spec "Header"). A script states FunctionCount 0, so this loop is empty for one.
    E = ScrCheckEntries(R, P.EntryOffset, H.FunctionCount, InstrCount, FileId);
    if (!E.Ok) return Refuse(E.Code, E.Item);

    // 9. Every instruction decodes: its opcode is assigned and its parameter lies inside its
    //    space. The count itself needs no check: it is a uint16, so it is a whole number of
    //    instructions and at most 65,535 by the width of the field.
    E = ScrCheckDecode(R, P.CodeOffset, InstrCount, H.LocalCellCount, FileId);
    if (!E.Ok) return Refuse(E.Code, E.Item);

    // 10. Every constant offset is below DataCount.
    E = ScrCheckConsts(R, P.CodeOffset, InstrCount, H.DataCount, FileId);
    if (!E.Ok) return Refuse(E.Code, E.Item);

    // 11. Every link resolves: the block is registered (12), the block has the field and key (15),
    //     and the field's value covers [Offset, Offset + Length) (13). The type is not in the
    //     description - the block's own ValueInfo is the type - so the third check is the layout:
    //     a link that reaches past its field is a length mismatch, not a missing field.
    //
    //     The item is the link's index in all three, which is what the app resolves against its own
    //     copy of the file (Docs/Services/Script.md "Refusal and Fault Codes"; the split of 12 from
    //     15 is the card's 2026-12-05 rule that a mismatch names which of the three it was).
    for (uint16_t i = 0; i < H.BindingCount; ++i) {
        uint8_t Buf[SCR_LINK_DESC_SIZE];
        if (!R.Copy(P.BindingOffset + (uint32_t)i * SCR_LINK_DESC_SIZE, Buf, SCR_LINK_DESC_SIZE))
            return Refuse(SCR_REFUSE_HEADER, FileId);
        const ScrLink L = ScrReadLink(Buf);
        if (L.Length == 0) return Refuse(SCR_REFUSE_BINDING_TYPE, (uint16_t)i);
        ValueInfo Meta;
        uint8_t *Data = nullptr;
        uint8_t Why = SCR_BIND_OK;
        if (!Io.ResolveLink || !Io.ResolveLink(Io.Ctx, L.Block, L.Field, Meta, Data, Why)) {
            // Which of the three failed, by code: the block is not registered (12), the block is
            // there and the field or key is not on it (15). The item is the link's index either way.
            return Refuse(Why == SCR_BIND_NO_FIELD ? SCR_REFUSE_BINDING_FIELD : SCR_REFUSE_BINDING,
                          (uint16_t)i);
        }
        if (!Data || !ValueReadable(Meta) ||
            (uint32_t)L.Offset + (uint32_t)L.Length > (uint32_t)Meta.Size)
            return Refuse(SCR_REFUSE_BINDING_TYPE, (uint16_t)i);
    }

    // 11b. Every access instruction names a link this file declares and moves between 1 and that
    //      link's cells, and a WRITE names a link whose field is writable (code 12). This is step
    //      9's "its parameter lies inside its space" for the one parameter that is a link index, and
    //      it needs the table step 11 just walked.
    E = ScrCheckAccesses(Io, R, P.CodeOffset, InstrCount, P.BindingOffset, H.BindingCount, H.StackDepth,
                         FileId);
    if (!E.Ok) return Refuse(E.Code, E.Item);

    // 12. Every library's header is complete, its parts are inside it, its own StackDepth does
    //     not exceed the calling file's, and its cells fit.
    //
    //     The header's one relation is the cell one - CellCount = LocalCellCount + the sum of the
    //     libraries' CellCounts - checked here, at the end, because that is where the sum exists.
    //     There is no function-count relation any more: a caller states no count of a file it does
    //     not own, so `CallLib` names a slot and an index the loader resolves against the callee's
    //     own table (spec "Header"). Libraries do not link further libraries (READING: one level
    //     of linking), so a library states LibraryCount 0, and it carries no binding records.
    uint32_t CellSum = H.LocalCellCount;
    uint32_t DataSum = H.DataCount;
    uint32_t InstrSum = H.InstructionCount;
    // Each library's own function count and entry-table offset, for step 13's CallLib check and
    // step 14's resolution.
    uint8_t LibFunctionCount[SCR_MAX_LIBRARIES] = {};
    uint32_t LibEntryOffset[SCR_MAX_LIBRARIES] = {};
    for (uint8_t i = 0; i < H.LibraryCount; ++i) {
        uint16_t LibId = 0;
        if (!R.U16(P.LibraryOffset + (uint32_t)i * SCR_LIBRARY_ENTRY_SIZE, LibId))
            return Refuse(SCR_REFUSE_HEADER, FileId);
        ScrHeader LH;
        ScrParts LP;
        uint32_t LibBytes = 0;
        if (!ScrReadFileHeader(Io, LibId, LH, LP, LibBytes)) return Refuse(SCR_REFUSE_HEADER, LibId);
        // READING: a library's header is a header, so the same two rules step 2 applies to this
        // file apply to it (spec "Header": a header whose Reserved is not 0, or whose
        // DescriptionLength is 1-3, is refused with SCRIPT_REFUSE_HEADER). Its file id is the item,
        // as it is for every other refusal raised while reading that library's header.
        if (LH.Reserved8 != 0 || LH.Reserved != 0 || LH.Reserved16 != 0 || LH.Reserved32 != 0)
            return Refuse(SCR_REFUSE_HEADER, LibId);
        if (LH.DescriptionLength != 0 && LH.DescriptionLength < SCR_DESCRIPTION_HASH_SIZE)
            return Refuse(SCR_REFUSE_HEADER, LibId);
        if (!ScrPropEncoding(LH.Properties)) return Refuse(SCR_REFUSE_ENCODING, LibId);
        if (LH.StackDepth < 1 || LH.StackDepth > H.StackDepth) return Refuse(SCR_REFUSE_STACK, LH.StackDepth);
        if (LH.LocalCellCount > LH.CellCount) return Refuse(SCR_REFUSE_STACK, LH.LocalCellCount);
        if (LH.LibraryCount != 0) return Refuse(SCR_REFUSE_HEADER, LibId);
        // READING: a linked body carries no binding records. A binding mirrors a block field into
        // cells, which is a script's I/O and not a function's, and the header has no
        // LocalBindingCount - so this file's binding table is the whole table, and a library that
        // declares bindings would have them dropped rather than linked. Refused, not ignored.
        if (LH.BindingCount != 0) return Refuse(SCR_REFUSE_HEADER, LibId);
        LibFunctionCount[i] = LH.FunctionCount;
        LibEntryOffset[i] = LP.EntryOffset;
        CellSum += LH.CellCount;
        DataSum += LH.DataCount;
        InstrSum += LH.InstructionCount;
        if (CellSum > H.CellCount) return Refuse(SCR_REFUSE_STACK, H.CellCount);
    }
    if (CellSum != H.CellCount) return Refuse(SCR_REFUSE_STACK, H.CellCount);

    // 13. Every library passes the body checks before it is appended, against its own spaces, and
    //     every CallLib this file makes into it names a function index below its own
    //     FunctionCount: a pair that library cannot resolve is a TARGET refusal whose item is the
    //     parameter word (spec "Body", load order step 13).
    for (uint8_t i = 0; i < H.LibraryCount; ++i) {
        uint16_t LibId = 0;
        if (!R.U16(P.LibraryOffset + (uint32_t)i * SCR_LIBRARY_ENTRY_SIZE, LibId))
            return Refuse(SCR_REFUSE_HEADER, FileId);
        ScrHeader LH;
        ScrParts LP;
        uint32_t LibBytes = 0;
        if (!ScrReadFileHeader(Io, LibId, LH, LP, LibBytes)) return Refuse(SCR_REFUSE_HEADER, LibId);
        ScrReader LR;
        LR.Io = &Io;
        LR.FileId = LibId;
        LR.Bytes = LibBytes;
        const uint32_t LibInstrCount = LH.InstructionCount;
        E = ScrCheckEntries(LR, LP.EntryOffset, LH.FunctionCount, LibInstrCount, LibId);
        if (!E.Ok) return Refuse(E.Code, E.Item);
        E = ScrCheckTargets(LR, LP.CodeOffset, LibInstrCount, LH.LibraryCount, LibId);
        if (!E.Ok) return Refuse(E.Code, E.Item);
        E = ScrCheckDecode(LR, LP.CodeOffset, LibInstrCount, LH.LocalCellCount, LibId);
        if (!E.Ok) return Refuse(E.Code, E.Item);
        E = ScrCheckConsts(LR, LP.CodeOffset, LibInstrCount, LH.DataCount, LibId);
        if (!E.Ok) return Refuse(E.Code, E.Item);
        // A library carries no binding table (it states BindingCount 0, refused at step 12 when it
        // does not), so an access in its body names a record that does not exist: OPERAND.
        E = ScrCheckAccesses(Io, LR, LP.CodeOffset, LibInstrCount, 0, 0, LH.StackDepth, LibId);
        if (!E.Ok) return Refuse(E.Code, E.Item);
        E = ScrCheckLibRefs(R, P.CodeOffset, InstrCount, i, LibFunctionCount[i], FileId);
        if (!E.Ok) return Refuse(E.Code, E.Item);
    }

    // 14. The cells, the stack, the word copy and the data copy are allocated, the body is
    //     copied, the linked bodies are appended and rebased.
    //
    //     The appended bodies share this file's address spaces, and a branch target, a cell
    //     index and a constant offset are all u16 - so the COMBINED body must fit what one body
    //     fits. A file and its libraries that together exceed those spaces cannot be represented
    //     in the loaded copy and are refused as unallocatable.
    const uint32_t LoadedInstr = InstrSum;
    if (LoadedInstr > SCR_MAX_INSTRUCTIONS || DataSum > SCR_MAX_DATA_WORDS)
        return Refuse(SCR_REFUSE_MEMORY, 0xFFFF);

    const uint32_t CellBytes = (uint32_t)H.CellCount * 4u;
    const uint32_t StackBytes = (uint32_t)SCR_STACK_CELLS * 4u;
    const uint32_t CodeBytes = InstrSum * SCR_INSTRUCTION_SIZE;
    const uint32_t DataBytes = DataSum * SCR_DATA_WORD_SIZE;
    const uint32_t LinkBytes = (uint32_t)H.BindingCount * SCR_LINK_DESC_SIZE;
    // The address table: one pointer per link, resident for the slot's whole life (settled
    // 2026-12-05: "one resolved pointer per link, 4 B each, always resident", per slot, never
    // shared).
    const uint32_t AddrBytes = (uint32_t)H.BindingCount * sizeof(void *);
    // One flag byte per link, filled by the same resolution: writability is the field's own, and the
    // write guard reads it without a lookup (SCR_LINK_WRITABLE).
    const uint32_t FlagBytes = (uint32_t)H.BindingCount;
    const uint32_t TotalBytes = CellBytes + StackBytes + CodeBytes + DataBytes + LinkBytes + AddrBytes + FlagBytes;

    void *Block = ScrMemAlloc(Io, TotalBytes);
    if (!Block) return Refuse(SCR_REFUSE_MEMORY, TotalBytes > 0xFFFFu ? 0xFFFFu : (uint16_t)TotalBytes);
    ScrSlot *S = ScrSlotRecordNew(Io);
    if (!S) {
        ScrMemFree(Io, Block);
        return Refuse(SCR_REFUSE_MEMORY, TotalBytes > 0xFFFFu ? 0xFFFFu : (uint16_t)TotalBytes);
    }

    uint8_t *Cursor = (uint8_t *)Block;
    S->Cells = (uint32_t *)Cursor;
    Cursor += CellBytes;
    S->Stack = (uint32_t *)Cursor;
    Cursor += StackBytes;
    S->Words = (uint16_t *)Cursor;
    Cursor += CodeBytes;
    S->Data = (uint32_t *)Cursor;
    Cursor += DataBytes;
    S->Links = (ScrLink *)Cursor;
    Cursor += LinkBytes;
    S->LinkAddr = (uint8_t **)Cursor;
    Cursor += AddrBytes;
    S->LinkFlags = Cursor;
    S->Block = Block;

    S->Slot = Slot;
    S->FileId = FileId;
    S->Properties = H.Properties;
    S->CellCount = H.CellCount;
    S->LocalCellCount = H.LocalCellCount;
    S->StackDepth = H.StackDepth;
    S->LibraryCount = H.LibraryCount;
    S->LinkCount = H.BindingCount;
    S->DataCount = DataSum;
    S->InstructionCount = LoadedInstr;
    S->FaultCode = SCR_REFUSE_NONE;
    S->FaultIp = SCR_NO_INSTRUCTION;
    S->FaultDepth = 0;

    memset(S->Cells, 0, CellBytes);
    memset(S->Stack, 0, StackBytes);
    memset(S->LinkAddr, 0, AddrBytes);
    if (FlagBytes) memset(S->LinkFlags, 0, FlagBytes);

    bool Copied = R.Copy(P.CodeOffset, S->Words, H.InstructionCount * SCR_INSTRUCTION_SIZE) &&
                  R.Copy(P.DataOffset, S->Data, (uint32_t)H.DataCount * SCR_DATA_WORD_SIZE) &&
                  R.Copy(P.BindingOffset, S->Links, LinkBytes);

    uint32_t InstrBase = InstrCount;
    uint32_t DataBase = H.DataCount;
    uint32_t CellBase = H.LocalCellCount;
    // Where each linked body starts in the loaded instruction array, for the CallLib resolution
    // below; the value is the library's slot in this file's library table.
    uint16_t LibBase[SCR_MAX_LIBRARIES] = {};

    for (uint8_t i = 0; Copied && i < H.LibraryCount; ++i) {
        uint16_t LibId = 0;
        ScrHeader LH;
        ScrParts LP;
        uint32_t LibBytes = 0;
        if (!R.U16(P.LibraryOffset + (uint32_t)i * SCR_LIBRARY_ENTRY_SIZE, LibId) ||
            !ScrReadFileHeader(Io, LibId, LH, LP, LibBytes)) {
            Copied = false;
            break;
        }
        const uint32_t LibInstr = LH.InstructionCount;
        LibBase[i] = (uint16_t)InstrBase;
        // The library's own file, for its code and its data.
        ScrReader LR;
        LR.Io = &Io;
        LR.FileId = LibId;
        LR.Bytes = LibBytes;
        // The library's code, behind this file's own. `InstrBase` is the instruction offset the
        // appended body starts at, and an instruction is 4 B in the copy as it is in the file.
        Copied = LR.Copy(LP.CodeOffset, (uint8_t *)S->Words + (size_t)InstrBase * SCR_INSTRUCTION_SIZE,
                         LH.InstructionCount * SCR_INSTRUCTION_SIZE);
        if (!Copied) break;
        // Rebase the appended range: branch targets, Call targets, cell indices and constant
        // offsets. Its CallLib pairs (refused at step 13, since a library names no library) and
        // its entry table are not addresses in this copy.
        ScrRelocate(S->Words, InstrBase, LibInstr, (uint16_t)InstrBase, (uint16_t)DataBase,
                    (uint16_t)CellBase);
        // Its data, behind this file's own.
        Copied = LR.Copy(LP.DataOffset, (uint8_t *)S->Data + (size_t)DataBase * SCR_DATA_WORD_SIZE,
                         LH.DataCount * SCR_DATA_WORD_SIZE);
        if (!Copied) break;
        InstrBase += LibInstr;
        DataBase += LH.DataCount;
        CellBase += LH.CellCount;
    }

    if (!Copied) {
        ScrSlotBodyFree(Io, *S);
        *S = ScrSlot();
        S->Slot = Slot;
        S->FileId = FileId;
        S->State = (uint8_t)ScrState::LoadFailed;
        S->FaultCode = SCR_REFUSE_HEADER;
        S->FaultIp = FileId;
        Slots.Entry[Slot] = S;
        ScrResult R2;
        R2.Code = SCR_REFUSE_HEADER;
        R2.Item = FileId;
        R2.Slot = S;
        return R2;
    }

    // Each CallLib pair in this file's own body is replaced by the instruction index of the entry
    // the named library's own table holds, at that library's instruction base: "the loader then
    // replaces the pair with the instruction index of the resolved entry, so the call costs one
    // jump whichever opcode names it" (spec "Instruction Set"; "Body", step 14). Nothing after
    // this point reads a pair, and no body keeps a function table. The pairs were checked at
    // steps 8 and 13, so every slot and index here resolves.
    for (uint32_t i = 0; i < InstrCount; ++i) {
        if (ScrOpcodeByte(S->Words[2u * i]) != ScrOpCallLib) continue;
        const uint16_t Pair = S->Words[2u * i + 1u];
        const uint8_t LibSlot = ScrLibSlot(Pair);
        if (LibSlot >= H.LibraryCount) continue; // refused at step 8
        uint16_t LibId = 0;
        if (!R.U16(P.LibraryOffset + (uint32_t)LibSlot * SCR_LIBRARY_ENTRY_SIZE, LibId)) continue;
        ScrReader LR;
        LR.Io = &Io;
        LR.FileId = LibId;
        // The entry is read from the LIBRARY's file, at the table offset step 12 recorded for it.
        uint8_t EntryBytes[SCR_FUNCTION_SIZE];
        if (!Io.Size(Io.Ctx, LibId, LR.Bytes)) continue; // refused at step 6
        if (!LR.Copy(LibEntryOffset[LibSlot] + (uint32_t)ScrLibIndex(Pair) * SCR_FUNCTION_SIZE, EntryBytes,
                     SCR_FUNCTION_SIZE))
            continue; // refused at step 13
        S->Words[2u * i + 1u] = (uint16_t)(LibBase[LibSlot] + ScrReadFunction(EntryBytes).Entry);
    }

    // The address table is filled once, here: every link resolves to the address of its field's
    // value plus the link's own byte offset, and the same resolution records whether that field is
    // writable. A static block's address cannot move; a dynamic one's is resolved again when the
    // registry changes (ScriptInterp.h ScrRelinkDynamic), so nothing is looked up per access.
    for (uint16_t i = 0; i < S->LinkCount; ++i) {
        bool Writable = false;
        S->LinkAddr[i] = ScrLinkResolve(Io, S->Links[i], &Writable);
        if (S->LinkFlags) S->LinkFlags[i] = Writable ? SCR_LINK_WRITABLE : 0;
    }

    // The slot becomes Stopped, or Running when the file asks to run on load.
    S->State = (uint8_t)(ScrPropRunOnLoad(H.Properties) ? ScrState::Running : ScrState::Stopped);
    Slots.Entry[Slot] = S;

    // 15. A description block whose hash does not match the file is logged and the load
    //     proceeds. The hash covers [0, the last binding record) - the header, the code and the
    //     data section behind it (spec "Description Block").
    if (H.DescriptionLength != 0) {
        uint32_t Stored = 0;
        uint32_t Hash = 0;
        if (R.U32(P.DescriptionOffset, Stored) &&
            ScrHashFile(Io, FileId, P.DescriptionOffset, Hash) && Hash != Stored && Io.Warn) {
            Io.Warn(Io.Ctx, SCR_WARN_BODY_CHANGED, FileId);
        }
    }

    ScrResult Result;
    Result.Code = SCR_REFUSE_NONE;
    Result.Item = 0;
    Result.Slot = S;
    return Result;
}

// Unload: free the body and the slot record, leaving the slot empty. A load-failed slot has no
// body, so this is the only way its reservation leaves (spec "States").
inline void ScrUnload(const ScrIo &Io, ScrSlotTable &Slots, uint16_t Slot) {
    if (Slot >= SCR_MAX_SLOTS || Slots.Entry[Slot] == nullptr) return;
    ScrSlot *S = Slots.Entry[Slot];
    ScrSlotBodyFree(Io, *S);
    ScrMemFree(Io, S);
    Slots.Entry[Slot] = nullptr;
}

#endif // SCR_LOADER_H
#endif // USE_SCRIPTS
