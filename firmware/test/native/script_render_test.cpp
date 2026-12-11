// The script machine's render editing instructions, on the host (Docs/Services/Script.md, the
// Service rows 0x9000-0x9300; Docs/Services/Render.md, "Editing and Script Access").
//
// What runs here is the real path: a body built in the spec's file layout, loaded through the real
// loader, dispatched by the real interpreter (Core/Services/ScriptInterp.h) with its
// ScrWorld::Render bound to the real render store (Render/RenderStore.h) through the real binding
// (RenderEdit). The picture is drawn by the real pipeline (Render/RenderRun.h), so "the picture
// changes" is a comparison of pixel bytes, not a description of one.
//
// The cases are the card's, in its words and its order.

#include <cstdint>
#include <cstdio>
#include <cstring>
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

static int cases = 0;
static void Case(const char *Name) {
    ++cases;
    std::printf("  %s\n", Name);
}

static const uint16_t PanelW = 8;
static const uint16_t PanelH = 8;

// RGBA8888 words, the byte order Render.md's Format gives (R, G, B, A in the low byte first).
static const uint32_t Red = 0xFF0000FFu;
static const uint32_t Green = 0xFF00FF00u;
static const uint32_t Blue = 0xFFFF0000u;

// ---- A script file in the spec's layout -------------------------------------
struct Image {
    uint16_t Properties = SCR_PROP_ENCODING;
    uint16_t CellCount = 8;
    uint16_t LocalCellCount = 8;
    uint8_t StackDepth = 8;
    std::vector<uint16_t> Words; // opcode word, parameter word, per instruction
    std::vector<uint32_t> Data;  // the constant section (PushConst's data words)
};

static void Put16(std::vector<uint8_t> &B, uint16_t V) {
    B.push_back((uint8_t)(V & 0xFF));
    B.push_back((uint8_t)(V >> 8));
}
static void Put32(std::vector<uint8_t> &B, uint32_t V) {
    for (int i = 0; i < 4; i++) B.push_back((uint8_t)((V >> (8 * i)) & 0xFF));
}

static std::vector<uint8_t> BuildFile(const Image &I) {
    std::vector<uint8_t> B;
    Put16(B, I.Properties);
    Put16(B, I.CellCount);
    Put16(B, I.LocalCellCount);
    B.push_back(I.StackDepth);
    B.push_back(0); // FunctionCount: a script carries no entry table
    B.push_back(0); // Reserved
    B.push_back(0); // LibraryCount
    B.push_back(0); // LinkCount
    B.push_back(0); // Reserved
    Put16(B, (uint16_t)(I.Words.size() / 2u));
    Put16(B, 0);                    // Reserved16
    Put16(B, (uint16_t)I.Data.size()); // DataCount
    Put16(B, 0xFFFF);               // ConstantFileId
    Put32(B, 0);                    // DescriptionLength
    Put32(B, 0);                    // ConstantHash
    Put32(B, 0);                    // Reserved32
    while (B.size() % SCR_PART_ALIGN) Put16(B, 0);
    for (uint16_t W : I.Words) Put16(B, W);
    for (uint32_t D : I.Data) Put32(B, D);
    return B;
}

struct Prog {
    Image I;
    explicit Prog(uint16_t Cells = 8, uint8_t Depth = 8) {
        I.CellCount = Cells;
        I.LocalCellCount = Cells;
        I.StackDepth = Depth;
    }
    Prog &op(uint8_t Opcode, uint16_t Param = 0) {
        I.Words.push_back((uint16_t)((uint16_t)Opcode << 8));
        I.Words.push_back(Param);
        return *this;
    }
    Prog &push(uint16_t Cell) { return op(ScrOpPush, Cell); }
    Prog &imm(int32_t V) { return op(ScrOpPushImm, (uint16_t)(int16_t)V); }
    // A 32-bit value goes in the constant section: the parameter word is sign-extended, so a
    // colour or a Q16.16 size that does not fit int16 would be truncated by PushImm.
    Prog &val(uint32_t V) {
        I.Data.push_back(V);
        return op(ScrOpPushConst, (uint16_t)(I.Data.size() - 1u));
    }
    Prog &store(uint16_t Cell) { return op(ScrOpStore, Cell); }
    Prog &halt() { return op(ScrOpHalt); }
    Prog &write() { return op(ScrOpRenderWrite); }
    Prog &read() { return op(ScrOpRenderRead); }
    Prog &pull() { return op(ScrOpRenderPull); }
    Prog &insert(uint16_t Count) { return op(ScrOpRenderPush, Count); }
};

// ---- The render store, seeded the way a client would ------------------------
// One instruction as bytes: [opcode u8][operand words u8][handle u16][operands] (Render.md,
// "Instruction Format"). The store assigns the handle on a push, so the header's high word is a
// placeholder here exactly as a script's is.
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

static const uint8_t FillOp = (uint8_t)RenderOpcode::Fill;

static Ins FillIns(uint32_t Colour) { return Ins(FillOp, 1).word(Colour); }

// The store's last live handle: the table is derived, so the test decodes the buffer once and
// reads the highest entry.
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

// Appends one instruction behind the last handle, the order a list is built in.
static bool Append(RenderStore &Store, uint8_t Index, const Ins &Instruction, uint16_t *Handle = nullptr) {
    RenderStoreRefusalInfo Refusal;
    uint16_t NewHandle = 0;
    if (!Store.Push(Index, StoreTableLast(Store, Index), Instruction.B.data(),
                    (uint16_t)Instruction.B.size(), &NewHandle, Refusal))
        return false;
    if (Handle) *Handle = NewHandle;
    return true;
}

// ---- The machine: a store, a loaded slot and the render binding -------------
struct Machine {
    RenderStore Store;
    ScrSlotTable Slots;
    uint32_t Logs = 0;

    Machine() { Store.Reset(); }

    // A file map the loader reads: id -> bytes.
    struct Files {
        std::vector<uint16_t> Ids;
        std::vector<std::vector<uint8_t>> Bytes;
        const std::vector<uint8_t> *Find(uint16_t Id) const {
            for (size_t i = 0; i < Ids.size(); ++i)
                if (Ids[i] == Id) return &Bytes[i];
            return nullptr;
        }
    } F;

    void Add(uint16_t Id, const Image &I) {
        F.Ids.push_back(Id);
        F.Bytes.push_back(BuildFile(I));
    }

    static bool FileSize(void *Ctx, uint16_t Id, uint32_t &Bytes) {
        const std::vector<uint8_t> *B = ((Files *)Ctx)->Find(Id);
        if (!B) return false;
        Bytes = (uint32_t)B->size();
        return true;
    }
    static bool FileRead(void *Ctx, uint16_t Id, uint32_t Offset, void *Dst, uint32_t Len) {
        const std::vector<uint8_t> *B = ((Files *)Ctx)->Find(Id);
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
        Io.Ctx = &F;
        Io.Size = FileSize;
        Io.Read = FileRead;
        ScrResult R = ScrLoad(Io, Slots, FileId, Slot);
        if (R.Code != SCR_REFUSE_NONE || !R.Slot) return nullptr;
        ScrSlotStart(*R.Slot);
        return R.Slot;
    }

    ScrStop Dispatch(ScrSlot *S) { return ScrDispatch(*S, 0, World()); }

    // The picture the buffer draws, as RGBA bytes, and the coverage the mask produced.
    bool Draw(uint8_t Index, std::vector<uint8_t> &Rgba, std::vector<uint8_t> *CoverageOut = nullptr) {
        Rgba.assign((size_t)PanelW * PanelH * 4u, 0);
        std::vector<uint8_t> Coverage((size_t)PanelW * PanelH, 0);
        std::vector<RenderHandleEntry> Entries(RenderStoreTableCapacity);
        RenderTable Table;
        RenderRefusalInfo Refusal;
        const bool Ok = RenderRun(Store.Buffer(Index), Store.Length(Index), Store.Length(Index),
                                  PanelW, PanelH, RenderAffineIdentity(), Entries.data(),
                                  (uint16_t)Entries.size(), Rgba.data(), Coverage.data(), Table,
                                  Refusal);
        if (CoverageOut) *CoverageOut = Coverage;
        return Ok;
    }

    uint32_t Word(uint8_t Index, uint16_t Handle, uint16_t At) {
        RenderStoreRefusalInfo Refusal;
        uint32_t Value = 0;
        Store.ReadOperand(Index, Handle, At, &Value, Refusal);
        return Value;
    }
    std::vector<uint8_t> Bytes(uint8_t Index) {
        return std::vector<uint8_t>(Store.Buffer(Index), Store.Buffer(Index) + Store.Length(Index));
    }
};

// ---- The cases --------------------------------------------------------------

// 0. The four rows' encoding: the opcode word is well formed and its parameter kind is the
// table's. Script.md's rows say 0x9000/0x9100/0x9200/0x9300 with Parameter 0/0/`Count`/0.
static void TestOpcodeWords() {
    Case("the four rows' words are well formed and their parameter is the table's");
    struct Row {
        uint16_t Word;
        ScrParam Kind;
        const char *Name;
    };
    const Row Rows[] = {
        {0x9000, ScrParamNone, "RenderRead"},
        {0x9100, ScrParamNone, "RenderWrite"},
        {0x9200, ScrParamCount, "RenderPush"},
        {0x9300, ScrParamNone, "RenderPull"},
    };
    for (const Row &R : Rows) {
        CHECK(ScrOpcodeWordWellFormed(R.Word));
        CHECK_EQ(ScrOpcodeByte(R.Word), (uint8_t)(R.Word >> 8));
        ScrParam Kind = ScrParamNone;
        CHECK(ScrOpParamKind(ScrOpcodeByte(R.Word), Kind));
        CHECK_EQ(Kind, R.Kind);
        std::printf("    %04X %-11s well formed, parameter %s\n", (unsigned)R.Word, R.Name,
                    R.Kind == ScrParamCount ? "Count" : "0");
    }
}

// 1. A script writes a colour's word through RenderWrite and the picture changes.
static void TestWriteChangesThePicture() {
    Case("a script writes a colour's word through RenderWrite and the picture changes");
    Machine M;
    RenderStoreRefusalInfo Refusal;
    CHECK(M.Store.Create(0, Refusal));
    CHECK(Append(M.Store, 0, FillIns(Red)));
    std::vector<uint8_t> Before;
    CHECK(M.Draw(0, Before));
    CHECK_EQ(Before[0], 0xFF);
    CHECK_EQ(Before[1], 0x00);
    CHECK_EQ(Before[2], 0x00);

    // index 0, handle 16, word 0 (Fill's colour), blue.
    Prog P;
    P.imm(0).imm(16).imm(0).val((uint32_t)Blue).write().halt();
    M.Add(0x010, P.I);
    ScrSlot *S = M.Load(0x010, 0);
    CHECK(S != nullptr);
    CHECK((int)M.Dispatch(S) == (int)ScrStop::Halted);
    CHECK_EQ(M.Word(0, 16, 0), Blue);
    std::vector<uint8_t> After;
    CHECK(M.Draw(0, After));
    CHECK_EQ(After[0], 0x00);
    CHECK_EQ(After[1], 0x00);
    CHECK_EQ(After[2], 0xFF);
    std::printf("    word 0: 0x%08X -> 0x%08X, pixel (0,0) RGBA %02X%02X%02X%02X -> %02X%02X%02X%02X\n",
                (unsigned)Red, (unsigned)M.Word(0, 16, 0), Before[0], Before[1], Before[2], Before[3],
                After[0], After[1], After[2], After[3]);
}

// 2. A script pushes behind handle 0, and the pushed instruction draws first.
static void TestPushBehindZeroDrawsFirst() {
    Case("a script pushes behind handle 0, and the pushed instruction draws first");
    Machine M;
    RenderStoreRefusalInfo Refusal;
    CHECK(M.Store.Create(0, Refusal));
    CHECK(Append(M.Store, 0, FillIns(Red)));

    // A one-cell Rect pushed behind 0: mode Replace, edge 0, w = h = 1. It must run before the
    // Fill, or the Fill would paint a canvas whose coverage is still empty and nothing would show.
    Prog P;
    const uint32_t Header = (uint32_t)RenderOpcode::Rect | (4u << 8);
    P.imm(0).imm(0).val(Header);
    P.imm(0).imm(0).val(1u << 16).val(1u << 16);
    P.insert(4).store(0).halt();
    M.Add(0x010, P.I);
    ScrSlot *S = M.Load(0x010, 0);
    CHECK(S != nullptr);
    CHECK((int)M.Dispatch(S) == (int)ScrStop::Halted);
    const uint16_t NewHandle = (uint16_t)S->Cells[0];
    CHECK(NewHandle != 0 && NewHandle < 16);
    CHECK_EQ(M.Store.Length(0), 28u); // the 8-byte Fill and the 20-byte Rect
    // The buffer's first instruction is the pushed one, and it carries the handle the store gave it.
    CHECK_EQ(M.Store.Buffer(0)[0], (uint8_t)RenderOpcode::Rect);
    CHECK_EQ(RenderHalf(M.Store.Buffer(0), 2), NewHandle);
    std::vector<uint8_t> Picture;
    CHECK(M.Draw(0, Picture));
    CHECK_EQ(Picture[0], 0xFF); // the one covered cell was painted red by the Fill that ran after it
    CHECK_EQ(Picture[4 * 3 + 0], 0x00); // and no other cell was
    std::printf("    pushed behind 0 -> handle %u at offset 0, picture: one cell drawn\n",
                (unsigned)NewHandle);
}

// 3. A script reads a word back and the cell holds what was written.
static void TestReadBackIntoACell() {
    Case("a script reads a word back and the cell holds what was written");
    Machine M;
    RenderStoreRefusalInfo Refusal;
    CHECK(M.Store.Create(0, Refusal));
    CHECK(Append(M.Store, 0, FillIns(Red)));

    Prog P;
    P.imm(0).imm(16).imm(0).val((uint32_t)Green).write();
    P.imm(0).imm(16).imm(0).read().store(0).halt();
    M.Add(0x010, P.I);
    ScrSlot *S = M.Load(0x010, 0);
    CHECK(S != nullptr);
    CHECK((int)M.Dispatch(S) == (int)ScrStop::Halted);
    CHECK_EQ(S->Cells[0], Green);
    CHECK_EQ(M.Word(0, 16, 0), Green);
    std::printf("    cell 0 after the read: 0x%08X (the word written: 0x%08X)\n", (unsigned)S->Cells[0],
                (unsigned)Green);
}

// 4. A script pulls an instruction and the buffer's length drops by its own length.
static void TestPullDropsTheLength() {
    Case("a script pulls an instruction and the buffer's length drops by its own length");
    Machine M;
    RenderStoreRefusalInfo Refusal;
    CHECK(M.Store.Create(0, Refusal));
    uint16_t First = 0, Second = 0;
    CHECK(Append(M.Store, 0, FillIns(Red), &First));
    CHECK(Append(M.Store, 0, FillIns(Blue), &Second));
    CHECK_EQ(M.Store.Length(0), 16u);

    Prog P;
    P.imm(0).val((uint32_t)Second).pull().store(0).halt();
    M.Add(0x010, P.I);
    ScrSlot *S = M.Load(0x010, 0);
    CHECK(S != nullptr);
    CHECK((int)M.Dispatch(S) == (int)ScrStop::Halted);
    CHECK_EQ(S->Cells[0], 1u); // it was removed
    CHECK_EQ(M.Store.Length(0), 8u);
    CHECK_EQ(M.Word(0, First, 0), Red);

    // And a handle that is not there answers 0 without faulting (the row names no fault).
    CHECK_EQ(M.Store.Length(0), 8u);
    Prog Q;
    Q.imm(0).val((uint32_t)Second).pull().store(0).halt();
    M.Add(0x011, Q.I);
    ScrSlot *T = M.Load(0x011, 1);
    CHECK(T != nullptr);
    CHECK((int)M.Dispatch(T) == (int)ScrStop::Halted);
    CHECK_EQ(T->Cells[0], 0u);
    std::printf("    pull %u: length 16 -> 8 B, answer 1; pull it again: answer 0, no fault\n",
                (unsigned)Second);
}

// 5. A script's write to a handle that does not exist faults by name, and the buffer is unchanged.
static void TestWriteToAMissingHandleFaults() {
    Case("a script's write to a handle that does not exist faults by name, and the buffer is unchanged");
    Machine M;
    RenderStoreRefusalInfo Refusal;
    CHECK(M.Store.Create(0, Refusal));
    CHECK(Append(M.Store, 0, FillIns(Red)));
    const std::vector<uint8_t> Before = M.Bytes(0);

    Prog P;
    P.imm(0).imm(999).imm(0).val((uint32_t)Blue).write().halt();
    M.Add(0x010, P.I);
    ScrSlot *S = M.Load(0x010, 0);
    CHECK(S != nullptr);
    CHECK((int)M.Dispatch(S) == (int)ScrStop::Faulted);
    CHECK_EQ(S->FaultCode, SCR_ERR_LINK);
    CHECK_EQ(M.Logs, SCR_ERR_LINK); // the fault wrote its log entry
    CHECK(M.Bytes(0) == Before);
    std::printf("    handle 999 -> fault %u (LINK), buffer still %u bytes, byte for byte\n",
                (unsigned)S->FaultCode, (unsigned)M.Store.Length(0));
}

// 6. A script's push past the buffer faults by name, and the buffer is unchanged.
static void TestPushPastTheBufferFaults() {
    Case("a script's push past the buffer faults by name, and the buffer is unchanged");
    Machine M;
    RenderStoreRefusalInfo Refusal;
    CHECK(M.Store.Create(0, Refusal));
    // 2,047 Nops: 8,188 bytes, the largest all-Nop buffer, so an 8-byte Fill will not fit.
    const uint16_t Nops = (uint16_t)((RenderMaxBytes - 4) / 4);
    std::vector<uint8_t> NopBytes((size_t)Nops * 4u, 0);
    for (uint16_t i = 0; i < Nops; ++i) {
        const uint16_t Handle = (uint16_t)((i + 1u) * RenderHandleStep);
        NopBytes[i * 4 + 0] = (uint8_t)RenderOpcode::Nop;
        NopBytes[i * 4 + 1] = 0;
        NopBytes[i * 4 + 2] = (uint8_t)(Handle & 0xFF);
        NopBytes[i * 4 + 3] = (uint8_t)(Handle >> 8);
    }
    CHECK(M.Store.Write(0, 0, (uint16_t)NopBytes.size(), 0, NopBytes.data(),
                        (uint16_t)NopBytes.size(), Refusal));
    CHECK_EQ(M.Store.Length(0), NopBytes.size());
    const std::vector<uint8_t> Before = M.Bytes(0);

    Prog P;
    P.imm(0).imm(0).val((uint32_t)(FillOp | (1u << 8))).val((uint32_t)Blue).insert(1).halt();
    M.Add(0x010, P.I);
    ScrSlot *S = M.Load(0x010, 0);
    CHECK(S != nullptr);
    CHECK((int)M.Dispatch(S) == (int)ScrStop::Faulted);
    CHECK_EQ(S->FaultCode, SCR_ERR_OPERAND);
    CHECK(M.Bytes(0) == Before);
    std::printf("    push onto %u B -> fault %u (OPERAND), buffer still %u bytes, byte for byte\n",
                (unsigned)Nops * 4u, (unsigned)S->FaultCode, (unsigned)M.Store.Length(0));
}

// 7. Two scripts on two buffer indexes do not see each other's stacks.
static void TestTwoScriptsTwoBuffers() {
    Case("two scripts on two buffer indexes do not see each other's stacks");
    Machine M;
    RenderStoreRefusalInfo Refusal;
    CHECK(M.Store.Create(0, Refusal));
    CHECK(M.Store.Create(1, Refusal));
    CHECK(Append(M.Store, 0, FillIns(Red)));
    CHECK(Append(M.Store, 1, FillIns(Red)));

    Prog A; // writes buffer 0's colour word to blue
    A.imm(0).imm(16).imm(0).val((uint32_t)Blue).write().halt();
    Prog B; // writes buffer 1's colour word to green
    B.imm(1).imm(16).imm(0).val((uint32_t)Green).write().halt();
    M.Add(0x010, A.I);
    M.Add(0x011, B.I);
    ScrSlot *SA = M.Load(0x010, 0);
    ScrSlot *SB = M.Load(0x011, 1);
    CHECK(SA != nullptr && SB != nullptr);
    CHECK((int)M.Dispatch(SA) == (int)ScrStop::Halted);
    CHECK((int)M.Dispatch(SB) == (int)ScrStop::Halted);
    CHECK_EQ(M.Word(0, 16, 0), Blue);
    CHECK_EQ(M.Word(1, 16, 0), Green);
    CHECK_EQ(M.Store.Length(0), 8u);
    CHECK_EQ(M.Store.Length(1), 8u);
    std::printf("    buffer 0 word 0 = 0x%08X, buffer 1 word 0 = 0x%08X, lengths 8/8 B\n",
                (unsigned)M.Word(0, 16, 0), (unsigned)M.Word(1, 16, 0));
}

// 8. A script builds a Rect, writes its size and draws (the VM side of the card's end-to-end:
// the app compiler does not emit these rows yet, so the body is assembled here).
static void TestBuildWriteDraw() {
    Case("a script pushes a Rect, writes its size and draws");
    Machine M;
    RenderStoreRefusalInfo Refusal;
    CHECK(M.Store.Create(0, Refusal));
    CHECK(Append(M.Store, 0, FillIns(Red)));

    Prog P;
    const uint32_t Header = (uint32_t)RenderOpcode::Rect | (4u << 8);
    P.imm(0).imm(0).val((uint32_t)Header); // index 0, behind 0, the instruction's header
    P.imm(0);                              // mode Replace
    P.imm(0);                              // edge 0
    P.val((uint32_t)(4 << 16));             // w = 4 cells (word 2)
    P.val((uint32_t)(4 << 16));             // h = 4 cells (word 3)
    P.insert(4).store(0);                  // the new handle lands in cell 0
    P.imm(0).push(0).imm(2).val((uint32_t)(2 << 16)).write(); // w -> 2
    P.imm(0).push(0).imm(3).val((uint32_t)(6 << 16)).write(); // h -> 6
    P.halt();
    M.Add(0x010, P.I);
    ScrSlot *S = M.Load(0x010, 0);
    CHECK(S != nullptr);
    CHECK((int)M.Dispatch(S) == (int)ScrStop::Halted);
    const uint16_t Rect = (uint16_t)S->Cells[0];
    CHECK(Rect != 0);
    CHECK_EQ(M.Word(0, Rect, 2), (uint32_t)(2 << 16));
    CHECK_EQ(M.Word(0, Rect, 3), (uint32_t)(6 << 16));

    std::vector<uint8_t> Picture, Coverage;
    CHECK(M.Draw(0, Picture, &Coverage));
    uint32_t Covered = 0;
    for (uint8_t C : Coverage)
        if (C != 0) ++Covered;
    CHECK_EQ(Covered, 3u); // w = 2 by h = 6 about the origin: cells (0,0), (0,1), (0,2)
    CHECK_EQ(Coverage[0], 255);        // (0,0)
    CHECK_EQ(Coverage[PanelW + 0], 255); // (0,1)
    CHECK_EQ(Coverage[2 * PanelW + 0], 255); // (0,2)
    CHECK_EQ(Coverage[1], 0);          // (1,0) is outside the written width
    std::printf("    Rect handle %u: w 4 -> 2, h 4 -> 6; coverage %u cells (x=0, y=0..2), buffer %u B\n",
                (unsigned)Rect, (unsigned)Covered, (unsigned)M.Store.Length(0));
}

int main() {
    std::printf("== native script render editing tests (0x9000-0x9300 over the real store) ==\n");
    TestOpcodeWords();
    TestWriteChangesThePicture();
    TestPushBehindZeroDrawsFirst();
    TestReadBackIntoACell();
    TestPullDropsTheLength();
    TestWriteToAMissingHandleFaults();
    TestPushPastTheBufferFaults();
    TestTwoScriptsTwoBuffers();
    TestBuildWriteDraw();
    std::printf("== %d cases, %d checks, %d failures ==\n", cases, checks, failures);
    return failures == 0 ? 0 : 1;
}
