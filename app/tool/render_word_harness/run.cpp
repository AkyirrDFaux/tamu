// The app's text compile, run by the firmware's real script machine against the real render store.
//
// This is the end-to-end the card asks for (t_49e897e0): the bodies are written by
// `compileScriptText` (`.dart_tool/hermes/renderword/emit.dart`), loaded here through the real
// `ScrLoad`, dispatched by the real `ScriptInterp`, and the render writing goes to
// `Render/RenderStore.h` through the real `RenderEdit` binding. The picture is drawn by the real
// pipeline (`Render/RenderRun.h`), so "the picture changes" is a comparison of pixel bytes and a
// coverage count, not a description of one.
//
//   g++ -std=c++17 -O1 -DTAMU_INT32_IS_INT -DUSE_SCRIPTS -I ../firmware/src \
//       -I ../firmware/test/native tool/render_word_harness/run.cpp \
//       -o .dart_tool/hermes/renderword/run
//   .dart_tool/hermes/renderword/run
//
// Its three images are written by `tool/render_word_harness/emit.dart`; see `tool/README.md`.

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "Core/Types/Enums.h"
#include "Blocks/DeviceInfo.h"
#include "Core/Functions/Packet.h"

// ---- Device-layer stubs: nothing here touches the rig -----------------------
DeviceStatusStruct DeviceStatus;
PacketFrame TxFrame;
void DispatchPacket(const PacketFrame &) {}
uint32_t TimeFromBoot() { return 0; }
void DeviceLog(const char *, const char *, ...) {}

#include "Core/Services/RenderEdit.h"
#include "Core/Services/ScriptInterp.h" // the interpreter, and RenderEdit.h through it
#include "Render/RenderStore.h"         // the store the display draws
#include "Render/RenderRun.h"           // the picture

#include "fake_flash.h" // the NOR store the store's Save/Load name, unused here
#include "check.h"

static const uint16_t PanelW = 8;
static const uint16_t PanelH = 8;

// ---- One instruction as bytes (Render.md, "Instruction Format") --------------
struct Ins {
    std::vector<uint8_t> B;
    Ins(uint8_t Op, uint8_t Words) {
        B.push_back(Op);
        B.push_back(Words);
        B.push_back(0);
        B.push_back(0);
    }
    Ins &word(uint32_t W) {
        for (int i = 0; i < 4; ++i) B.push_back((uint8_t)((W >> (8 * i)) & 0xFF));
        return *this;
    }
};

// Q16.16
static uint32_t Q(double V) { return (uint32_t)(int32_t)(V * 65536.0); }

static uint16_t StoreTableLast(RenderStore &Store, uint8_t Index) {
    std::vector<RenderHandleEntry> Entries(RenderStoreTableCapacity);
    RenderTable Table;
    Table.Entries = Entries.data();
    Table.Capacity = (uint16_t)Entries.size();
    RenderRefusalInfo Refusal;
    if (!RenderDecode(Store.Buffer(Index), Store.Length(Index), Store.Length(Index), Table, Refusal))
        return 0;
    return Table.Count ? Table.Entries[Table.Count - 1].Handle : 0;
}

static bool Append(RenderStore &Store, uint8_t Index, const Ins &Instruction, uint16_t *Handle) {
    RenderStoreRefusalInfo Refusal;
    return Store.Push(Index, StoreTableLast(Store, Index), Instruction.B.data(),
                      (uint16_t)Instruction.B.size(), Handle, Refusal);
}

// ---- The machine: a store, a loaded slot and the render binding -------------
struct Machine {
    RenderStore Store;
    ScrSlotTable Slots;
    uint32_t Logs = 0;
    std::vector<uint16_t> Ids;
    std::vector<std::vector<uint8_t>> Bytes;
    std::vector<std::string> Paths;

    Machine() { Store.Reset(); }

    bool AddFile(uint16_t Id, const std::string &Path) {
        std::ifstream In(Path, std::ios::binary);
        if (!In) {
            std::printf("    cannot open %s\n", Path.c_str());
            return false;
        }
        std::vector<uint8_t> Body((std::istreambuf_iterator<char>(In)),
                                  std::istreambuf_iterator<char>());
        Ids.push_back(Id);
        Bytes.push_back(Body);
        Paths.push_back(Path);
        return true;
    }

    const std::vector<uint8_t> *Find(uint16_t Id) {
        for (size_t i = 0; i < Ids.size(); ++i)
            if (Ids[i] == Id) return &Bytes[i];
        return nullptr;
    }

    static bool FileSize(void *Ctx, uint16_t Id, uint32_t &Out) {
        Machine *M = (Machine *)Ctx;
        const std::vector<uint8_t> *B = M->Find(Id);
        if (!B) return false;
        Out = (uint32_t)B->size();
        return true;
    }
    static bool FileRead(void *Ctx, uint16_t Id, uint32_t Offset, void *Dst, uint32_t Len) {
        Machine *M = (Machine *)Ctx;
        const std::vector<uint8_t> *B = M->Find(Id);
        if (!B || Offset > B->size() || Len > B->size() - Offset) return false;
        if (Len) memcpy(Dst, B->data() + Offset, Len);
        return true;
    }
    static void WorldLog(void *Ctx, uint32_t Code) { ((Machine *)Ctx)->Logs = Code; }
    static bool WorldRender(void *Ctx, uint8_t Op, uint32_t Index, uint32_t Handle, uint32_t Word,
                            uint32_t Value, const uint8_t *Instruction, uint16_t Length,
                            uint32_t *Out, uint8_t &Cause) {
        return RenderEdit(((Machine *)Ctx)->Store, Op, Index, Handle, Word, Value, Instruction,
                          Length, Out, Cause);
    }

    ScrWorld World() {
        ScrWorld W;
        W.Ctx = this;
        W.Log = WorldLog;
        W.Render = WorldRender;
        return W;
    }

    ScrSlot *Load(uint16_t FileId, uint16_t Slot) {
        ScrIo Io;
        Io.Ctx = this;
        Io.Size = FileSize;
        Io.Read = FileRead;
        ScrResult R = ScrLoad(Io, Slots, FileId, Slot);
        if (R.Code != SCR_REFUSE_NONE || !R.Slot) {
            std::printf("    load of file %u refused: code %u\n", (unsigned)FileId, (unsigned)R.Code);
            return nullptr;
        }
        ScrSlotStart(*R.Slot);
        return R.Slot;
    }

    bool Draw(uint8_t Index, std::vector<uint8_t> &Rgba, std::vector<uint8_t> &Coverage) {
        Rgba.assign((size_t)PanelW * PanelH * 4u, 0);
        Coverage.assign((size_t)PanelW * PanelH, 0);
        std::vector<RenderHandleEntry> Entries(RenderStoreTableCapacity);
        RenderTable Table;
        RenderRefusalInfo Refusal;
        return RenderRun(Store.Buffer(Index), Store.Length(Index), Store.Length(Index), PanelW,
                         PanelH, RenderAffineIdentity(), Entries.data(), (uint16_t)Entries.size(),
                         Rgba.data(), Coverage.data(), Table, Refusal);
    }

    std::vector<uint8_t> BufferBytes(uint8_t Index) {
        return std::vector<uint8_t>(Store.Buffer(Index), Store.Buffer(Index) + Store.Length(Index));
    }
};

static void PrintBytes(const char *Label, const std::vector<uint8_t> &Bytes) {
    std::printf("    %-22s %2zu B:", Label, Bytes.size());
    for (size_t i = 0; i < Bytes.size(); ++i) std::printf(" %02X", Bytes[i]);
    std::printf("\n");
}

static size_t Covered(const std::vector<uint8_t> &Coverage) {
    size_t Count = 0;
    for (uint8_t C : Coverage)
        if (C) ++Count;
    return Count;
}

int main() {
    // Buffer 0: a Transform with M00 = 0.5, then a Rect of 8 x 8 local cells. The transform maps
    // panel = M * local, so the rect covers half the panel's width.
    Machine M;
    RenderStoreRefusalInfo StoreRefusal;
    if (!M.Store.Create(0, StoreRefusal)) {
        std::printf("    buffer 0 could not be created\n");
        return 1;
    }
    uint16_t TransformHandle = 0;
    uint16_t RectHandle = 0;
    uint16_t FillHandle = 0;
    Ins Transform((uint8_t)RenderOpcode::Transform, 6);
    Transform.word(Q(0.5)).word(0).word(0).word(0).word(Q(1)).word(0);
    Ins Rect((uint8_t)RenderOpcode::Rect, 4);
    Rect.word(0).word(0).word(Q(8)).word(Q(8));
    // RGBA8888, red: the colour the covered cells are painted (Render.md, "Format").
    Ins Fill((uint8_t)RenderOpcode::Fill, 1);
    Fill.word(0xFF0000FFu);
    CHECK(Append(M.Store, 0, Transform, &TransformHandle));
    CHECK(Append(M.Store, 0, Rect, &RectHandle));
    CHECK(Append(M.Store, 0, Fill, &FillHandle));
    if (!M.AddFile(0x010, ".dart_tool/hermes/renderword/writeM00.bin") ||
        !M.AddFile(0x011, ".dart_tool/hermes/renderword/pastTheWord.bin") ||
        !M.AddFile(0x012, ".dart_tool/hermes/renderword/readM00.bin")) {
        return 1;
    }

    std::vector<uint8_t> Rgba, Coverage;
    CHECK(M.Draw(0, Rgba, Coverage));
    const std::vector<uint8_t> Before = M.BufferBytes(0);
    const size_t CoveredBefore = Covered(Coverage);
    std::printf("  case 1: a script text writes a Transform's word and the picture changes\n");
    std::printf("    buffer 0: Transform handle %u, Rect handle %u, Fill handle %u\n",
                (unsigned)TransformHandle, (unsigned)RectHandle, (unsigned)FillHandle);
    PrintBytes("buffer before", Before);
    std::printf("    coverage before: %zu of %u cells, pixel (0,0) %02X%02X%02X%02X, (7,0) "
                "%02X%02X%02X%02X\n",
                CoveredBefore, (unsigned)(PanelW * PanelH), Rgba[0], Rgba[1], Rgba[2], Rgba[3],
                Rgba[7 * 4 + 0], Rgba[7 * 4 + 1], Rgba[7 * 4 + 2], Rgba[7 * 4 + 3]);

    ScrSlot *S = M.Load(0x010, 0);
    CHECK(S != nullptr);
    CHECK((int)ScrDispatch(*S, 0, M.World()) == (int)ScrStop::Halted);
    const std::vector<uint8_t> After = M.BufferBytes(0);
    CHECK(M.Draw(0, Rgba, Coverage));
    const size_t CoveredAfter = Covered(Coverage);
    PrintBytes("buffer after", After);
    std::printf(
        "    coverage after:  %zu of %u cells, pixel (0,0) %02X%02X%02X%02X, (7,0) "
        "%02X%02X%02X%02X\n",
        CoveredAfter, (unsigned)(PanelW * PanelH), Rgba[0], Rgba[1], Rgba[2], Rgba[3],
        Rgba[7 * 4 + 0], Rgba[7 * 4 + 1], Rgba[7 * 4 + 2], Rgba[7 * 4 + 3]);
    CHECK(CoveredAfter > CoveredBefore);

    // A word past the instruction's six operands: the compile accepted it (it has no buffer) and
    // the renderer answers LINK at run time, with the buffer byte-identical.
    std::printf("  case 2: a word offset past the instruction is LINK at run time\n");
    const std::vector<uint8_t> Unchanged = M.BufferBytes(0);
    ScrSlot *T = M.Load(0x011, 1);
    CHECK(T != nullptr);
    const ScrStop Stop = ScrDispatch(*T, 0, M.World());
    CHECK((int)Stop == (int)ScrStop::Faulted);
    std::printf("    dispatch: %s, fault %u (SCR_ERR_LINK is %u), log %u\n",
                (int)Stop == (int)ScrStop::Faulted ? "Faulted" : "not Faulted",
                (unsigned)T->FaultCode, (unsigned)SCR_ERR_LINK, (unsigned)M.Logs);
    CHECK_EQ(T->FaultCode, SCR_ERR_LINK);
    PrintBytes("buffer after fault", M.BufferBytes(0));
    CHECK(M.BufferBytes(0) == Unchanged);

    // A read into a cell and a write of it back: the cell holds the word the client reads.
    std::printf("  case 3: a read of @r0.16.0 lands in the cell and writes back\n");
    ScrSlot *U = M.Load(0x012, 2);
    CHECK(U != nullptr);
    CHECK((int)ScrDispatch(*U, 0, M.World()) == (int)ScrStop::Halted);
    uint32_t ReadBack = 0;
    RenderStoreRefusalInfo ReadRefusal;
    CHECK(M.Store.ReadOperand(0, 16, 0, &ReadBack, ReadRefusal));
    std::printf("    cell 0: 0x%08X (%d / 65536), word 0 read back: 0x%08X\n", (unsigned)U->Cells[0],
                (int)U->Cells[0], (unsigned)ReadBack);
    CHECK_EQ(U->Cells[0], ReadBack);

    std::printf("PASS\n");
    return 0;
}
