#pragma once

// Tick, boot load and the management commands (ScriptRuntime.h) - part of the script service.
//
// The per-pass scheduler, the response handler, BootLoad
// and the 0x050X service commands.
//
// Split out of Script.h; included by it in order so the whole service stays one
// translation unit. Wrapped in the same guard so it is a no-op without USE_SCRIPTS.

#ifdef USE_SCRIPTS

#include "Core/Services/ScriptDefs.h"
#include "Core/Services/ScriptProgram.h"
#include "Core/Services/ScriptVm.h"
#include "Core/Services/ScriptExec.h"

inline void ScriptService::Run(LoadedScript *Script, uint32_t NowMs) {
    uint16_t Steps = 0;
    while (Steps++ < SCRIPT_INSTR_BUDGET) {
        if (Script->LineCount == 0 || Script->Ic >= Script->LineCount) { Script->State = (uint8_t)ScriptState::Finished; return; }
        // One iteration per pass: a line already run in this tick yields the script to the next
        // tick instead of running twice (ScriptPassAlreadyRan - the same predicate over the same
        // TickCount as the per-line stamp this replaced).
        if (ScriptPassAlreadyRan(Script->PassMarks, Script->LineCount, Script->Pass, TickCount, Script->Ic)) return;
        bool Yield = false;
        uint8_t Err = ExecLine(Script, NowMs, Yield);
        if (Err) {
            // A run-time fault names the instruction behind it: the deepest frame's line (where
            // execution actually is) carries the offending Instruction symbol at start+destCount.
            // Its category/opcode encode through the single ScriptInstructionEncoding helper.
            const ScriptLineInfo &Ln = Script->Lines[Script->Ic];
            const uint8_t *Ins = Script->Instr + (size_t)(Ln.Start + Ln.DestCount) * 4;
            SetFault(Script, ScriptInstructionEncoding(Ins[1], Ins[2]), Err);
            return;
        }
        if (Yield) return;
        if (Script->State != (uint8_t)ScriptState::Running) return; // Finished/Error/Paused set by the op
    }
}

// Records a run-time fault into the CID 3 report bookkeeping and emits the run-time error log
// entry (Stage 1: a VM fault logs through the Log service). `Instruction` is the offending
// instruction's encoding from ScriptInstructionEncoding, or 0 for an engine-level fault - one
// that is not any instruction's doing. Setting the state clears the error, so SetState resets
// all of this bookkeeping along with the code.
inline void ScriptService::SetFault(LoadedScript *Script, uint32_t Instruction, uint32_t Err) {
    Script->ReportDepth = Script->CallDepth;
    Script->ReportLine = Script->Ic;
    Script->FaultInstruction = Instruction;
    Script->ErrorCode = Err;
    Script->State = (uint8_t)ScriptState::Error;
    ReportLog(MakeLog(false, (uint16_t)ServiceType::Script, Err, 0), PRIORITY_ERROR);
}

inline void ScriptService::Tick(uint32_t NowMs) {
    TickCount++;
    for (uint16_t Word = 0; Word < KScriptMaskWords; Word++) {
        uint64_t Mask = ActiveMask[Word];
        while (Mask) {
            uint16_t i = (uint16_t)(Word * 64 + __builtin_ctzll(Mask));
            Mask &= Mask - 1;
            LoadedScript *Script = Registry[i];
            if (!Script || !Script->Active) continue;
            if (Script->State == (uint8_t)ScriptState::Running) {
                Run(Script, NowMs);
            } else if (Script->State == (uint8_t)ScriptState::Waiting) {
                if (Script->PendingForeign) {
                    if ((int32_t)(NowMs - Script->PendingDeadline) >= 0) {
                        Script->PendingForeign = false;
                        // External-facing: a confirmation that never arrived carries
                        // SCRIPT_ERR_TIMEOUT into the line's destination and the script runs on
                        // (Docs/Services/Script.md "Error Model"). The same code the engine-level
                        // fault used, now delivered where the spec puts it.
                        CarryPendingResultCode(Script, SCRIPT_ERR_TIMEOUT);
                    }
                    continue;
                }
                if (Script->WaitingOnTime && (int32_t)(NowMs - Script->WaitUntil) >= 0) {
                    Script->WaitingOnTime = false;
                    Script->State = (uint8_t)ScriptState::Running;
                } else if (!Script->WaitingOnTime) {
                    Script->State = (uint8_t)ScriptState::Running; // WaitUntil: re-evaluate
                }
            }
        }
    }
}

// Handles a reply to a foreign register request. The reply echoes the script's TRID, so the
// Dispatcher routes it here by range instead of by ServiceType.
inline void ScriptService::HandleResponse(const PacketFrame &Frame) {
    uint16_t Trid = Frame.Trid;
    for (uint16_t Word = 0; Word < KScriptMaskWords; Word++) {
    uint64_t Mask = ActiveMask[Word];
    while (Mask) {
        uint16_t i = (uint16_t)(Word * 64 + __builtin_ctzll(Mask));
        Mask &= Mask - 1;
        LoadedScript *Script = Registry[i];
        if (!Script || !Script->Active || !Script->PendingForeign || Script->PendingTrid != Trid) continue;
        Script->PendingForeign = false;
        if (Script->PendingRead) {
            uint16_t Pb = PayloadBytes(Frame);
            if (Pb < 8) {
                // A malformed reply carries SCRIPT_ERR_REGISTER into the line's destination and
                // the script runs on: the external-facing family never faults, and a reply that
                // cannot be read is a failed access, not a program error. Same code as the
                // engine-level fault this replaces.
                CarryPendingResultCode(Script, SCRIPT_ERR_REGISTER);
                return;
            }
            ValueInfo Rm = *reinterpret_cast<const ValueInfo *>(Frame.Payload + 4);
            const uint8_t *Val = Frame.Payload + 8;
            uint8_t Avail = (uint8_t)(Pb - 8);
            uint16_t Vsz = Rm.Size;
            if (Vsz > Avail) Vsz = Avail;
            uint16_t Dtype = 0;
            uint8_t *Dest = nullptr;
            uint8_t Dsize = 0;
            if (ResolveDest(Script, Script->PendingDest, Dtype, Dest, Dsize))
                AssignResolved(Dtype, Dest, Dsize, Val, (uint8_t)Vsz, ValueInfoType(Rm.Type));
        }
        // Only a script still waiting on this confirmation resumes.
        if (Script->State == (uint8_t)ScriptState::Waiting)
            Script->State = (uint8_t)ScriptState::Running;
        return;
    }
    }
}

inline void ScriptService::SetState(LoadedScript *Script, uint8_t NewState) {
    if (NewState == (uint8_t)ScriptState::Running) {
        if (Script->State == (uint8_t)ScriptState::Stopped || Script->State == (uint8_t)ScriptState::Finished ||
            Script->State == (uint8_t)ScriptState::Error) {
            Script->Ic = 0;
            Script->CallDepth = 0;
        }
        Script->WaitingOnTime = false;
        Script->ErrorCode = SCRIPT_ERR_NONE;
        Script->FaultInstruction = 0;
        Script->ReportLine = 0;
        Script->ReportDepth = 0;
    } else if (NewState == (uint8_t)ScriptState::Stopped) {
        Script->Ic = 0;
        Script->CallDepth = 0;
        Script->WaitingOnTime = false;
        Script->ErrorCode = SCRIPT_ERR_NONE;
        Script->FaultInstruction = 0;
        Script->ReportLine = 0;
        Script->ReportDepth = 0;
    }
    // A manual state change abandons any outstanding foreign confirmation.
    if (NewState != (uint8_t)ScriptState::Waiting) Script->PendingForeign = false;
    Script->State = NewState;
}

// Boot: load every stored script flagged Load-on-boot; run those flagged Run-on-load.
// The lowest slot that holds no reservation (neither active nor load-failed), or MAX_SCRIPTS when
// all are in use. The per-word search is the host-testable ScriptLowestFreeBit helper. Bounded by
// MAX_SCRIPTS directly (not KScriptMaskWords, which is 0 when MAX_SCRIPTS is not a multiple of 64
// - e.g. the Valu's 16 slots).
inline uint16_t ScriptService::FreeSlot() {
    for (uint16_t Base = 0; Base < MAX_SCRIPTS; Base = (uint16_t)(Base + 64)) {
        uint64_t Occupied = 0;
        for (uint16_t b = 0; b < 64; b++) {
            uint16_t i = (uint16_t)(Base + b);
            if (i >= MAX_SCRIPTS) break;
            LoadedScript *Script = Registry[i];
            if (Script && ScriptSlotReserved(*Script)) Occupied |= (uint64_t)1 << b;
        }
        uint16_t Bit = ScriptLowestFreeBit(Occupied);
        if (Bit < 64) {
            uint16_t i = (uint16_t)(Base + Bit);
            if (i < MAX_SCRIPTS) return i;
        }
        if ((uint16_t)(MAX_SCRIPTS - Base) <= 64) break;
    }
    return MAX_SCRIPTS;
}

// Loads every stored `SCR_XXX` that declares load-on-boot (Docs/Services/Script.md). A boot
// load is the flag bit plus the uint8 slot in Properties bits 8-15: deterministic, not the
// identity slot or the first free one, so the file-to-slot mapping is known without asking the
// device. The storage file table is scanned rather than a fixed id range, so a script file with
// a higher id is still pre-loaded. Run-on-load is honoured by Load() itself.
inline void ScriptService::BootLoad() {
    // `this` capture: the registry and the helpers are members now.
    Storage.ForEachFile([this](const char Name[8]) {
        uint16_t FileId = FileIdFromName(Name);
        if (FileId == 0xFFFF) return;
        // Peek the header's 16-bit Properties word so the declared slot is known before the
        // load allocates anything (a non-boot file is skipped without being loaded).
        uint8_t Hdr[2];
        if (Storage.ReadFromFile(Name, 0, 2, (char *)Hdr) < 2) return;
        uint16_t Props = ScriptRd16(Hdr);
        if (!ScriptPropLoadOnBoot(Props)) return;
        uint16_t Slot = ScriptPropSlot(Props);
        if (Slot >= MAX_SCRIPTS) return;
        Load(FileId, Slot);
    });
}

// ===== Management commands (0x050X) =====
//
// They are no longer answered here. The new service owns the slot registry, the loader, the pass and
// the boot load (Core/Services/ScriptManage.h, bound to Storage/Register/Log by
// Core/Services/ScriptDevice.h, and routed by Core/Functions/Dispatcher.h), so the eight commands
// have exactly one implementation - the one the host suite drives in test/native/script_mgmt_test.cpp
// - and this class keeps only what the retired Scripts register range still asks of it.

#endif // USE_SCRIPTS
