#pragma once

// The script interpreter (Docs/Services/Script.md "Execution Model" and "Instruction Set").
//
// This header executes a slot the loader (Core/Services/ScriptLoader.h) left behind: the cell
// space, the 32-cell stack, the call stack and the RAM copy of the body. It never reads the stored
// file and never allocates - a dispatch is a run over `ScrSlot::Words` from `ScrSlot::Ip`.
//
// ===== What a dispatch is (spec "One Pass") =====
//
// One dispatch runs instructions from the current one until the script reaches `Halt`, hits a
// `Yield`, parks (Delay, WaitUntil, a field operation with no answer), faults, or runs past the
// 2,048-instruction budget. The budget counter starts at 0 on every dispatch, so a loop the app
// failed to yield faults SCRIPT_ERR_BUDGET instead of looking like smooth running.
//
// ===== The outside world =====
//
// A field's ADDRESS is resolved once, at load, into the slot's address table, and again for a
// dynamic link when the registry changes (settled 2026-12-05: "resolve on registry change ... but
// only dynamic facing links"). An access is then a copy to or from that pointer, so a script's I/O
// costs no lookup at all - and a static block, whose address cannot move, is never even looked at
// again.
//
// A field operation, a `Log`, a script verb and `ReportInfo` reach the outside through `ScrWorld`,
// which the device binds to Register, Log and the script registry and the native suite to an
// in-RAM table. An instruction that faces the outside pushes its outcome as a status word and does
// not fault (spec "Faults") - with one exception the card of 2026-12-05 adds: a block access whose
// block or field no longer exists faults with SCR_ERR_ACCESS, because it has no value to give. Only
// an internal failure - a stack violation, a bad target, a zero divisor, a domain failure, a budget
// overrun - and that missing-block access set the fault record.
//
// ===== Readings =====
//
// Where the spec fixes a rule but not a detail, the reading is marked READING here:
//   - `Modulo` is the signed 32-bit remainder of the two CELLS as integers (`-7 % 2` is `-1`); the
//     device has no types, so "integer remainder" is the only reading it can implement.
//   - An n-ary count of 0 and a vector count of 0 have no value to produce and fault OPERAND; the
//     spec says the app emits at least 2 and bounds the vector by the stack.
//   - `Absolute` and `Negate` on the most negative cell (INT32_MIN) have no representable result:
//     `Absolute` faults TYPE (the Q16.16 range check the table names), `Negate` wraps.
//   - `Add`, `Minimum` and `Maximum`, and every comparison, order cells as signed 32-bit values.
//   - A `ReadField` / `WriteField` moves a link's cells in ONE instruction through the slot's address
//     table (ScriptFile.h "The access operand"): a read pushes `Cells` values, a write pops them, and
//     neither carries a status - the address is either there or the instruction faults. A field a
//     `ReadFieldForeign` / `WriteFieldForeign` names by a data-word target is read whole, by its live
//     length, and a target the world no longer knows pushes its status alone with no value words.
//   - A link with no address FAULTS with SCR_ERR_ACCESS and records the link, the block and the
//     field. That is the card's rule (2026-12-05): a missing block is named, never silently read as
//     stale memory. A static link's address is resolved once and never moves; a dynamic link's is
//     resolved again when the registry changes, and a block that is gone leaves it null, so the
//     script stays loaded and faults at its next access.
//   - A WRITE through a link whose field is read-only also faults SCR_ERR_ACCESS, with reason
//     SCR_ACCESS_READ_ONLY: the load already refused such a link (code 12), so this is the case of a
//     field that lost its writability after the slot loaded.
//   - `Halt` leaves the instruction pointer at the `Halt` (the report then names the word that
//     finished the script); `Yield` and `Delay` leave it at the next instruction.
//   - A `WaitUntil` park is a Waiting state with the instruction pointer moved to the target; the
//     next pass dispatches from there, which is what makes the condition code run again.
//
// ===== The NOT_IMPL seam =====
// The dispatcher's default branch answers NOT_IMPL for a word the loader accepted and this build
// does not dispatch, and UNKNOWN_OP for one the loader would have refused. Today every accepted
// opcode is dispatched, so the native suite proves the branch two ways: it asserts that
// ScrOpHandled() agrees with ScrOpParamKind() for all 256 bytes (so a future opcode cannot slip
// through silently), and it builds this header once more with -DSCR_INTERP_OMIT_NOP, which
// removes the one case and lets a real Nop reach the default - so the branch is exercised, not
// merely present.

#ifdef USE_SCRIPTS
#ifndef SCR_INTERP_H
#define SCR_INTERP_H

#include <cstdint>
#include <cstring>

#include "Core/Services/RenderEdit.h"
#include "Core/Services/ScriptLoader.h"
#include "Core/Services/ScriptPow.h"

// ---- Fault codes (spec "Refusal and Fault Codes", the fault table) ----------
// The spec's names are SCRIPT_ERR_*; SCR_ERR_* keeps them clear of the previous format's
// ScriptDefs.h. The NUMBERS are the spec's and they are what crosses the wire.
#define SCR_ERR_NONE 0
#define SCR_ERR_UNKNOWN_OP 1
#define SCR_ERR_TYPE 2
#define SCR_ERR_OPERAND 3
#define SCR_ERR_BOUNDS 4
#define SCR_ERR_STACK 5
#define SCR_ERR_REGISTER 6
#define SCR_ERR_TIMEOUT 7
#define SCR_ERR_NOT_IMPL 8
#define SCR_ERR_BUDGET 9
// 10: a block access whose link has no address. A link is resolved at load and again when the
// registry changes, so "no address" means the block or the field went away, or the field no longer
// covers the link's length - and that must be a named fault rather than a read of stale memory or
// of a neighbour. The slot records the link, and the block and field it described.
#define SCR_ERR_ACCESS 10

// 11: the render editing operations' LINK fault (Script.md, the Service rows 0x9000-0x9300). The
// buffer index, the handle or the operand-word offset is not one the store holds, or the handle
// an instruction was to be inserted behind is not there. The fault record carries the instruction
// word, so the app names the row; the offending index/handle/offset is a cell the script formed and
// is not repeated in the record. Script.md's fault table does not carry this row yet (its codes
// stop at 10); the number is the first free one, and the table row is the parent's to add.
#define SCR_ERR_LINK 11

// Why an access faulted. One reason is enough: the address table is filled only when the link
// resolves, so a null address is exactly "no address to use" - the app reads the block and field
// from the fault record and says which of them changed.
#define SCR_ACCESS_UNRESOLVED 1 // the block or field is gone, or the field no longer covers the link
// The link resolved, and the field it resolved to is read-only: a write through it is refused at
// load (code 12), so this reason is reachable only when the field lost its writability after the
// slot loaded. The load's rule is the same one the register path applies to a write binding.
#define SCR_ACCESS_READ_ONLY 2

// The per-dispatch instruction budget (spec "One Pass"). A dispatch executes at most this many
// instructions; reaching for one more faults SCRIPT_ERR_BUDGET.
#define SCR_INSTR_BUDGET 2048

// The script verbs a `LoadScript`/`UnloadScript`/`Start`/`Stop`/`Pause`/`Resume` instruction
// asks for. The status word these push is the phrase's own answer: a refusal code for a load or an
// unload, a result code otherwise (spec "Service").
enum ScrVerb : uint8_t {
    ScrVerbLoad = 0,
    ScrVerbUnload,
    ScrVerbStart,
    ScrVerbStop,
    ScrVerbPause,
    ScrVerbResume
};

// ---- What the interpreter needs from the world ------------------------------
//
// FieldCount: a block field's length in CELLS (Register's metadata, which the load checked), or
//             false when the field is unknown. Device 0 is this device. ReadFieldForeign and
//             WriteFieldForeign are the only operations that use it - they name a field by a
//             data-word target and read or write all of it.
// FieldRead:  reads `Count` cells of a field into `Cells`; the return value is the status word
//             (0, SCR_ERR_REGISTER, SCR_ERR_TIMEOUT). A status never faults the script.
// FieldWrite: the same, writing the cells into the field.
// ResolveLink: a link's block and Field&Key against the registry: true with the field's metadata and
//             a pointer to its value, false when the block is gone or the field/key is not on it
//             (and, at load, when the field no longer covers the link). This is what fills the
//             slot's address table.
// BlockDynamic: whether a block index falls in the registry's dynamic range. The registry knows its
//             own ranges, so the script layer does not carry them: a static link's address cannot
//             move and is never re-resolved, a dynamic one's is, every time the registry changes.
// Generation:  a counter the registry bumps on every structural change - a block created or removed,
//             a field added, removed or resized. The manager compares it once per pass and
//             re-resolves the dynamic links of every slot when it moved.
// Log:        one log entry carrying a 32-bit code ("Log", a fault, `Error`'s code).
// Verb:       a script verb; A and B are the two operand words (a file id and a slot, or a slot).
// Info:       `ReportInfo`: logs the script's state and carries on.
// Every hook may be null; a null one is an operation that cannot complete, which is a status and
// never a fault.
struct ScrWorld {
    void *Ctx = nullptr;
    bool (*FieldCount)(void *Ctx, uint16_t Device, uint32_t Target, uint16_t &Cells) = nullptr;
    uint8_t (*FieldRead)(void *Ctx, uint16_t Device, uint32_t Target, uint32_t *Cells, uint16_t Count) = nullptr;
    uint8_t (*FieldWrite)(void *Ctx, uint16_t Device, uint32_t Target, const uint32_t *Cells, uint16_t Count) = nullptr;
    bool (*ResolveLink)(void *Ctx, uint16_t Block, uint16_t Field, ValueInfo &Meta, uint8_t *&Data,
                        uint8_t &Why) = nullptr;
    bool (*BlockDynamic)(void *Ctx, uint16_t Block) = nullptr;
    uint32_t (*Generation)(void *Ctx) = nullptr;
    void (*Log)(void *Ctx, uint32_t Code) = nullptr;
    uint8_t (*Verb)(void *Ctx, uint8_t Verb, uint32_t A, uint32_t B) = nullptr;
    void (*Info)(void *Ctx, const ScrSlot &S) = nullptr;
    // Render: one editing operation on a render buffer (RenderEdit.h) - a read, a write, a push
    // or a pull by index, handle and operand-word offset. True answers `Out` (the word, the new
    // handle, or 1/0 for a pull); false names SCR_RENDER_LINK or SCR_RENDER_OPERAND in `Cause`,
    // which the instruction turns into its fault. Null in a build with no renderer, where the
    // four instructions fault NOT_IMPL like any other the build does not carry.
    ScrRenderFn Render = nullptr;
};

// Why a dispatch ended.
enum class ScrStop : uint8_t {
    Skipped = 0, // the slot was not running (nothing executed, no field touched)
    Halted,      // reached a Halt: the state is Finished
    Yielded,     // a Yield gave up the rest of the pass
    Parked,      // Delay or WaitUntil parked the slot: the state is Waiting
    Faulted      // the fault record is set and the state is Error
};

// ---- The arithmetic the cells need -----------------------------------------

// Q16.16 multiply, (a * b) >> 16. A result outside the 32-bit cell is the "Number result beyond
// the Q16.16 range" the fault table's TYPE code names, so it faults rather than wrapping.
inline uint32_t ScrMulQ(uint32_t A, uint32_t B, uint8_t &Err) {
    const int64_t Product = (int64_t)(int32_t)A * (int64_t)(int32_t)B;
    const int64_t Scaled = Product >> 16; // arithmetic shift on both toolchains: floor
    if (Scaled > INT32_MAX || Scaled < INT32_MIN) {
        Err = SCR_ERR_TYPE;
        return 0;
    }
    return (uint32_t)(int32_t)Scaled;
}

// Q16.16 divide, (a << 16) / b: a zero divisor is OPERAND (the table's fault), a result outside
// the cell is TYPE.
inline uint32_t ScrDivQ(uint32_t A, uint32_t B, uint8_t &Err) {
    const int32_t Divisor = (int32_t)B;
    if (Divisor == 0) {
        Err = SCR_ERR_OPERAND;
        return 0;
    }
    const int64_t Quotient = ((int64_t)(int32_t)A << 16) / (int64_t)Divisor;
    if (Quotient > INT32_MAX || Quotient < INT32_MIN) {
        Err = SCR_ERR_TYPE;
        return 0;
    }
    return (uint32_t)(int32_t)Quotient;
}

// ---- The opcode table the dispatcher covers --------------------------------
// True for every opcode this build dispatches. The native suite asserts that this agrees exactly
// with ScrOpParamKind() for all 256 bytes, which is what makes the dispatcher's default branch
// mean "the loader accepted a word this build has not caught up with" (NOT_IMPL) rather than
// "something fell through the switch". A future opcode added to ScriptFile.h without a case here
// fails that check loudly.
inline bool ScrOpHandled(uint8_t Op) {
    switch (Op) {
        case ScrOpModulo: case ScrOpMinimum: case ScrOpMaximum:
        case ScrOpAbsolute: case ScrOpLimit: case ScrOpTransform:
        case ScrOpAdd: case ScrOpSubtract: case ScrOpMultiply: case ScrOpDivide:
        case ScrOpPower: case ScrOpNegate:
        case ScrOpAddV: case ScrOpSubV: case ScrOpMulV: case ScrOpDivV:
        case ScrOpMinV: case ScrOpMaxV:
        case ScrOpSelect: case ScrOpAnd: case ScrOpOr: case ScrOpXor: case ScrOpNot:
        case ScrOpEqual: case ScrOpNotEqual: case ScrOpLess: case ScrOpLessOrEqual:
        case ScrOpGreater: case ScrOpGreaterOrEqual:
        case ScrOpIf: case ScrOpWhile: case ScrOpJump: case ScrOpCall: case ScrOpCallLib:
        case ScrOpReturn: case ScrOpHalt:
        case ScrOpDelay: case ScrOpWaitUntil: case ScrOpGetTime: case ScrOpYield:
        case ScrOpLog: case ScrOpReadField: case ScrOpWriteField: case ScrOpNop:
        case ScrOpReadFieldForeign: case ScrOpWriteFieldForeign:
        case ScrOpLoadScript: case ScrOpUnloadScript:
        case ScrOpStart: case ScrOpStop: case ScrOpPause: case ScrOpResume:
        case ScrOpError: case ScrOpReportInfo:
        case ScrOpRenderRead: case ScrOpRenderWrite: case ScrOpRenderPush: case ScrOpRenderPull:
        case ScrOpDrop: case ScrOpPush: case ScrOpStore: case ScrOpPushConst:
        case ScrOpPushImm: case ScrOpCopy: case ScrOpPushN: case ScrOpPullN:
        case ScrOpCopyFromConst:
        case ScrOpIntToNumber: case ScrOpNumberToInt: case ScrOpToBool:
        case ScrOpByteGet: case ScrOpBytePut:
            return true;
        default:
            return false;
    }
}

// ---- The fault record -------------------------------------------------------
// A fault sets the state to Error, records the offending instruction, its code and the call depth,
// writes one log entry and stops the slot (spec "Faults"). The state is what makes the log entry
// once: an Error slot is never dispatched again until Start clears it. The block a fault named is
// cleared with it, so a later fault cannot report an earlier fault's block.
inline ScrStop ScrFault(ScrSlot &S, uint32_t Ip, uint8_t Code, const ScrWorld &W) {
    S.State = (uint8_t)ScrState::Error;
    S.FaultCode = Code;
    S.FaultIp = (uint16_t)Ip;
    S.FaultDepth = S.CallDepth;
    S.FaultLink = 0;
    S.FaultReason = 0;
    S.FaultBlock = 0;
    S.FaultField = 0;
    S.Ip = (uint16_t)Ip;
    if (W.Log) W.Log(W.Ctx, Code);
    return ScrStop::Faulted;
}

// The one fault that names a block: a ReadField or WriteField whose link has no address, or a
// WriteField whose field is read-only. The record carries the link the instruction named and the
// block and field that link described, so an app can name both without the slot's description table
// (and CID 8 reports all four).
inline ScrStop ScrAccessFault(ScrSlot &S, uint32_t Ip, const ScrLink *L, uint8_t Link, uint8_t Reason,
                              const ScrWorld &W) {
    const ScrStop How = ScrFault(S, Ip, SCR_ERR_ACCESS, W);
    S.FaultLink = Link;
    S.FaultReason = Reason;
    S.FaultBlock = L ? L->Block : 0;
    S.FaultField = L ? L->Field : 0;
    return How;
}

// Start: clears the fault, the instruction pointer, the stack and the call depth (spec "Faults",
// "Start clears the fault and restarts at instruction 0").
inline void ScrSlotStart(ScrSlot &S) {
    S.State = (uint8_t)ScrState::Running;
    S.Ip = 0;
    S.StackTop = 0;
    S.CallDepth = 0;
    S.FaultCode = SCR_ERR_NONE;
    S.FaultIp = SCR_NO_INSTRUCTION;
    S.FaultDepth = 0;
    S.FaultLink = 0;
    S.FaultReason = 0;
    S.FaultBlock = 0;
    S.FaultField = 0;
    S.WaitKind = SCR_WAIT_NONE;
    S.WakeMs = 0;
}

// ---- One block access (spec "Instruction Set": ReadField, WriteField) -------
// A read or a write is one instruction over a link's cells, and the link's address is in the slot's
// address table - resolved at load, and again for a dynamic link when the registry changes. Nothing
// is looked up here: an access is a pointer and a copy. That is the whole point of the address
// table, and it is why a static link costs nothing after its one resolution.
//
// A null address is the fault: the link has no field to read or write any more.
// The cells a link's bytes make, and the bytes a link's cells make: a cell holds the field's bytes
// in its low bytes, little endian, and the last cell of a link whose length is not a multiple of 4
// keeps only the bytes the field has (spec "Cell Space").
inline void ScrCellsFromBytes(uint32_t *Cells, const uint8_t *Bytes, uint16_t Length, uint16_t Count) {
    for (uint16_t i = 0; i < Count; ++i) {
        uint32_t Cell = 0;
        const uint32_t At = (uint32_t)i * 4u;
        uint16_t Take = (At < Length) ? (uint16_t)(Length - At) : 0;
        if (Take > 4) Take = 4;
        if (Take) memcpy(&Cell, Bytes + At, Take);
        Cells[i] = Cell;
    }
}

inline void ScrBytesFromCells(uint8_t *Bytes, const uint32_t *Cells, uint16_t Length, uint16_t Count) {
    for (uint16_t i = 0; i < Count; ++i) {
        const uint32_t At = (uint32_t)i * 4u;
        uint16_t Take = (At < Length) ? (uint16_t)(Length - At) : 0;
        if (Take > 4) Take = 4;
        if (Take) memcpy(Bytes + At, &Cells[i], Take);
    }
}

inline const ScrLink *ScrLinkAt(const ScrSlot &S, uint8_t Index) {
    return (S.Links && Index < S.LinkCount) ? &S.Links[Index] : nullptr;
}

// Re-resolves one link (null when it no longer resolves) - the whole of what a registry change does
// to a slot. Writability is recorded with the address: a field that became read-only is what the
// write guard refuses.
inline void ScrRelinkOne(const ScrIo &Io, ScrSlot &S, uint16_t Index) {
    if (!S.LinkAddr || Index >= S.LinkCount) return;
    bool Writable = false;
    S.LinkAddr[Index] = ScrLinkResolve(Io, S.Links[Index], &Writable);
    if (S.LinkFlags) S.LinkFlags[Index] = Writable ? SCR_LINK_WRITABLE : 0;
}

// Re-resolves every DYNAMIC link of a slot. A static block's address cannot move, so its link is
// never touched (settled 2026-12-05). A dynamic link whose block is gone is left null - the script
// stays loaded and its next access faults, naming the block and field.
inline void ScrRelinkDynamic(const ScrIo &Io, ScrSlot &S, const ScrWorld &W) {
    if (!S.Links || !S.LinkAddr || !W.BlockDynamic) return;
    for (uint16_t i = 0; i < S.LinkCount; ++i) {
        if (!W.BlockDynamic(W.Ctx, S.Links[i].Block)) continue;
        bool Writable = false;
        S.LinkAddr[i] = ScrLinkResolve(Io, S.Links[i], &Writable);
        if (S.LinkFlags) S.LinkFlags[i] = Writable ? SCR_LINK_WRITABLE : 0;
    }
}

// ---- One dispatch -----------------------------------------------------------
// Executes from S.Ip until one of the spec's five stops. Nothing is copied in or out around it: a
// field is read and written by the access instructions themselves, at the instruction that runs.
inline ScrStop ScrDispatch(ScrSlot &S, uint32_t NowMs, const ScrWorld &W) {
    S.Executed = 0; // "the counter resets at the start of every dispatch"
    if (S.State != (uint8_t)ScrState::Running) return ScrStop::Skipped;
    if (S.Words == nullptr || S.Cells == nullptr) return ScrFault(S, S.Ip, SCR_ERR_BOUNDS, W);

    uint32_t Ip = S.Ip;
    uint32_t Executed = 0;
    uint8_t Err = SCR_ERR_NONE;
    ScrStop How = ScrStop::Yielded;
    bool Done = false;

    auto Push = [&](uint32_t V) {
        if (Err) return;
        if (S.StackTop >= S.StackDepth) {
            Err = SCR_ERR_STACK; // "Every push compares the depth against StackDepth"
            return;
        }
        S.Stack[S.StackTop++] = V;
    };
    auto Pop = [&](uint32_t &V) {
        if (Err) return;
        if (S.StackTop == 0) {
            Err = SCR_ERR_STACK; // "a pop of an empty stack"
            return;
        }
        V = S.Stack[--S.StackTop];
    };
    // A Q16.16 result that does not fit the cell is TYPE; the fold keeps the first error.
    auto Mul = [&](uint32_t A, uint32_t B) { return ScrMulQ(A, B, Err); };
    auto Div = [&](uint32_t A, uint32_t B) { return ScrDivQ(A, B, Err); };

    while (!Done) {
        if (Ip >= S.InstructionCount) {
            How = ScrFault(S, Ip, SCR_ERR_BOUNDS, W);
            break;
        }
        if (Executed >= SCR_INSTR_BUDGET) {
            How = ScrFault(S, Ip, SCR_ERR_BUDGET, W);
            break;
        }
        const uint16_t Opword = S.Words[2u * Ip];
        const uint16_t Param = S.Words[2u * Ip + 1u];
        const uint8_t Op = ScrOpcodeByte(Opword);
        ScrParam Kind;
        const bool Assigned = ScrOpcodeWordWellFormed(Opword) && ScrOpParamKind(Op, Kind);
        ++Executed;
        bool Advance = true;

        if (!Assigned) {
            // A word the loader would have refused reached execution: a retired/unassigned opcode
            // or an opcode word with a nonzero low byte. It must never execute as its high byte.
            Err = SCR_ERR_UNKNOWN_OP;
        } else switch (Op) {
            // ===== Math =====================================================
            case ScrOpModulo: {
                uint32_t Right = 0, Left = 0;
                Pop(Right);
                Pop(Left);
                if (Err) break;
                const int32_t Divisor = (int32_t)Right;
                if (Divisor == 0) {
                    Err = SCR_ERR_OPERAND; // "OPERAND on a zero modulus"
                    break;
                }
                // INT32_MIN % -1 overflows on the host's idiv, so it is answered as 0 first.
                const int32_t Value = (Divisor == -1) ? 0 : (int32_t)Left % Divisor;
                Push((uint32_t)Value);
                break;
            }
            case ScrOpMinimum:
            case ScrOpMaximum:
            case ScrOpAdd:
            case ScrOpSubtract:
            case ScrOpMultiply:
            case ScrOpDivide:
            case ScrOpAnd:
            case ScrOpOr: {
                // n-ary: the count is the parameter, the first operand is the deepest, and
                // Subtract/Divide fold left to right from it (spec "Instruction Set").
                const uint32_t N = Param;
                if (N == 0) { // READING: no value to produce
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                if (S.StackTop < N) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                const uint16_t Base = (uint16_t)(S.StackTop - N);
                const bool Logical = (Op == ScrOpAnd || Op == ScrOpOr);
                uint32_t Acc = Logical ? (S.Stack[Base] != 0 ? 1u : 0u) : S.Stack[Base];
                for (uint32_t i = 1; i < N && !Err; ++i) {
                    const uint32_t X = S.Stack[Base + i];
                    switch (Op) {
                        case ScrOpAdd: Acc = (uint32_t)((int32_t)Acc + (int32_t)X); break;
                        case ScrOpSubtract: Acc = (uint32_t)((int32_t)Acc - (int32_t)X); break;
                        case ScrOpMultiply: Acc = Mul(Acc, X); break;
                        case ScrOpDivide: Acc = Div(Acc, X); break;
                        case ScrOpMinimum: if ((int32_t)X < (int32_t)Acc) Acc = X; break;
                        case ScrOpMaximum: if ((int32_t)X > (int32_t)Acc) Acc = X; break;
                        case ScrOpAnd: Acc = (Acc != 0 && X != 0) ? 1u : 0u; break;
                        case ScrOpOr: Acc = (Acc != 0 || X != 0) ? 1u : 0u; break;
                        default: break;
                    }
                }
                if (!Err) {
                    S.StackTop = Base;
                    Push(Acc);
                }
                break;
            }
            case ScrOpAbsolute: {
                uint32_t V = 0;
                Pop(V);
                if (Err) break;
                if ((int32_t)V == INT32_MIN) { // READING: no representable magnitude
                    Err = SCR_ERR_TYPE;
                    break;
                }
                Push((uint32_t)((int32_t)V < 0 ? -(int32_t)V : (int32_t)V));
                break;
            }
            case ScrOpLimit: {
                uint32_t Max = 0, Min = 0, V = 0;
                Pop(Max);
                Pop(Min);
                Pop(V);
                if (Err) break;
                if ((int32_t)V < (int32_t)Min) V = Min;
                if ((int32_t)V > (int32_t)Max) V = Max;
                Push(V);
                break;
            }
            case ScrOpTransform: {
                uint32_t V[6];
                for (int i = 5; i >= 0; --i) Pop(V[i]); // V[0] deepest: rotation
                if (Err) break;
                const int64_t Rot = (int32_t)V[0], Tx = (int32_t)V[1], Ty = (int32_t)V[2];
                const int64_t Sx = (int32_t)V[3], Sy = (int32_t)V[4], Skew = (int32_t)V[5];
                const int64_t CosV = cos(Number::FromRaw((int32_t)Rot)).Value;
                const int64_t SinV = sin(Number::FromRaw((int32_t)Rot)).Value;
                int64_t K = 0;
                if (Skew != 0) {
                    const int64_t CosK = cos(Number::FromRaw((int32_t)Skew)).Value;
                    if (CosK != 0) K = ((int64_t)sin(Number::FromRaw((int32_t)Skew)).Value << 16) / CosK;
                }
                auto Q = [](int64_t A, int64_t B) -> int64_t { return (A * B) >> 16; };
                const int64_t M00 = Q(Sx, CosV);
                const int64_t M01 = Q(Q(Sx, CosV), K) + Q(Sy, SinV);
                const int64_t M10 = Q(-Sx, SinV);
                const int64_t M11 = Q(Q(-Sx, SinV), K) + Q(Sy, CosV);
                int64_t Cell[6];
                Cell[0] = M00;
                Cell[1] = M01;
                Cell[2] = Q(M00, Tx) + Q(M01, Ty);
                Cell[3] = M10;
                Cell[4] = M11;
                Cell[5] = Q(M10, Tx) + Q(M11, Ty);
                for (int i = 0; i < 6 && !Err; ++i) {
                    if (Cell[i] > INT32_MAX || Cell[i] < INT32_MIN) { // "TYPE on a result outside the Q16.16 range"
                        Err = SCR_ERR_TYPE;
                        break;
                    }
                    Push((uint32_t)(int32_t)Cell[i]);
                }
                break;
            }
            case ScrOpPower: {
                uint32_t Exp = 0, BaseV = 0;
                Pop(Exp);
                Pop(BaseV);
                if (Err) break;
                Number Out;
                // A negative base with a fractional exponent, or an exponent above 64, is the
                // table's TYPE failure (ScriptPow.h holds the domain rule).
                if (!ScriptPow(Number::FromRaw((int32_t)BaseV), Number::FromRaw((int32_t)Exp), Out)) {
                    Err = SCR_ERR_TYPE;
                    break;
                }
                Push((uint32_t)Out.Value);
                break;
            }
            case ScrOpNegate: {
                uint32_t V = 0;
                Pop(V);
                if (Err) break;
                Push((uint32_t)(-(int32_t)V)); // READING: INT32_MIN wraps
                break;
            }
            case ScrOpAddV:
            case ScrOpSubV:
            case ScrOpMulV:
            case ScrOpDivV:
            case ScrOpMinV:
            case ScrOpMaxV: {
                // 2n in, n out: the two operand vectors are pushed first, element 0 of each
                // deepest; the result takes their place, element 0 deepest (spec "Instruction Set").
                const uint32_t N = Param;
                if (N == 0) { // READING: no element to produce
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                if (S.StackTop < 2u * N) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                const uint16_t Base = (uint16_t)(S.StackTop - 2u * N);
                for (uint32_t i = 0; i < N && !Err; ++i) {
                    const uint32_t A = S.Stack[Base + i];
                    const uint32_t B = S.Stack[Base + N + i];
                    uint32_t R = 0;
                    switch (Op) {
                        case ScrOpAddV: R = (uint32_t)((int32_t)A + (int32_t)B); break;
                        case ScrOpSubV: R = (uint32_t)((int32_t)A - (int32_t)B); break;
                        case ScrOpMulV: R = Mul(A, B); break;
                        case ScrOpDivV: R = Div(A, B); break;
                        case ScrOpMinV: R = ((int32_t)B < (int32_t)A) ? B : A; break;
                        case ScrOpMaxV: R = ((int32_t)B > (int32_t)A) ? B : A; break;
                        default: break;
                    }
                    if (!Err) S.Stack[Base + i] = R;
                }
                if (!Err) S.StackTop = (uint8_t)(Base + N);
                break;
            }

            // ===== Logic ====================================================
            case ScrOpSelect: {
                uint32_t FalseV = 0, TrueV = 0, Cond = 0;
                Pop(FalseV);
                Pop(TrueV);
                Pop(Cond);
                if (Err) break;
                Push(Cond != 0 ? TrueV : FalseV);
                break;
            }
            case ScrOpXor: {
                uint32_t Right = 0, Left = 0;
                Pop(Right);
                Pop(Left);
                if (Err) break;
                Push(((Left != 0) != (Right != 0)) ? 1u : 0u);
                break;
            }
            case ScrOpNot: {
                uint32_t V = 0;
                Pop(V);
                if (Err) break;
                Push(V == 0 ? 1u : 0u);
                break;
            }
            case ScrOpEqual:
            case ScrOpNotEqual:
            case ScrOpLess:
            case ScrOpLessOrEqual:
            case ScrOpGreater:
            case ScrOpGreaterOrEqual: {
                uint32_t Right = 0, Left = 0;
                Pop(Right);
                Pop(Left);
                if (Err) break;
                const int32_t A = (int32_t)Left, B = (int32_t)Right;
                bool R = false;
                switch (Op) {
                    case ScrOpEqual: R = A == B; break;
                    case ScrOpNotEqual: R = A != B; break;
                    case ScrOpLess: R = A < B; break;
                    case ScrOpLessOrEqual: R = A <= B; break;
                    case ScrOpGreater: R = A > B; break;
                    case ScrOpGreaterOrEqual: R = A >= B; break;
                    default: break;
                }
                Push(R ? 1u : 0u);
                break;
            }

            // ===== Flow =====================================================
            case ScrOpIf:
            case ScrOpWhile: {
                uint32_t Cond = 0;
                Pop(Cond);
                if (Err) break;
                if (Cond == 0) {
                    if (Param >= S.InstructionCount) {
                        Err = SCR_ERR_BOUNDS;
                        break;
                    }
                    Ip = Param;
                    Advance = false;
                }
                break;
            }
            case ScrOpJump:
                if (Param >= S.InstructionCount) {
                    Err = SCR_ERR_BOUNDS;
                    break;
                }
                Ip = Param;
                Advance = false;
                break;
            case ScrOpCall:
            case ScrOpCallLib: {
                // The parameter is the callee's instruction index in this body: a `Call` carries
                // it (a local function is compiled in), and the loader replaced a `CallLib` pair
                // with it, so both are one jump (spec "Instruction Set"). A target outside the
                // loaded instruction-word part is BOUNDS, the fault the table names.
                if (Param >= S.InstructionCount) {
                    Err = SCR_ERR_BOUNDS;
                    break;
                }
                if (S.CallDepth >= SCR_CALL_DEPTH) {
                    Err = SCR_ERR_STACK; // "a ninth nested call faults"
                    break;
                }
                S.CallStack[S.CallDepth++] = (uint16_t)(Ip + 1); // the return word
                Ip = Param;
                Advance = false;
                break;
            }
            case ScrOpReturn: {
                if (S.CallDepth == 0) {
                    Err = SCR_ERR_STACK; // "a pop of an empty stack"
                    break;
                }
                const uint16_t Ret = S.CallStack[--S.CallDepth];
                if (Ret >= S.InstructionCount) {
                    Err = SCR_ERR_BOUNDS;
                    break;
                }
                Ip = Ret;
                Advance = false;
                break;
            }
            case ScrOpHalt:
                S.State = (uint8_t)ScrState::Finished;
                How = ScrStop::Halted;
                Advance = false; // READING: the pointer stays at the Halt
                Done = true;
                break;

            // ===== Time =====================================================
            case ScrOpDelay:
                S.WakeMs = NowMs + Param;
                S.WaitKind = SCR_WAIT_TIME;
                S.State = (uint8_t)ScrState::Waiting;
                How = ScrStop::Parked;
                Done = true;
                break;
            case ScrOpWaitUntil: {
                uint32_t Cond = 0;
                Pop(Cond);
                if (Err) break;
                if (Cond == 0) {
                    if (Param >= S.InstructionCount) {
                        Err = SCR_ERR_BOUNDS;
                        break;
                    }
                    Ip = Param;
                    Advance = false;
                    S.WaitKind = SCR_WAIT_CONDITION;
                    S.State = (uint8_t)ScrState::Waiting;
                    How = ScrStop::Parked;
                    Done = true;
                }
                break;
            }
            case ScrOpGetTime:
                Push(NowMs); // "the millisecond counter as a signed 32-bit integer"
                break;
            case ScrOpYield:
                How = ScrStop::Yielded;
                Done = true;
                break;

            // ===== Service ==================================================
            case ScrOpLog: {
                uint32_t Code = 0;
                Pop(Code);
                if (Err) break;
                if (W.Log) W.Log(W.Ctx, Code);
                break;
            }
            case ScrOpReadField: {
                // One instruction over the link's first `Cells` cells (ScriptFile.h "The access
                // operand"): the link's address is the table's, and the copy is the whole access.
                // A link with no address faults, and the record names the block and field.
                const uint8_t Index = ScrAccessLink(Param);
                const uint8_t Cells = ScrAccessCells(Param);
                const ScrLink *L = ScrLinkAt(S, Index);
                const uint8_t *Bytes = (S.LinkAddr && Index < S.LinkCount) ? S.LinkAddr[Index] : nullptr;
                if (!L || !Bytes) {
                    How = ScrAccessFault(S, Ip, L, Index, SCR_ACCESS_UNRESOLVED, W);
                    Advance = false;
                    Done = true;
                    break;
                }
                if (Cells == 0 || Cells > ScrLinkCells(*L)) {
                    Err = SCR_ERR_OPERAND; // the load proved it; a hand-built word may not
                    break;
                }
                if ((uint32_t)S.StackTop + Cells > S.StackDepth) {
                    Err = SCR_ERR_STACK; // "count larger than the stack has room for"
                    break;
                }
                ScrCellsFromBytes(S.Stack + S.StackTop, Bytes, L->Length, Cells);
                S.StackTop = (uint8_t)(S.StackTop + Cells);
                break;
            }
            case ScrOpWriteField: {
                // Pops the link's `Cells` values (cell 0 deepest, as a read pushed them) and stores
                // them at the link's address in ONE copy: a multi-cell value lands whole, and nothing
                // runs between its cells. A write also needs the field to still be WRITABLE: the
                // load refused a write to a read-only field, so this can only fire on a field that
                // lost its writability after the slot loaded, and it faults rather than overwriting
                // a field the register path would refuse.
                const uint8_t Index = ScrAccessLink(Param);
                const uint8_t Cells = ScrAccessCells(Param);
                const ScrLink *L = ScrLinkAt(S, Index);
                uint8_t *Bytes = (S.LinkAddr && Index < S.LinkCount) ? S.LinkAddr[Index] : nullptr;
                if (!L || !Bytes) {
                    How = ScrAccessFault(S, Ip, L, Index, SCR_ACCESS_UNRESOLVED, W);
                    Advance = false;
                    Done = true;
                    break;
                }
                if (!S.LinkFlags || !(S.LinkFlags[Index] & SCR_LINK_WRITABLE)) {
                    How = ScrAccessFault(S, Ip, L, Index, SCR_ACCESS_READ_ONLY, W);
                    Advance = false;
                    Done = true;
                    break;
                }
                if (Cells == 0 || Cells > ScrLinkCells(*L)) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                if (S.StackTop < Cells) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                ScrBytesFromCells(Bytes, S.Stack + (S.StackTop - Cells), L->Length, Cells);
                S.StackTop = (uint8_t)(S.StackTop - Cells);
                break;
            }
            case ScrOpReadFieldForeign: {
                const uint32_t Target = (Param < S.DataCount && S.Data) ? S.Data[Param] : 0;
                uint16_t Count = 0;
                const bool Known = Param < S.DataCount && S.Data && W.FieldCount &&
                                   W.FieldCount(W.Ctx, 0, Target, Count);
                if (!Known) {
                    if (S.StackTop >= 1) --S.StackTop; // the address the instruction pops
                    Push(SCR_ERR_REGISTER);
                    break;
                }
                if (S.StackTop < (uint32_t)Count + 1u) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                const uint16_t Device = (uint16_t)S.Stack[S.StackTop - Count - 1u];
                S.StackTop = (uint8_t)(S.StackTop - Count - 1u);
                if ((uint32_t)S.StackTop + Count + 1u > S.StackDepth) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                uint32_t *Out = S.Stack + S.StackTop;
                const uint8_t Status = W.FieldRead ? W.FieldRead(W.Ctx, Device, Target, Out, Count)
                                                   : (uint8_t)SCR_ERR_REGISTER;
                if (Status != SCR_ERR_NONE) memset(Out, 0, (size_t)Count * 4u);
                S.StackTop = (uint8_t)(S.StackTop + Count);
                Push(Status);
                break;
            }
            case ScrOpWriteFieldForeign: {
                const uint32_t Target = (Param < S.DataCount && S.Data) ? S.Data[Param] : 0;
                uint16_t Count = 0;
                const bool Known = Param < S.DataCount && S.Data && W.FieldCount &&
                                   W.FieldCount(W.Ctx, 0, Target, Count);
                if (!Known) {
                    if (S.StackTop >= 1) --S.StackTop;
                    Push(SCR_ERR_REGISTER);
                    break;
                }
                if (S.StackTop < (uint32_t)Count + 1u) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                const uint16_t Device = (uint16_t)S.Stack[S.StackTop - Count - 1u];
                const uint32_t *Vals = S.Stack + (S.StackTop - Count);
                const uint8_t Status = W.FieldWrite ? W.FieldWrite(W.Ctx, Device, Target, Vals, Count)
                                                    : (uint8_t)SCR_ERR_REGISTER;
                S.StackTop = (uint8_t)(S.StackTop - Count - 1u);
                Push(Status);
                break;
            }
#ifndef SCR_INTERP_OMIT_NOP
            case ScrOpNop:
                break;
#endif
            case ScrOpLoadScript: {
                uint32_t Slot = 0, FileId = 0;
                Pop(Slot);   // "the file id is deeper, the slot on top"
                Pop(FileId);
                if (Err) break;
                const uint8_t Status = W.Verb ? W.Verb(W.Ctx, (uint8_t)ScrVerbLoad, FileId, Slot)
                                              : (uint8_t)SCR_ERR_REGISTER;
                Push(Status);
                break;
            }
            case ScrOpUnloadScript:
            case ScrOpStart:
            case ScrOpStop:
            case ScrOpPause:
            case ScrOpResume: {
                uint32_t Slot = 0;
                Pop(Slot);
                if (Err) break;
                uint8_t Verb = (uint8_t)ScrVerbUnload;
                if (Op == ScrOpStart) Verb = (uint8_t)ScrVerbStart;
                else if (Op == ScrOpStop) Verb = (uint8_t)ScrVerbStop;
                else if (Op == ScrOpPause) Verb = (uint8_t)ScrVerbPause;
                else if (Op == ScrOpResume) Verb = (uint8_t)ScrVerbResume;
                const uint8_t Status = W.Verb ? W.Verb(W.Ctx, Verb, Slot, 0)
                                              : (uint8_t)SCR_ERR_REGISTER;
                Push(Status);
                break;
            }
            case ScrOpError:
                // "Writes the log entry and enters Error with the parameter as its code"; the
                // record's code is a uint8, so the low 8 bits are what it carries.
                How = ScrFault(S, Ip, (uint8_t)(Param & 0xFFu), W);
                Advance = false;
                Done = true;
                break;
            case ScrOpReportInfo:
                if (W.Info) W.Info(W.Ctx, S);
                break;

            // ===== Render editing (Script.md, the Service rows 0x9000-0x9300) =====
            // One instruction per operation, and the operation itself is the store's
            // (Render/RenderStore.h): a buffer index, a handle and, for a read or a write, an
            // operand WORD offset - never a byte address. Every operand is a stack cell, so a
            // script can hold four buffer indexes and choose which one it feeds.
            //
            // A refusal is the machine's own fault: LINK when the index, the handle or the offset
            // is not one the buffer holds (SCR_RENDER_LINK), OPERAND when a pushed instruction
            // does not fit the buffer (SCR_RENDER_OPERAND). A stack the operands do not fit is
            // STACK, and it faults before the store is touched, so nothing is half edited.
            case ScrOpRenderRead: {
                uint32_t Word = 0, Handle = 0, Index = 0;
                Pop(Word);   // "the buffer index, the handle and the word offset are popped,
                Pop(Handle); //  index deepest"
                Pop(Index);
                if (Err) break;
                if (!W.Render) {
                    Err = SCR_ERR_NOT_IMPL; // this build has no renderer (Script.md, the seam)
                    break;
                }
                uint32_t Out = 0;
                uint8_t Cause = SCR_RENDER_OK;
                if (!W.Render(W.Ctx, (uint8_t)ScrRenderRead, Index, Handle, Word, 0, nullptr, 0,
                              &Out, Cause)) {
                    Err = (Cause == SCR_RENDER_OPERAND) ? SCR_ERR_OPERAND : SCR_ERR_LINK;
                    break;
                }
                Push(Out);
                break;
            }
            case ScrOpRenderWrite: {
                uint32_t Value = 0, Word = 0, Handle = 0, Index = 0;
                Pop(Value); // "index, handle, word offset and value are popped, index deepest"
                Pop(Word);
                Pop(Handle);
                Pop(Index);
                if (Err) break;
                if (!W.Render) {
                    Err = SCR_ERR_NOT_IMPL;
                    break;
                }
                uint32_t Out = 0;
                uint8_t Cause = SCR_RENDER_OK;
                if (!W.Render(W.Ctx, (uint8_t)ScrRenderWrite, Index, Handle, Word, Value, nullptr,
                              0, &Out, Cause)) {
                    Err = (Cause == SCR_RENDER_OPERAND) ? SCR_ERR_OPERAND : SCR_ERR_LINK;
                    break;
                }
                Push(1); // the row's one push: the write landed
                break;
            }
            case ScrOpRenderPush: {
                // The stack carries the index, the handle to insert behind, the instruction's
                // header word and its `Count` operand words, the index deepest. The instruction
                // bytes are [opcode u8][operand words u8][handle u16][operands] (Render.md,
                // "Instruction Format"); the store assigns the handle, so the header's high word
                // is not the script's to choose.
                if ((uint32_t)Param + 3u > S.StackTop) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                if (!W.Render) {
                    Err = SCR_ERR_NOT_IMPL;
                    break;
                }
                const uint32_t Base = (uint32_t)S.StackTop - (uint32_t)Param - 3u;
                const uint32_t Index = S.Stack[Base];
                const uint32_t Handle = S.Stack[Base + 1u];
                uint8_t Ins[4u * (SCR_STACK_CELLS + 1u)];
                for (uint32_t i = 0; i <= Param; ++i) {
                    const uint32_t W = S.Stack[Base + 2u + i];
                    Ins[4u * i + 0u] = (uint8_t)(W & 0xFFu);
                    Ins[4u * i + 1u] = (uint8_t)((W >> 8) & 0xFFu);
                    Ins[4u * i + 2u] = (uint8_t)((W >> 16) & 0xFFu);
                    Ins[4u * i + 3u] = (uint8_t)((W >> 24) & 0xFFu);
                }
                uint32_t Out = 0;
                uint8_t Cause = SCR_RENDER_OK;
                const uint16_t Length = (uint16_t)(4u * (Param + 1u));
                if (!W.Render(W.Ctx, (uint8_t)ScrRenderPush, Index, Handle, 0, 0, Ins, Length,
                              &Out, Cause)) {
                    Err = (Cause == SCR_RENDER_OPERAND) ? SCR_ERR_OPERAND : SCR_ERR_LINK;
                    break;
                }
                S.StackTop = (uint8_t)Base; // the instruction and its addressing are consumed
                Push(Out);                  // the handle the store allocated
                break;
            }
            case ScrOpRenderPull: {
                uint32_t Handle = 0, Index = 0;
                Pop(Handle); // "the buffer index and the handle are popped"
                Pop(Index);
                if (Err) break;
                if (!W.Render) {
                    Err = SCR_ERR_NOT_IMPL;
                    break;
                }
                uint32_t Out = 0;
                uint8_t Cause = SCR_RENDER_OK;
                // A pull that finds nothing is not a fault: the row answers 0. The store's own
                // answer decides, so an unknown index and a missing handle read the same way.
                if (!W.Render(W.Ctx, (uint8_t)ScrRenderPull, Index, Handle, 0, 0, nullptr, 0,
                              &Out, Cause))
                    Out = 0;
                Push(Out ? 1u : 0u);
                break;
            }

            // ===== Stack ====================================================
            case ScrOpDrop: {
                uint32_t V = 0;
                Pop(V);
                break;
            }
            case ScrOpPush:
                if (Param >= S.CellCount) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                Push(S.Cells[Param]);
                break;
            case ScrOpStore: {
                uint32_t V = 0;
                if (Param >= S.CellCount) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                Pop(V);
                if (Err) break;
                S.Cells[Param] = V;
                break;
            }
            case ScrOpPushConst:
                if (Param >= S.DataCount || S.Data == nullptr) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                Push(S.Data[Param]);
                break;
            case ScrOpPushImm:
                Push((uint32_t)(int32_t)(int16_t)Param); // "sign-extended to 32 bits"
                break;
            case ScrOpCopy: {
                uint32_t Dest = 0, Src = 0;
                Pop(Dest); // "the destination index on top"
                Pop(Src);
                if (Err) break;
                if ((uint64_t)Dest + Param > S.CellCount || (uint64_t)Src + Param > S.CellCount) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                memmove(S.Cells + Dest, S.Cells + Src, (size_t)Param * 4u);
                break;
            }
            case ScrOpPushN: {
                uint32_t Idx = 0;
                Pop(Idx);
                if (Err) break;
                if ((uint64_t)Idx + Param > S.CellCount) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                if ((uint32_t)S.StackTop + Param > S.StackDepth) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                for (uint32_t i = 0; i < Param; ++i) Push(S.Cells[Idx + i]);
                break;
            }
            case ScrOpPullN: {
                if (S.StackTop < (uint32_t)Param + 1u) {
                    Err = SCR_ERR_STACK;
                    break;
                }
                const uint16_t Base = (uint16_t)(S.StackTop - Param - 1u);
                const uint32_t Idx = S.Stack[Base]; // "the index, which is the deepest word it pops"
                if ((uint64_t)Idx + Param > S.CellCount) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                for (uint32_t i = 0; i < Param; ++i) S.Cells[Idx + i] = S.Stack[Base + 1u + i];
                S.StackTop = Base;
                break;
            }
            case ScrOpCopyFromConst: {
                uint32_t Dest = 0, Offset = 0;
                Pop(Dest); // "the destination index on top of the stack, the constant offset beneath"
                Pop(Offset);
                if (Err) break;
                if ((uint64_t)Offset + Param > S.DataCount || (uint64_t)Dest + Param > S.CellCount ||
                    S.Data == nullptr) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                memcpy(S.Cells + Dest, S.Data + Offset, (size_t)Param * 4u);
                break;
            }

            // ===== Conversion ===============================================
            case ScrOpIntToNumber: {
                uint32_t V = 0;
                Pop(V);
                if (Err) break;
                const int32_t Int = (int32_t)V;
                if (Int > 32767 || Int < -32768) { // "TYPE on a value beyond the Q16.16 range"
                    Err = SCR_ERR_TYPE;
                    break;
                }
                Push((uint32_t)(Int << 16));
                break;
            }
            case ScrOpNumberToInt: {
                uint32_t V = 0;
                Pop(V);
                if (Err) break;
                Push((uint32_t)((int32_t)V / (1 << 16))); // "rounding toward zero"
                break;
            }
            case ScrOpToBool: {
                uint32_t V = 0;
                Pop(V);
                if (Err) break;
                Push(V != 0 ? 1u : 0u);
                break;
            }
            case ScrOpByteGet: {
                uint32_t ByteIdx = 0, V = 0;
                Pop(ByteIdx);
                Pop(V);
                if (Err) break;
                if (ByteIdx > 3) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                Push((V >> (8u * ByteIdx)) & 0xFFu);
                break;
            }
            case ScrOpBytePut: {
                uint32_t ByteVal = 0, ByteIdx = 0, V = 0;
                Pop(ByteVal);
                Pop(ByteIdx);
                Pop(V);
                if (Err) break;
                if (ByteIdx > 3) {
                    Err = SCR_ERR_OPERAND;
                    break;
                }
                const uint32_t Shift = 8u * ByteIdx;
                Push((V & ~(0xFFu << Shift)) | ((ByteVal & 0xFFu) << Shift));
                break;
            }

            default:
                // Reached only for an opcode the loader accepts and this build does not dispatch
                // (the gate above answers UNKNOWN_OP for a word the loader would have refused).
                Err = SCR_ERR_NOT_IMPL;
                break;
        }

        if (Err) {
            How = ScrFault(S, Ip, Err, W);
            break;
        }
        if (Advance) ++Ip;
        S.Ip = (uint16_t)Ip;
        if (Done) break;
    }

    S.Executed = (uint16_t)(Executed > 0xFFFFu ? 0xFFFFu : Executed);
    return How;
}

// ---- One pass over a slot (spec "One Pass" and "Waiting") ------------------
// A Waiting slot checks what it waits on: one comparison for a Delay, and a condition park runs
// again from its target. A slot that may run is dispatched; nothing is refreshed around it.
inline ScrStop ScrTick(ScrSlot &S, uint32_t NowMs, const ScrWorld &W) {
    if (S.State == (uint8_t)ScrState::Waiting) {
        if (S.WaitKind == SCR_WAIT_TIME) {
            if ((int32_t)(NowMs - S.WakeMs) < 0) return ScrStop::Skipped; // "one comparison"
        }
        S.WaitKind = SCR_WAIT_NONE;
        S.State = (uint8_t)ScrState::Running;
    }
    if (S.State != (uint8_t)ScrState::Running) return ScrStop::Skipped;
    return ScrDispatch(S, NowMs, W);
}

#endif // SCR_INTERP_H
#endif // USE_SCRIPTS
