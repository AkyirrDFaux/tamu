#pragma once

// The script service on the device: the management layer (Core/Services/ScriptManage.h) bound to
// Storage, Register and Log, and the frame-level half of management CIDs 0-7.
//
// The manager is device-free on purpose - it takes a byte source (ScrIo) and a world (ScrWorld) -
// so the native suite drives the very code that builds the reply bytes (test/native/
// script_mgmt_test.cpp). This header is the thin binding: SCR_XXX files come from the file table,
// a block field comes from Register's metadata and data, a log entry from ReportLog, and CID 0 and
// CID 5 are turned into FRAG streams a fragment at a time.
//
// ===== Field widths =====
//
// Register holds a field's length in BYTES; a script's cell is 4 bytes, so a field occupies
// ScrCellSpan(bytes) cells (ScriptFile.h). A read copies the field's bytes into the low bytes of
// those cells and zeroes the tail; a write hands the same bytes back through Register's own write
// path, so a write binding runs the field's triggers and persistence exactly like a register write.
//
// ===== What is not here =====
//
// A field on ANOTHER device (ReadFieldForeign / WriteFieldForeign) is answered SCRIPT_ERR_REGISTER:
// the asynchronous half - park the slot, send the request, route the reply back through the script
// TRID range and time it out at 500 ms - is not in this build. The interpreter already carries the
// status-word path it needs (a foreign access that cannot complete is a status, never a fault), so
// the only thing missing is the request/reply plumbing.

#ifdef USE_SCRIPTS
#ifndef SCR_DEVICE_H
#define SCR_DEVICE_H

#include <cstring>

#include "Core/Functions/Packet.h"
#include "Core/Functions/Log.h"           // ReportLog
#include "Core/Functions/MemoryBackup.h"  // SendResponse, SendFragFragment, RespondStatus
#include "Core/Functions/Storage.h"       // the file table (SCR_XXX files)
#include "Core/Functions/MemoryTypes.h"   // ValueInfo, FieldResult
#include "Core/Services/Register.h"       // BlockInfo -> metadata and data (RegisterResolve...)
#include "Core/Services/ScriptManage.h"
#include "Core/Services/ScriptReply.h" // the fragment cut the native suite drives
#ifdef USE_RENDER
#include "Core/Services/Render.h" // RenderSvc.Store: the buffers the display already draws
#endif

// `SCR_XXX` (7 chars, space-padded) <-> file id, the naming the app writes. Kept here rather than
// borrowed from the previous format's service so the new path has no dependency on it.
inline void ScrFileName(uint16_t FileId, char Out[8]) {
    static const char Hex[] = "0123456789ABCDEF";
    Out[0] = 'S'; Out[1] = 'C'; Out[2] = 'R'; Out[3] = '_';
    Out[4] = Hex[(FileId >> 8) & 0x0F];
    Out[5] = Hex[(FileId >> 4) & 0x0F];
    Out[6] = Hex[FileId & 0x0F];
    Out[7] = ' ';
}
inline uint16_t ScrFileIdFromName(const char Name[8]) {
    if (Name[0] != 'S' || Name[1] != 'C' || Name[2] != 'R' || Name[3] != '_') return 0xFFFF;
    uint16_t Id = 0;
    for (int i = 4; i <= 6; ++i) {
        const char C = Name[i];
        uint8_t Digit;
        if (C >= '0' && C <= '9') Digit = (uint8_t)(C - '0');
        else if (C >= 'A' && C <= 'F') Digit = (uint8_t)(C - 'A' + 10);
        else if (C >= 'a' && C <= 'f') Digit = (uint8_t)(C - 'a' + 10);
        else return 0xFFFF;
        Id = (uint16_t)((Id << 4) | Digit);
    }
    return Id;
}

class ScriptDeviceService
{
public:
    ScriptDeviceService() {
        // The file source and the binding metadata.
        Mgr.Io.Ctx = nullptr;
        Mgr.Io.Size = &ScriptDeviceService::IoSize;
        Mgr.Io.Read = &ScriptDeviceService::IoRead;
        Mgr.Io.ResolveLink = &ScriptDeviceService::ResolveLink;
        Mgr.Io.Warn = &ScriptDeviceService::IoWarn;
        Mgr.Io.Alloc = nullptr; // malloc/free
        Mgr.Io.Free = nullptr;
        // The world. Ctx stays the manager's own, which is what its Verb trampoline expects; these
        // hooks reach Storage and Register through the globals.
        Mgr.World.FieldCount = &ScriptDeviceService::WorldFieldCount;
        Mgr.World.FieldRead = &ScriptDeviceService::WorldFieldRead;
        Mgr.World.FieldWrite = &ScriptDeviceService::WorldFieldWrite;
        Mgr.World.ResolveLink = &ScriptDeviceService::ResolveLink;
        Mgr.World.BlockDynamic = &ScriptDeviceService::WorldBlockDynamic;
        Mgr.World.Generation = &ScriptDeviceService::WorldGeneration;
        Mgr.World.Log = &ScriptDeviceService::WorldLog;
        Mgr.World.Info = &ScriptDeviceService::WorldInfo;
#ifdef USE_RENDER
        // The render editing instructions (Script.md, Service 0x9000-0x9300): the script machine's
        // four operations reach the store the display draws, by index, handle and operand word.
        Mgr.World.Render = &ScriptDeviceService::WorldRender;
#endif
    }

    ScriptManager Mgr;

    // The Script service's command dispatch (Core/Functions/Dispatcher.h routes CIDs 0-7 here).
    bool Handle(const PacketFrame &Frame);

    // One main-loop pass, after the subscription tick (spec "One Pass").
    void Tick(uint32_t NowMs) { Mgr.Tick(NowMs); }

    // Loads every stored SCR_XXX that declares Load on boot, into the slot it declares.
    void BootLoad();

private:
    // ---- ScrIo: the file table ------------------------------------------------
    static bool IoSize(void *Ctx, uint16_t FileId, uint32_t &Bytes) {
        (void)Ctx;
        char Name[8];
        ScrFileName(FileId, Name);
        uint32_t Offset = 0;
        return Storage.GetFileInfo(Name, &Offset, &Bytes);
    }
    static bool IoRead(void *Ctx, uint16_t FileId, uint32_t Offset, void *Dst, uint32_t Len) {
        (void)Ctx;
        char Name[8];
        ScrFileName(FileId, Name);
        const uint32_t Got = Storage.ReadFromFile(Name, Offset, Len, (char *)Dst);
        return Got == Len;
    }
    // A link names a block index and a Field&Key; Register holds whether the field is there, its
    // metadata and a pointer to its value - which is what the slot's address table keeps. `Why`
    // separates the two halves the load must tell apart: the block is not registered, or it is and
    // the field or key is not on it. The same function is the world's ResolveLink, so a link is
    // resolved by exactly the code that checked it.
    static bool ResolveLink(void *Ctx, uint16_t Block, uint16_t Field, ValueInfo &Meta, uint8_t *&Data,
                            uint8_t &Why) {
        (void)Ctx;
        const uint32_t Target = ((uint32_t)Block << 16) | Field;
        FieldResult Fr;
        if (!RegisterResolveByBlockInfo(Target, Fr) || !Fr.Data || !ValueReadable(Fr.Descriptor)) {
            Why = Register.BlockRegistered(Target) ? SCR_BIND_NO_FIELD : SCR_BIND_NO_BLOCK;
            return false;
        }
        Meta = Fr.Descriptor;
        Data = (uint8_t *)Fr.Data;
        Why = SCR_BIND_OK;
        return true;
    }
    static void IoWarn(void *Ctx, uint8_t Code, uint16_t Item) {
        (void)Ctx;
        // The description block's hash disagrees with the body: logged, and the load proceeds
        // (spec load order step 15).
        DeviceLog("SCRIPT", "file %u: body hash differs from its description (warning %u)",
                  (unsigned)Item, (unsigned)Code);
        ReportLog(MakeLog(false, (uint16_t)ServiceType::Script, Code, 0), PRIORITY_LOG);
    }

    // ---- ScrWorld: fields, the log, ReportInfo --------------------------------
    // A registry change is what a link's address has to follow. `BlockDynamic` reads the register's
    // own ranges (BlockTypeRange), so the script layer carries none of them; the generation is the
    // registry's structural counter (Core/Functions/MemoryBlocks.h).
    static bool WorldBlockDynamic(void *Ctx, uint16_t Block) {
        (void)Ctx;
        return BlockTypeRange::IsDynamic(ScrBlockType(Block));
    }
    static uint32_t WorldGeneration(void *Ctx) {
        (void)Ctx;
        return BlockRegistryGeneration;
    }
    static bool WorldFieldCount(void *Ctx, uint16_t Device, uint32_t Target, uint16_t &Cells) {
        (void)Ctx;
        if (Device != 0) return false; // a foreign field is not reachable in this build
        FieldResult Fr;
        if (!RegisterResolveByBlockInfo(Target, Fr) || !Fr.Data) return false;
        Cells = ScrCellSpan(Fr.Descriptor.Size);
        return Cells != 0;
    }
    static uint8_t WorldFieldRead(void *Ctx, uint16_t Device, uint32_t Target, uint32_t *Cells,
                                  uint16_t Count) {
        (void)Ctx;
        if (Device != 0) return SCR_ERR_REGISTER; // see the header: foreign I/O is not wired
        FieldResult Fr;
        if (!RegisterResolveByBlockInfo(Target, Fr) || !Fr.Data) return SCR_ERR_REGISTER;
        if (!ValueReadable(Fr.Descriptor)) return SCR_ERR_REGISTER;
        // The field's bytes are the low bytes of its cells, little endian; the tail of the last
        // cell is not the field's, so it is cleared rather than read as garbage.
        memset(Cells, 0, (size_t)Count * 4u);
        uint32_t Bytes = (uint32_t)Count * 4u;
        if (Bytes > Fr.Descriptor.Size) Bytes = Fr.Descriptor.Size;
        memcpy(Cells, Fr.Data, Bytes);
        return SCR_ERR_NONE;
    }
    static uint8_t WorldFieldWrite(void *Ctx, uint16_t Device, uint32_t Target, const uint32_t *Cells,
                                   uint16_t Count) {
        (void)Ctx;
        if (Device != 0) return SCR_ERR_REGISTER;
        FieldResult Fr;
        if (!RegisterResolveByBlockInfo(Target, Fr) || !Fr.Data) return SCR_ERR_REGISTER;
        if (!ValueReadable(Fr.Descriptor)) return SCR_ERR_REGISTER;
        // The FOREIGN half of the instruction set (ReadFieldForeign / WriteFieldForeign), which is
        // not wired to another device in this build. A local access never comes through here: it is
        // a copy to the slot's resolved address, which is why Register's trigger and persistence
        // paths do not run for a script's write (a script writes the field's memory; a register
        // write still runs them).
        if (Fr.Descriptor.Size > VALUE_PAD_MAX) return SCR_ERR_REGISTER;
        uint8_t Buf[VALUE_PAD_MAX];
        memcpy(Buf, Fr.Data, Fr.Descriptor.Size);
        uint32_t Bytes = (uint32_t)Count * 4u;
        if (Bytes > Fr.Descriptor.Size) Bytes = Fr.Descriptor.Size;
        memcpy(Buf, Cells, Bytes);
        if (!RegisterSetByBlockInfo(Target, Fr.Descriptor, Buf, Fr.Descriptor.Size))
            return SCR_ERR_REGISTER;
        return SCR_ERR_NONE;
    }
    static void WorldLog(void *Ctx, uint32_t Code) {
        (void)Ctx;
        // A `Log` instruction's code, or a fault's. The record carries the code; the text line is
        // for the console reader.
        DeviceLog("SCRIPT", "log 0x%08X", (unsigned)Code);
        ReportLog(MakeLog(false, (uint16_t)ServiceType::Script, Code, 0), PRIORITY_LOG);
    }
    static void WorldInfo(void *Ctx, const ScrSlot &S) {
        (void)Ctx;
        DeviceLog("SCRIPT", "slot %u: state %u ip %u depth %u", (unsigned)S.Slot,
                  (unsigned)S.State, (unsigned)S.Ip, (unsigned)S.CallDepth);
    }
#ifdef USE_RENDER
    // The four render editing instructions (RenderEdit.h): one store, the one the render service
    // owns, so a script edits the very buffer a display block draws.
    static bool WorldRender(void *Ctx, uint8_t Op, uint32_t Index, uint32_t Handle, uint32_t Word,
                            uint32_t Value, const uint8_t *Instruction, uint16_t Length,
                            uint32_t *Out, uint8_t &Cause) {
        (void)Ctx;
        return RenderEdit(RenderSvc.Store, Op, Index, Handle, Word, Value, Instruction, Length, Out,
                          Cause);
    }
#endif
};

// One instance per binary, in Core/Services/ (like Script, StorageSvc, Register).
ScriptDeviceService ScriptMgmt;

inline bool ScriptDeviceService::Handle(const PacketFrame &Frame) {
    if (Frame.Flags & FLAG_TYPE) return true; // a response is not a command

    const uint8_t Cid = GetServiceCID(Frame.Cmd);
    if (Cid > SCR_CID_ACCESS_FAULT) {
        RespondStatus(Frame, false);
        return true;
    }

    const uint8_t *Payload = Frame.Payload;
    uint16_t Len = PayloadBytes(Frame);
    uint16_t Frag = 0, Frags = 1;
    if (Frame.Flags & FLAG_FRAG) {
        // A streamed request (CID 7) carries its fragment position in front of the content.
        const PacketFragInfo Info = PacketGetFrag(Frame);
        if (Len < 4 || Info.Total == 0 || Info.Current >= Info.Total) {
            RespondStatus(Frame, false);
            return true;
        }
        Frag = Info.Current;
        Frags = Info.Total;
        Payload = Frame.Payload + 4;
        Len = (uint16_t)(Len - 4);
    }

    if (Mgr.Handle(Cid, Payload, Len, Frag, Frags) != ScrAnswer::Ok) {
        RespondStatus(Frame, false);
        return true;
    }

    const uint16_t Total = Mgr.ReplyLength();
    if (Cid == SCR_CID_SLOT_MAP || Cid == SCR_CID_INTERNAL) {
        // "Fragmentation, slot map" / "Fragmentation, Cell space, Operation stack, Call stack":
        // the reply is longer than one frame, so it goes out as FRAG fragments. CID 0 is a word
        // stream (a u16 per slot, 64 B a fragment); CID 5 mixes widths, so it uses the full content
        // size. The whole reply is rendered a byte at a time - no count-sized buffer exists. The
        // cut itself is ScrReplySplit (ScriptReply.h) so the native suite drives the same arithmetic.
        const ScrReplySplit Split = ScrReplySplitFor(Total, Cid == SCR_CID_SLOT_MAP);
        for (uint16_t F = 0; F < Split.Frags; ++F) {
            const uint16_t Off = ScrReplyFragOffset(Split, F);
            const uint16_t N = ScrReplyFragLen(Split, Total, F);
            uint8_t *Dst = TxFrame.Payload + 4;
            for (uint16_t i = 0; i < N; ++i) Dst[i] = Mgr.ReplyByte((uint16_t)(Off + i));
            SendFragFragment(Frame, F, Split.Frags, N);
        }
        return true;
    }

    // Every other reply is one frame: CID 1's code and item (3 B), a result code (1 B), or CID 3's
    // report record (8 B).
    uint8_t Reply[SCR_REPORT_SIZE];
    for (uint16_t i = 0; i < Total && i < SCR_REPORT_SIZE; ++i) Reply[i] = Mgr.ReplyByte(i);
    SendResponse(Frame, Reply, Total);
    return true;
}

inline void ScriptDeviceService::BootLoad() {
    // The file table is scanned rather than a fixed id range, so a script with a higher id is still
    // pre-loaded (the previous format's service did the same). The slot is the one the file
    // declares, never the identity slot or the first free one: a slot already occupied refuses the
    // load and is left untouched.
    Storage.ForEachFile([](const char Name[8]) {
        const uint16_t FileId = ScrFileIdFromName(Name);
        if (FileId == 0xFFFF) return;
        if (ScriptMgmt.Mgr.LoadIfBoot(FileId))
            DeviceLog("SCRIPT", "boot load '%.8s' into the slot it declares", Name);
    });
}

#endif // SCR_DEVICE_H
#endif // USE_SCRIPTS
