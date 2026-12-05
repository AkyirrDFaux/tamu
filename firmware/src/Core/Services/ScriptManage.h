#pragma once

// The script service's management layer (Docs/Services/Script.md "Management Commands (050x)").
//
// This is the piece the loader and the interpreter were waiting for: it owns the dynamic slot
// registry the loader fills (ScriptLoader.h ScrSlotTable), performs the loads, the unloads and the
// state changes, ticks every active slot once per pass through the interpreter
// (ScriptInterp.h ScrTick), and answers CIDs 0-7 exactly as the spec's table describes them.
//
// Everything here is device-free: a file is read through ScrIo and the outside world is ScrWorld,
// both of which the device binds to Storage / Register / Log (Core/Services/ScriptDevice.h) and the
// native suite binds to an in-RAM table. So the bytes this file puts on the wire are the bytes the
// native test asserts.
//
// ===== The reply shape =====
//
// A request is answered with a byte count and a byte reader (ReplyLength / ReplyByte) instead of a
// buffer: CID 0 and CID 5 are longer than one frame, so the device fragments them a byte at a time
// and no 512-byte (or 16 KB) buffer exists anywhere. The short replies - CID 1's code and item,
// CID 2/4/6/7's result code, CID 3's report record - live in an 8-byte field.
//
// ===== Readings =====
//
// Where the spec fixes a rule but not a byte, the reading is marked READING:
//   - The CID 4 action enum is the Service instruction numbers the app already carries: Start 9,
//     Stop 10, Pause 11, Resume 12 (app/lib/core/script_client.dart ScriptAction). The spec says
//     "the action drives start, stop, pause and resume" and gives no numbers.
//   - CID 5's layout is CellCount (u16), the cells (u32 each), the operation stack's depth (u8) and
//     its cells (u32 each, deepest first), the call stack's depth (u8) and its return words (u16
//     each, deepest first) - "every buffer carries its depth", "deepest first in the two stacks".
//   - CID 7's stream is the first fragment's [slot u8][first cell u16][count u8][cells...] header
//     followed by cells only, the position of the cells being the stream's own progress (Storage's
//     write stream repeats its name in every fragment; here the header is once, the count is what a
//     later fragment is measured against). The last fragment's answer is the write's result code.
//   - Stop leaves the slot as Start's target state without running: instruction 0, empty operation
//     stack, call depth 0, no fault - the spec's Stopped ("At instruction 0, waiting to be
//     started") and only names Start as clearing the fault.
//   - Pause needs a slot that is Running or Waiting and Resume a Paused one; any other action on a
//     slot that cannot take it is SCRIPT_REFUSE_OPERAND (the spec's "argument outside its space"
//     for a command whose argument cannot be carried out).
//   - CID 3 on a slot that holds nothing answers FLAG_FAIL with no payload (the device layer's
//     refusal shape); a load-failed slot answers the refusal record, as the report-record table
//     says.
//   - The slot map reports a load-failed slot's file id rather than 0xFFFF: the slot is not empty
//     (a load into it refuses OCCUPIED, and the app must unload it first), so 0xFFFF would claim a
//     free slot the device would then refuse.
//   - A function library (Properties bit 2) is not a script, so the boot load skips it. CID 1 does
//     not: the spec's load order has no step for the bit, and the app decides what it loads.

#ifdef USE_SCRIPTS
#ifndef SCR_MANAGE_H
#define SCR_MANAGE_H

#include <cstdint>

#include "Core/Services/ScriptFile.h"
#include "Core/Services/ScriptInterp.h"
#include "Core/Services/ScriptLoader.h"

// A report record is 8 bytes (spec "Report Record"): State u8, Depth u8, Word u16, Error u32.
#define SCR_REPORT_SIZE 8
#define SCR_REPORT_OFF_STATE 0
#define SCR_REPORT_OFF_DEPTH 1
#define SCR_REPORT_OFF_WORD 2
#define SCR_REPORT_OFF_ERROR 4
static_assert(SCR_REPORT_SIZE == 8, "the report record is one 8-byte frame (spec \"Report Record\")");

// The management CIDs (spec "Management Commands (050x)").
#define SCR_CID_SLOT_MAP 0
#define SCR_CID_LOAD 1
#define SCR_CID_UNLOAD 2
#define SCR_CID_REPORT 3
#define SCR_CID_SET_STATE 4
#define SCR_CID_INTERNAL 5
#define SCR_CID_MOVE 6
#define SCR_CID_WRITE_CELLS 7
// 8 is this build's addition, outside the spec's table, and it exists because CID 3's report record
// is fixed at 8 bytes and an access fault has to NAME the link, block and field it met (the card of
// 2026-12-05). It answers, for a slot, the access its fault record holds:
//   Link   (u8)  - the link the instruction named;
//   Reason (u8)  - SCR_ACCESS_UNRESOLVED or SCR_ACCESS_READ_ONLY, 0 when the slot has no access
//                  fault;
//   Block  (u16) - the block index that link described: type << 6 | instance;
//   Field  (u16) - the block table's Field&Key: field << 8 | key.
// Every byte is 0 at a slot whose fault is not an access fault, so the reply is never ambiguous.
#define SCR_CID_ACCESS_FAULT 8
// The reply's size: 6 bytes, inside the 8-byte `OutSmall` buffer the other short replies use.
#define SCR_ACCESS_REPORT_SIZE 6

// The CID 4 action enum (READING above: the app's ScriptAction, the Service instructions' numbers).
enum ScrAction : uint8_t {
    ScrActionStart = 9,
    ScrActionStop = 10,
    ScrActionPause = 11,
    ScrActionResume = 12
};

// Whether the request could be carried out at all. A Fail is the device's FLAG_FAIL with no
// payload - an unreadable or out-of-range request; a refusal that the CID reports as a CODE is an
// Ok answer carrying that code.
enum class ScrAnswer : uint8_t { Ok, Fail };

// What ReplyByte renders. Small covers every fixed reply (CID 1/2/3/4/6/7); the two long ones are
// produced a byte at a time from the slot registry and the slot itself.
enum class ScrReplyKind : uint8_t { None, Small, SlotMap, Internal };

class ScriptManager
{
public:
    // The dynamic slot registry (SCR_MAX_SLOTS pointers: a slot costs its record and its body only
    // while something is loaded into it).
    ScrSlotTable Slots;

    // The file source and binding metadata (the device binds Storage and Register).
    ScrIo Io;

    // The outside world. `Verb` and `Ctx` are the manager's own - a script's LoadScript, UnloadScript,
    // Start, Stop, Pause and Resume instructions reach the same methods the CIDs do - and the device
    // fills in FieldCount/FieldRead/FieldWrite/Log/Info.
    ScrWorld World;

    ScriptManager();

    // ---- The management CIDs --------------------------------------------------
    // One request, one reply. `Payload`/`Len` are the request's content bytes (the caller strips a
    // stream's 4-byte fragment header); `Frag`/`Frags` are its position in a fragment stream, 0 and
    // 1 for a single frame.
    ScrAnswer Handle(uint8_t Cid, const uint8_t *Payload, uint16_t Len, uint16_t Frag = 0,
                     uint16_t Frags = 1);
    uint16_t ReplyLength() const { return OutLen; }
    uint8_t ReplyByte(uint16_t Index) const;

    // ---- The slots ------------------------------------------------------------
    // The slot's record, empty or not (null for an out-of-range slot).
    ScrSlot *At(uint16_t Id) const { return Id < SCR_MAX_SLOTS ? Slots.Entry[Id] : nullptr; }
    // The slot's record when it holds a script body (a load-failed slot has none).
    ScrSlot *Loaded(uint16_t Id) const;

    // CID 1's load, and the script verbs behind it. A refusal leaves the record the spec's load
    // order created (LoadFailed carrying the refusal), and an occupied slot is never disturbed.
    uint8_t Load(uint16_t FileId, uint16_t SlotId, uint16_t &Item);
    // CID 2: 0 unloaded, SCRIPT_REFUSE_ID when the slot holds nothing.
    uint8_t Unload(uint16_t SlotId);
    // CID 4's action, and the Start/Stop/Pause/Resume instructions behind it.
    uint8_t SetState(uint16_t SlotId, uint8_t Action);

    // ---- The pass and the boot load -------------------------------------------
    // One main-loop pass: every active slot is dispatched once, in slot order (spec "One Pass").
    void Tick(uint32_t NowMs);
    // The boot load's one file: true when the file declares Load on boot and it loaded. A library
    // is skipped (READING above).
    bool LoadIfBoot(uint16_t FileId);

    // The interpreter's script verbs (ScrWorld::Verb), bound to this manager by the constructor.
    static uint8_t VerbHook(void *Ctx, uint8_t Verb, uint32_t A, uint32_t B);

private:
    ScrReplyKind OutKind = ScrReplyKind::None;
    uint16_t OutLen = 0;
    uint16_t OutSlot = 0;
    uint8_t OutSmall[SCR_REPORT_SIZE] = {};

    // The registry generation whose addresses the slots hold (ScriptManage.h's Tick re-resolves the
    // dynamic links of every slot when it moves). It is INTERNAL on purpose: the card's item 4
    // ("expose the generation the slot was loaded under") is retired by the owner's 2026-12-05
    // rulings - a script carries no setup identity (> "as long the block ids, types and lengths
    // match"), and correctness comes from resolving a link against the live registry, so a changed
    // block is either still valid and the script runs, or it faults with the block and field named.
    // Nothing the app can read from a counter would tell it more than the load's refusal and the
    // access fault already do.
    uint32_t RegistryGen = 0;

    // The in-flight CID 7 stream.
    uint16_t WriteSlot = 0;
    uint16_t WriteFirst = 0;
    uint16_t WriteCount = 0;
    uint16_t WriteMoved = 0;

    void ReplyBytes(const uint8_t *Bytes, uint16_t Len);
    void ReplyCode(uint8_t Code) { ReplyBytes(&Code, 1); }
    void ReplyLoad(uint8_t Code, uint16_t Item);
    void ReplyReport(const ScrSlot &S);
    void ReplyAccessFault(const ScrSlot &S);
    void ReplySlotMap();
    void ReplyInternal(const ScrSlot &S);
};

inline ScriptManager::ScriptManager() {
    World.Ctx = this;
    World.Verb = &ScriptManager::VerbHook;
}

inline ScrSlot *ScriptManager::Loaded(uint16_t Id) const {
    ScrSlot *S = At(Id);
    return (S && S->Cells) ? S : nullptr;
}

inline void ScriptManager::ReplyBytes(const uint8_t *Bytes, uint16_t Len) {
    OutKind = ScrReplyKind::Small;
    OutLen = Len;
    for (uint16_t i = 0; i < Len && i < SCR_REPORT_SIZE; ++i) OutSmall[i] = Bytes[i];
}

inline void ScriptManager::ReplyLoad(uint8_t Code, uint16_t Item) {
    const uint8_t B[3] = { Code, (uint8_t)(Item & 0xFFu), (uint8_t)(Item >> 8) };
    ReplyBytes(B, 3);
}

// The report record (spec "Report Record"): the instruction pointer is an instruction index in the
// loaded body, 0xFFFF when a fault is outside any instruction, and a load-failed slot carries the
// refusal instead - Error = the refusal code, Word = its item.
inline void ScriptManager::ReplyReport(const ScrSlot &S) {
    const bool Failed = S.State == (uint8_t)ScrState::LoadFailed;
    const bool Faulted = S.State == (uint8_t)ScrState::Error;
    uint32_t Error = 0;
    uint16_t Word = SCR_NO_INSTRUCTION;
    uint8_t Depth = S.CallDepth;
    if (Failed) {
        Error = S.FaultCode;
        Word = S.FaultIp;
        Depth = 0;
    } else if (Faulted) {
        Error = S.FaultCode;
        Word = S.FaultIp;
        Depth = S.FaultDepth;
    } else {
        Word = S.Ip;
    }
    uint8_t B[SCR_REPORT_SIZE];
    B[SCR_REPORT_OFF_STATE] = S.State;
    B[SCR_REPORT_OFF_DEPTH] = Depth;
    B[SCR_REPORT_OFF_WORD] = (uint8_t)(Word & 0xFFu);
    B[SCR_REPORT_OFF_WORD + 1] = (uint8_t)(Word >> 8);
    for (uint8_t k = 0; k < 4; ++k) B[SCR_REPORT_OFF_ERROR + k] = (uint8_t)(Error >> (8u * k));
    ReplyBytes(B, SCR_REPORT_SIZE);
}

inline void ScriptManager::ReplySlotMap() {
    OutKind = ScrReplyKind::SlotMap;
    OutLen = (uint16_t)(2u * SCR_MAX_SLOTS);
}

// CID 8: the access fault's names. Every byte is 0 at a slot whose fault is not an access fault, so
// a reader cannot mistake a plain fault for block 0 field 0.
inline void ScriptManager::ReplyAccessFault(const ScrSlot &S) {
    uint8_t B[SCR_ACCESS_REPORT_SIZE] = {};
    if (S.State == (uint8_t)ScrState::Error && S.FaultCode == SCR_ERR_ACCESS) {
        B[0] = S.FaultLink;
        B[1] = S.FaultReason;
        B[2] = (uint8_t)(S.FaultBlock & 0xFFu);
        B[3] = (uint8_t)(S.FaultBlock >> 8);
        B[4] = (uint8_t)(S.FaultField & 0xFFu);
        B[5] = (uint8_t)(S.FaultField >> 8);
    }
    ReplyBytes(B, SCR_ACCESS_REPORT_SIZE);
}

inline void ScriptManager::ReplyInternal(const ScrSlot &S) {
    OutKind = ScrReplyKind::Internal;
    OutSlot = S.Slot;
    OutLen = (uint16_t)(2u + 4u * S.CellCount + 1u + 4u * S.StackTop + 1u + 2u * S.CallDepth);
}

inline uint8_t ScriptManager::ReplyByte(uint16_t Index) const {
    switch (OutKind) {
        case ScrReplyKind::Small:
            return Index < SCR_REPORT_SIZE ? OutSmall[Index] : 0;
        case ScrReplyKind::SlotMap: {
            // A file id per slot, 0xFFFF when the slot holds nothing (a load-failed slot holds its
            // refusal record, so it reports the file the refusal names - see the reading above).
            const ScrSlot *S = Slots.Entry[Index >> 1];
            const uint16_t Id = S ? S->FileId : (uint16_t)0xFFFF;
            return (uint8_t)((Index & 1u) ? (Id >> 8) : (Id & 0xFFu));
        }
        case ScrReplyKind::Internal: {
            const ScrSlot *S = At(OutSlot);
            if (!S) return 0;
            uint32_t Off = Index;
            if (Off < 2u) return (uint8_t)(Off ? (S->CellCount >> 8) : (S->CellCount & 0xFFu));
            Off -= 2u;
            if (Off < 4u * S->CellCount) {
                const uint32_t V = S->Cells[Off >> 2];
                return (uint8_t)((V >> (8u * (Off & 3u))) & 0xFFu);
            }
            Off -= 4u * S->CellCount;
            if (Off == 0u) return S->StackTop;
            Off -= 1u;
            if (Off < 4u * S->StackTop) {
                const uint32_t V = S->Stack[Off >> 2];
                return (uint8_t)((V >> (8u * (Off & 3u))) & 0xFFu);
            }
            Off -= 4u * S->StackTop;
            if (Off == 0u) return S->CallDepth;
            Off -= 1u;
            if ((Off >> 1) >= SCR_CALL_DEPTH) return 0;
            const uint16_t V = S->CallStack[Off >> 1];
            return (uint8_t)((Off & 1u) ? (V >> 8) : (V & 0xFFu));
        }
        default:
            return 0;
    }
}

// ---- Load, unload, state ------------------------------------------------------
inline uint8_t ScriptManager::Load(uint16_t FileId, uint16_t SlotId, uint16_t &Item) {
    const ScrResult R = ScrLoad(Io, Slots, FileId, SlotId);
    Item = R.Item;
    // A load resolves every link at its own registry generation, so it is current by construction;
    // the pass only re-resolves what a LATER change made stale. Nothing to do here.
    return R.Code;
}

inline uint8_t ScriptManager::Unload(uint16_t SlotId) {
    // A load-failed slot holds a reservation and nothing else; unloading it is the only way it
    // leaves (spec "States").
    if (!At(SlotId)) return SCR_REFUSE_ID;
    ScrUnload(Io, Slots, SlotId);
    return SCR_REFUSE_NONE;
}

inline uint8_t ScriptManager::SetState(uint16_t SlotId, uint8_t Action) {
    ScrSlot *S = Loaded(SlotId);
    if (!S) return SCR_REFUSE_ID;
    switch (Action) {
        case ScrActionStart:
            // "Start clears the fault and restarts at instruction 0" - the pointer, the operation
            // stack and the call depth with it (spec "Faults", card's CID 4).
            ScrSlotStart(*S);
            return SCR_REFUSE_NONE;
        case ScrActionStop:
            S->State = (uint8_t)ScrState::Stopped;
            S->Ip = 0;
            S->StackTop = 0;
            S->CallDepth = 0;
            S->FaultCode = SCR_ERR_NONE;
            S->FaultIp = SCR_NO_INSTRUCTION;
            S->FaultDepth = 0;
            S->FaultLink = 0;
            S->FaultReason = 0;
            S->FaultBlock = 0;
            S->FaultField = 0;
            S->WaitKind = SCR_WAIT_NONE;
            S->WakeMs = 0;
            return SCR_REFUSE_NONE;
        case ScrActionPause:
            if (S->State != (uint8_t)ScrState::Running && S->State != (uint8_t)ScrState::Waiting)
                return SCR_REFUSE_OPERAND; // nothing to pause (READING)
            S->State = (uint8_t)ScrState::Paused;
            S->WaitKind = SCR_WAIT_NONE;
            return SCR_REFUSE_NONE;
        case ScrActionResume:
            if (S->State != (uint8_t)ScrState::Paused) return SCR_REFUSE_OPERAND; // (READING)
            S->State = (uint8_t)ScrState::Running;
            return SCR_REFUSE_NONE;
        default:
            return SCR_REFUSE_OPERAND;
    }
}

// ---- The pass and the boot load -----------------------------------------------
inline void ScriptManager::Tick(uint32_t NowMs) {
    // A registry change re-resolves the dynamic links of every slot ONCE, here, before anything is
    // dispatched - the owner's rule (2026-12-05): "resolve on registry change ... but only dynamic
    // facing links". A static block's address cannot move, so its link is never touched. One
    // comparison per pass when nothing changed.
    if (World.Generation) {
        const uint32_t Gen = World.Generation(World.Ctx);
        if (Gen != RegistryGen) {
            RegistryGen = Gen;
            for (uint16_t Id = 0; Id < SCR_MAX_SLOTS; ++Id) {
                ScrSlot *S = Slots.Entry[Id];
                if (!S || !S->Links) continue;
                ScrRelinkDynamic(Io, *S, World);
            }
        }
    }
    // Slot order, every slot, nothing skipped (spec "Slot Order"): a lower slot's write reaches its
    // fields at the end of its own dispatch, so a higher slot in this same pass sees it.
    for (uint16_t Id = 0; Id < SCR_MAX_SLOTS; ++Id) {
        ScrSlot *S = Slots.Entry[Id];
        if (!S || !S->Cells) continue; // empty, or a load-failed record with no body
        ScrTick(*S, NowMs, World);
    }
}

inline bool ScriptManager::LoadIfBoot(uint16_t FileId) {
    uint32_t Bytes = 0;
    if (!Io.Size || !Io.Read || FileId >= SCR_MAX_FILES) return false;
    if (!Io.Size(Io.Ctx, FileId, Bytes) || Bytes < 2) return false;
    uint8_t Hdr[2];
    if (!Io.Read(Io.Ctx, FileId, 0, Hdr, 2)) return false;
    const uint16_t Properties = ScrRd16(Hdr);
    if ((Properties & SCR_PROP_LOAD_ON_BOOT) == 0) return false;
    if (ScrPropLibrary(Properties)) return false; // a library is not a script (READING)
    uint16_t Item = 0;
    return Load(FileId, ScrPropSlot(Properties), Item) == SCR_REFUSE_NONE;
}

// The script verbs: the same three entry points the CIDs use, so a script's LoadScript(start 1) and
// the app's CID 1 cannot disagree. The answer is the phrase's own - a refusal code for a load or an
// unload, a result code otherwise (spec "Service").
inline uint8_t ScriptManager::VerbHook(void *Ctx, uint8_t Verb, uint32_t A, uint32_t B) {
    ScriptManager *M = (ScriptManager *)Ctx;
    switch (Verb) {
        case ScrVerbLoad: {
            if (A >= SCR_MAX_FILES || B >= SCR_MAX_SLOTS) return SCR_REFUSE_OPERAND;
            uint16_t Item = 0;
            return M->Load((uint16_t)A, (uint16_t)B, Item);
        }
        case ScrVerbUnload:
            return M->Unload((uint16_t)A);
        case ScrVerbStart:
            return M->SetState((uint16_t)A, ScrActionStart);
        case ScrVerbStop:
            return M->SetState((uint16_t)A, ScrActionStop);
        case ScrVerbPause:
            return M->SetState((uint16_t)A, ScrActionPause);
        case ScrVerbResume:
            return M->SetState((uint16_t)A, ScrActionResume);
        default:
            return SCR_REFUSE_OPERAND;
    }
}

// ---- The management CIDs ------------------------------------------------------
inline ScrAnswer ScriptManager::Handle(uint8_t Cid, const uint8_t *P, uint16_t Len, uint16_t Frag,
                                       uint16_t Frags) {
    OutKind = ScrReplyKind::None;
    OutLen = 0;

    switch (Cid) {
        case SCR_CID_SLOT_MAP: // CID 0: the slot map, fragmented by the device layer
            ReplySlotMap();
            return ScrAnswer::Ok;

        case SCR_CID_LOAD: { // CID 1: file id (u16), slot (u8) -> refusal code (u8), item (u16)
            if (Len < 3) return ScrAnswer::Fail;
            const uint16_t FileId = ScrRd16(P);
            const uint16_t SlotId = P[2];
            uint16_t Item = 0;
            const uint8_t Code = Load(FileId, SlotId, Item);
            ReplyLoad(Code, Item);
            return ScrAnswer::Ok;
        }

        case SCR_CID_UNLOAD: { // CID 2: script id -> result code
            if (Len < 1) return ScrAnswer::Fail;
            ReplyCode(Unload(P[0]));
            return ScrAnswer::Ok;
        }

        case SCR_CID_REPORT: { // CID 3: script id -> the 8-byte report record
            if (Len < 1) return ScrAnswer::Fail;
            ScrSlot *S = At(P[0]);
            if (!S) return ScrAnswer::Fail;
            ReplyReport(*S);
            return ScrAnswer::Ok;
        }

        case SCR_CID_SET_STATE: { // CID 4: script id, action -> result code
            if (Len < 2) return ScrAnswer::Fail;
            if (!At(P[0])) return ScrAnswer::Fail;
            ReplyCode(SetState(P[0], P[1]));
            return ScrAnswer::Ok;
        }

        case SCR_CID_INTERNAL: { // CID 5: script id -> cells, stack and call stack, streamed
            if (Len < 1) return ScrAnswer::Fail;
            ScrSlot *S = Loaded(P[0]);
            if (!S) return ScrAnswer::Fail;
            ReplyInternal(*S);
            return ScrAnswer::Ok;
        }

        case SCR_CID_MOVE: { // CID 6: script id, instruction index (u16) -> result code
            if (Len < 3) return ScrAnswer::Fail;
            ScrSlot *S = Loaded(P[0]);
            if (!S) return ScrAnswer::Fail;
            const uint16_t Index = ScrRd16(P + 1);
            if (Index >= S->InstructionCount) {
                ReplyCode(SCR_REFUSE_OPERAND);
                return ScrAnswer::Ok;
            }
            S->Ip = Index;
            ReplyCode(SCR_REFUSE_NONE);
            return ScrAnswer::Ok;
        }

        case SCR_CID_WRITE_CELLS: { // CID 7: [slot, first cell, count, cells...] streamed
            if (Frag == 0) {
                if (Len < 4) return ScrAnswer::Fail; // slot, first cell, count
                ScrSlot *S = Loaded(P[0]);
                if (!S) return ScrAnswer::Fail;
                const uint16_t First = ScrRd16(P + 1);
                const uint16_t Count = P[3];
                if (Count == 0 || (uint32_t)First + Count > S->CellCount) {
                    // A range outside the cell space is the spec's SCRIPT_REFUSE_OPERAND.
                    ReplyCode(SCR_REFUSE_OPERAND);
                    return ScrAnswer::Ok;
                }
                WriteSlot = S->Slot;
                WriteFirst = First;
                WriteCount = Count;
                WriteMoved = 0;
                P += 4;
                Len = (uint16_t)(Len - 4);
            } else {
                // A middle fragment of a stream that was never opened, or whose slot went away.
                if (!Loaded(WriteSlot) || WriteCount == 0) return ScrAnswer::Fail;
            }

            const uint16_t Cells = (uint16_t)(Len / 4u);
            if ((Len & 3u) != 0 || (uint32_t)WriteMoved + Cells > WriteCount) {
                // More (or half a) cell than the count allows: refuse and abandon the stream rather
                // than clipping it - a clipped write would leave the app's offset ahead of the
                // device's.
                WriteCount = 0;
                ReplyCode(SCR_REFUSE_OPERAND);
                return ScrAnswer::Ok;
            }
            ScrSlot *S = At(WriteSlot);
            if (!S || !S->Cells) {
                WriteCount = 0;
                return ScrAnswer::Fail;
            }
            for (uint16_t i = 0; i < Cells; ++i)
                S->Cells[WriteFirst + WriteMoved + i] = ScrRd32(P + 4u * i);
            WriteMoved = (uint16_t)(WriteMoved + Cells);

            if (Frag + 1u >= Frags) {
                const bool Whole = WriteMoved == WriteCount;
                WriteCount = 0;
                ReplyCode(Whole ? SCR_REFUSE_NONE : SCR_REFUSE_OPERAND);
                return ScrAnswer::Ok;
            }
            ReplyCode(SCR_REFUSE_NONE);
            return ScrAnswer::Ok;
        }

        case SCR_CID_ACCESS_FAULT: { // CID 8: script id -> the access fault's block, count, reason
            if (Len < 1) return ScrAnswer::Fail;
            const ScrSlot *S = At(P[0]);
            if (!S) return ScrAnswer::Fail;
            ReplyAccessFault(*S);
            return ScrAnswer::Ok;
        }

        default:
            return ScrAnswer::Fail;
    }
}

#endif // SCR_MANAGE_H
#endif // USE_SCRIPTS
