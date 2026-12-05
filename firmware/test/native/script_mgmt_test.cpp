// The script service's management CIDs (Core/Services/ScriptManage.h), on the host.
//
// The manager is the device-free half the device binds Storage and Register to, so this test drives
// the very code that builds the reply bytes: every CID is called through ScriptManager::Handle and
// the bytes it answers with are printed and asserted. The files are assembled in RAM and loaded
// through the real loader, so a slot here holds exactly what the device's slot would hold.
//
// What is asserted, CID by CID:
//   0  the slot map, a u16 file id per slot with 0xFFFF for an empty one, in slot order;
//   1  a load's refusal code AND its item - including the loader's own refusal of a file whose
//      CellCount is over the budget - and that an occupied slot is left untouched;
//   2  unload's result code, and REFUSE_ID for a slot that holds nothing;
//   3  the 8-byte report record: state, depth, instruction index, fault code - and at a load-failed
//      slot the refusal code and item;
//   4  start/stop/pause/resume, with start clearing the fault, the pointer, the stack and the call
//      depth;
//   5  the cell space, the operation stack and the call stack with their depths;
//   6  an INSTRUCTION index (not a word offset), and the operand refusal past the body's end;
//   7  a cell range, one frame and streamed, and the operand refusal past CellCount.
// Plus the two paths that ride on the same registry: the boot load (the slot the file declares) and
// the script verbs (LoadScript/UnloadScript/Start... reach the same methods the CIDs do).
//
// t_fa415c42: and every reply's WHOLE BYTE IMAGE, for all five payload kinds, with the boundary
// cases - CellCount 0 and 255, StackTop 0 and a full operation stack, CallDepth 0 and its limit, a
// slot map with empty slots, and a reply that crosses a fragment boundary. The streamed replies are
// cut into fragments through ScriptReply.h (the device's own arithmetic) with Packet.h's own
// WriteFragInfo for each 4-byte header, so a shifted, dropped or repeated fragment fails here.

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <utility>
#include <vector>

#include "check.h"

#include "Blocks/DeviceInfo.h" // DeviceStatusStruct, which Packet.h forward-uses
#include "Core/Services/ScriptManage.h"
#include "Core/Services/ScriptReply.h" // ScrReplySplit: the device's fragment cut

// Packet.h's PacketConstruct/FinalizeReplyTo read the device's own identity; this test never builds
// a frame (it writes the 4-byte frag info itself), so a zeroed record is enough to link.
DeviceStatusStruct DeviceStatus = {};

// ---- A file in the spec's layout --------------------------------------------
// A script states FunctionCount 0 and carries no entry table: a local function is compiled into the
// body and a Call names its instruction index (spec "Function Entries").
struct Image {
    uint16_t Properties = SCR_PROP_ENCODING;
    uint16_t CellCount = 8;
    uint16_t LocalCellCount = 8;
    uint8_t StackDepth = 8;
    std::vector<uint16_t> Words; // opcode word, parameter word, per instruction
    std::vector<uint32_t> Data;
    std::vector<ScrLink> Links;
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
    B.push_back(0); // Reserved (offset 8)
    B.push_back(0); // LibraryCount
    B.push_back((uint8_t)I.Links.size());
    B.push_back(0); // Reserved
    // t_77dc5388: the header counts 4-byte instructions, then two reserved bytes at offset 14.
    Put16(B, (uint16_t)(I.Words.size() / 2u));
    Put16(B, 0); // Reserved16
    Put16(B, (uint16_t)I.Data.size());
    Put16(B, 0xFFFF); // ConstantFileId: shares none
    Put32(B, 0);      // DescriptionLength
    Put32(B, 0);      // ConstantHash
    Put32(B, 0);      // Reserved32
    // The one 2-byte round-up the spec allows, before the code; every part behind the code is a
    // whole number of 4-byte units, so nothing after it needs aligning.
    while (B.size() % SCR_PART_ALIGN) Put16(B, 0x0000);
    for (uint16_t W : I.Words) Put16(B, W);
    for (uint32_t D : I.Data) Put32(B, D);
    for (const ScrLink &L : I.Links) {
        Put16(B, L.Block);
        Put16(B, L.Field);
        Put16(B, L.Offset);
        Put16(B, L.Length);
    }
    return B;
}

// ---- The file table ---------------------------------------------------------
struct Store {
    std::vector<uint16_t> Ids;
    std::vector<std::vector<uint8_t>> Files;

    void Add(uint16_t Id, std::vector<uint8_t> Bytes) {
        Ids.push_back(Id);
        Files.push_back(std::move(Bytes));
    }
    const std::vector<uint8_t> *Find(uint16_t Id) const {
        for (size_t i = 0; i < Ids.size(); i++)
            if (Ids[i] == Id) return &Files[i];
        return nullptr;
    }
};

static Store *StoreHook = nullptr; // the file table the rig's Io hooks resolve (one rig at a time)

static bool StoreSize(void *Ctx, uint16_t Id, uint32_t &Bytes) {
    (void)Ctx;
    const std::vector<uint8_t> *F = StoreHook->Find(Id);
    if (!F) return false;
    Bytes = (uint32_t)F->size();
    return true;
}
static bool StoreRead(void *Ctx, uint16_t Id, uint32_t Offset, void *Dst, uint32_t Len) {
    (void)Ctx;
    const std::vector<uint8_t> *F = StoreHook->Find(Id);
    if (!F || Offset > F->size() || Len > F->size() - Offset) return false;
    if (Len) memcpy(Dst, F->data() + Offset, Len);
    return true;
}
// ---- A world with block fields ---------------------------------------------
// The CIDs themselves need no field, but CID 8 reports what a RUNNING access met, so the rig holds
// a small field table the links resolve against - and the table is editable, which is how "the block
// went away" is produced.
struct WorldField {
    uint32_t Target = 0; // the BlockInfo a link's (Block, Field) pair makes
    uint16_t Type = (uint16_t)DataType::Number;
    uint16_t Size = 4;
    bool Writable = true;
    std::vector<uint32_t> Value;

    uint8_t *Bytes() {
        const size_t Span = ScrCellSpan(Size);
        if (Value.size() < Span) Value.resize(Span, 0);
        return (uint8_t *)Value.data();
    }
};

struct World {
    std::vector<WorldField> Fields;
    std::vector<uint16_t> Dynamic; // block indices the registry counts as dynamic
    uint32_t Generation = 0;

    WorldField *At(uint32_t Target) {
        for (WorldField &F : Fields)
            if (F.Target == Target) return &F;
        return nullptr;
    }
    void Changed() { ++Generation; }
};

static World *WorldHook = nullptr; // the field table the link hooks resolve

static bool StoreResolveLink(void *Ctx, uint16_t Block, uint16_t FieldKey, ValueInfo &Meta,
                             uint8_t *&Data, uint8_t &Why) {
    (void)Ctx;
    World *W = WorldHook;
    const uint32_t Target = ((uint32_t)Block << 16) | FieldKey;
    WorldField *F = W->At(Target);
    if (!F) {
        // The world's blocks are the ones its fields name (type 10 bits, instance 6).
        for (const WorldField &G : W->Fields) {
            if ((G.Target >> 16) != Block) continue;
            Why = SCR_BIND_NO_FIELD;
            return false;
        }
        Why = SCR_BIND_NO_BLOCK;
        return false;
    }
    Meta.Type = F->Type;
    Meta.Size = F->Size;
    Meta.Flags = 0;
    Data = F->Bytes();
    Why = SCR_BIND_OK;
    return true;
}
static bool WorldBlockDynamic(void *Ctx, uint16_t Block) {
    (void)Ctx;
    for (uint16_t B : WorldHook->Dynamic)
        if (B == Block) return true;
    return false;
}
static uint32_t WorldGeneration(void *Ctx) {
    (void)Ctx;
    return WorldHook->Generation;
}
static uint8_t WorldFieldRead(void *Ctx, uint16_t, uint32_t Target, uint32_t *Cells, uint16_t Count) {
    (void)Ctx;
    WorldField *F = WorldHook->At(Target);
    if (!F) return SCR_ERR_REGISTER;
    for (uint16_t i = 0; i < Count; ++i) Cells[i] = i < F->Value.size() ? F->Value[i] : 0;
    return SCR_ERR_NONE;
}

// ---- The rig: a manager over an in-RAM file table ---------------------------
struct Rig {
    Store S;
    World F;
    ScriptManager M;

    Rig() {
        StoreHook = &S;
        WorldHook = &F;
        M.Io.Ctx = nullptr; // the hooks reach this rig's store and world through the statics above
        M.Io.Size = StoreSize;
        M.Io.Read = StoreRead;
        M.Io.ResolveLink = StoreResolveLink;
        M.World.ResolveLink = StoreResolveLink;
        M.World.BlockDynamic = WorldBlockDynamic;
        M.World.Generation = WorldGeneration;
        M.World.FieldRead = WorldFieldRead;
    }

    uint16_t AddFile(const Image &I, uint16_t Id = 0x010) {
        S.Add(Id, BuildFile(I));
        return Id;
    }

    // One request, answered with its bytes.
    std::vector<uint8_t> Request(uint8_t Cid, const uint8_t *P = nullptr, uint16_t Len = 0,
                                uint16_t Frag = 0, uint16_t Frags = 1) {
        const ScrAnswer A = M.Handle(Cid, P, Len, Frag, Frags);
        std::vector<uint8_t> Out;
        if (A != ScrAnswer::Ok) return Out;
        for (uint16_t i = 0; i < M.ReplyLength(); ++i) Out.push_back(M.ReplyByte(i));
        return Out;
    }
    bool Answered(uint8_t Cid, const uint8_t *P, uint16_t Len, uint16_t Frag = 0, uint16_t Frags = 1) {
        return M.Handle(Cid, P, Len, Frag, Frags) == ScrAnswer::Ok;
    }

    uint8_t Load(uint16_t FileId, uint8_t Slot) {
        const uint8_t Req[3] = { (uint8_t)(FileId & 0xFF), (uint8_t)(FileId >> 8), Slot };
        const std::vector<uint8_t> R = Request(SCR_CID_LOAD, Req, 3);
        return R.empty() ? 0xFF : R[0];
    }
    std::vector<uint8_t> LoadReply(uint16_t FileId, uint8_t Slot) {
        const uint8_t Req[3] = { (uint8_t)(FileId & 0xFF), (uint8_t)(FileId >> 8), Slot };
        return Request(SCR_CID_LOAD, Req, 3);
    }
    std::vector<uint8_t> Code(uint8_t Cid, const uint8_t *P, uint16_t Len) {
        return Request(Cid, P, Len);
    }
    std::vector<uint8_t> Report(uint8_t Slot) { return Request(SCR_CID_REPORT, &Slot, 1); }
    std::vector<uint8_t> Action(uint8_t Slot, uint8_t What) {
        const uint8_t P[2] = { Slot, What };
        return Request(SCR_CID_SET_STATE, P, 2);
    }
    std::vector<uint8_t> Map() { return Request(SCR_CID_SLOT_MAP); }
    uint16_t MapAt(const std::vector<uint8_t> &Map, uint16_t Slot) {
        return (uint16_t)(Map[2 * Slot] | (Map[2 * Slot + 1] << 8));
    }
};

// ---- Program building -------------------------------------------------------
static void Op(std::vector<uint16_t> &W, uint8_t Opcode, uint16_t Param = 0) {
    W.push_back((uint16_t)((uint16_t)Opcode << 8));
    W.push_back(Param);
}

struct Prog {
    Image I;
    Prog(uint16_t Cells = 8, uint8_t Depth = 8, uint16_t Properties = SCR_PROP_ENCODING) {
        I.CellCount = Cells;
        I.LocalCellCount = Cells;
        I.StackDepth = Depth;
        I.Properties = Properties;
    }
    Prog &op(uint8_t Opcode, uint16_t Param = 0) {
        Op(I.Words, Opcode, Param);
        return *this;
    }
    Prog &push(uint16_t Cell) { return op(ScrOpPush, Cell); }
    Prog &store(uint16_t Cell) { return op(ScrOpStore, Cell); }
    Prog &imm(int16_t V) { return op(ScrOpPushImm, (uint16_t)V); }
    Prog &halt() { return op(ScrOpHalt); }
};

// A program that increments its cell 0 and halts: `Push 0; PushImm 1; Add 2; Store 0; Halt`.
static Image Counter() {
    Prog P(4, 4);
    P.push(0).imm(1).op(ScrOpAdd, 2).store(0).halt();
    return P.I;
}

static void Print(const char *What, const std::vector<uint8_t> &B, size_t Max = 24) {
    std::printf("  %-26s %3u B:", What, (unsigned)B.size());
    if (B.empty()) {
        std::printf(" (FLAG_FAIL, no payload)");
    } else {
        for (size_t i = 0; i < B.size() && i < Max; ++i) std::printf(" %02X", B[i]);
        if (B.size() > Max) std::printf(" ...");
    }
    std::printf("\n");
}

//---- CID 0: the slot map -----------------------------------------------------
static void TestSlotMap() {
    Rig R;
    R.AddFile(Counter(), 0x010);

    std::vector<uint8_t> Map = R.Map();
    std::printf("  CID 0 empty map (first 8 B of %u):", (unsigned)Map.size());
    for (size_t i = 0; i < 8; ++i) std::printf(" %02X", Map[i]);
    std::printf("\n");
    CHECK_EQ(Map.size(), 2 * SCR_MAX_SLOTS);
    for (uint16_t Slot = 0; Slot < SCR_MAX_SLOTS; ++Slot) CHECK_EQ(R.MapAt(Map, Slot), 0xFFFF);

    CHECK_EQ(R.Load(0x010, 3), SCR_REFUSE_NONE);
    Map = R.Map();
    std::printf("  CID 0 after loading 0x010 into slot 3 (slots 0-4):");
    for (size_t i = 0; i < 10; ++i) std::printf(" %02X", Map[i]);
    std::printf("\n");
    CHECK_EQ(R.MapAt(Map, 2), 0xFFFF);
    CHECK_EQ(R.MapAt(Map, 3), 0x010);
    CHECK_EQ(R.MapAt(Map, 4), 0xFFFF);
}

//---- CID 1: load -------------------------------------------------------------
static void TestLoad() {
    Rig R;
    R.AddFile(Counter(), 0x010);
    R.AddFile(Counter(), 0x011);

    std::vector<uint8_t> Reply = R.LoadReply(0x010, 3);
    Print("CID 1 load 0x010 -> slot 3", Reply);
    CHECK_EQ(Reply.size(), 3);
    CHECK_EQ(Reply[0], SCR_REFUSE_NONE);
    CHECK_EQ(Reply[1] | (Reply[2] << 8), 0);
    CHECK(R.M.Loaded(3) != nullptr);
    CHECK(R.M.Loaded(3)->State == (uint8_t)ScrState::Stopped); // not run-on-load

    // An occupied slot refuses and the occupant is untouched: never destructive.
    ScrSlot *Occupant = R.M.Loaded(3);
    Occupant->Cells[0] = 0x1234;
    Occupant->Ip = 2;
    Reply = R.LoadReply(0x011, 3);
    Print("CID 1 into the occupied slot 3", Reply);
    CHECK_EQ(Reply.size(), 3);
    CHECK_EQ(Reply[0], SCR_REFUSE_OCCUPIED);
    CHECK_EQ(Reply[1] | (Reply[2] << 8), 3); // the item is the slot
    CHECK(R.M.Loaded(3) == Occupant);
    CHECK_EQ(Occupant->Cells[0], 0x1234u);
    CHECK_EQ(Occupant->Ip, 2);
    CHECK_EQ(Occupant->FileId, 0x010); // the first load is still the slot's file

    // A file the loader refuses (CellCount over the budget): the code and the offending value.
    Image Big;
    Big.CellCount = (uint16_t)(SCR_CELL_BUDGET + 1);
    Big.LocalCellCount = Big.CellCount;
    R.AddFile(Big, 0x012);
    Reply = R.LoadReply(0x012, 4);
    Print("CID 1 load 0x012 (CellCount over budget)", Reply);
    CHECK_EQ(Reply.size(), 3);
    CHECK_EQ(Reply[0], SCR_REFUSE_STACK);
    CHECK_EQ(Reply[1] | (Reply[2] << 8), SCR_CELL_BUDGET + 1);

    // The refusal left the slot's LoadFailed record, and CID 3 answers it (below).
    CHECK(R.M.At(4) != nullptr);
    CHECK(R.M.At(4)->State == (uint8_t)ScrState::LoadFailed);
    CHECK(R.M.Loaded(4) == nullptr); // no body

    // A file that is not in the table: SCRIPT_REFUSE_ID with the file id as the item.
    Reply = R.LoadReply(0x0FF, 5);
    Print("CID 1 load 0x0FF (absent file)", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_ID);
    CHECK_EQ(Reply[1] | (Reply[2] << 8), 0x0FF);

    // A slot outside the slot space: SCRIPT_REFUSE_OPERAND, no record, nothing disturbed. A u8
    // slot cannot name one on a 256-slot target, so the wire cannot reach this - the loader's own
    // branch is exercised directly.
    uint16_t OutItem = 0;
    CHECK_EQ(R.M.Load(0x010, (uint16_t)SCR_MAX_SLOTS, OutItem), SCR_REFUSE_OPERAND);
    CHECK(R.M.At(SCR_MAX_SLOTS - 1) == nullptr);

    // A request too short to hold its fields is a refused request, not a load result.
    const uint8_t Short[2] = { 0x10, 0x00 };
    CHECK(!R.Answered(SCR_CID_LOAD, Short, 2));
}

//---- CID 2: unload -----------------------------------------------------------
static void TestUnload() {
    Rig R;
    R.AddFile(Counter(), 0x010);
    CHECK_EQ(R.Load(0x010, 2), SCR_REFUSE_NONE);

    const uint8_t Slot = 2;
    std::vector<uint8_t> Reply = R.Code(SCR_CID_UNLOAD, &Slot, 1);
    Print("CID 2 unload slot 2", Reply);
    CHECK_EQ(Reply.size(), 1);
    CHECK_EQ(Reply[0], SCR_REFUSE_NONE);
    CHECK(R.M.At(2) == nullptr);
    CHECK_EQ(R.MapAt(R.Map(), 2), 0xFFFF);

    Reply = R.Code(SCR_CID_UNLOAD, &Slot, 1);
    Print("CID 2 unload the same slot again", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_ID);
}

//---- CID 3: the report record -----------------------------------------------
static void TestReport() {
    Rig R;
    R.AddFile(Counter(), 0x010);
    CHECK_EQ(R.Load(0x010, 1), SCR_REFUSE_NONE);

    std::vector<uint8_t> Reply = R.Report(1);
    Print("CID 3 stopped slot", Reply);
    CHECK_EQ(Reply.size(), SCR_REPORT_SIZE); // one frame, 8 bytes
    CHECK_EQ(Reply[0], (uint8_t)ScrState::Stopped);
    CHECK_EQ(Reply[1], 0); // depth
    CHECK_EQ(Reply[2] | (Reply[3] << 8), 0); // instruction 0
    CHECK_EQ(Reply[4] | (Reply[5] << 8) | (Reply[6] << 16) | ((uint32_t)Reply[7] << 24), 0u);

    // Run a fault: `PushImm 1; PushImm 0; Divide 2; Halt` - divide by zero at instruction 2.
    Prog F(4, 4, SCR_PROP_ENCODING | SCR_PROP_RUN_ON_LOAD);
    F.imm(1).imm(0).op(ScrOpDivide, 2).store(0).halt();
    R.AddFile(F.I, 0x011);
    CHECK_EQ(R.Load(0x011, 2), SCR_REFUSE_NONE);
    R.M.Tick(0); // one pass: the script faults on the divide
    Reply = R.Report(2);
    Print("CID 3 faulted slot", Reply);
    CHECK_EQ(Reply[0], (uint8_t)ScrState::Error);
    CHECK_EQ(Reply[2] | (Reply[3] << 8), 2); // the offending instruction
    CHECK_EQ(Reply[4] | (Reply[5] << 8) | (Reply[6] << 16) | ((uint32_t)Reply[7] << 24),
             (uint32_t)SCR_ERR_OPERAND);

    // A fault outside any instruction reports Word = 0xFFFF.
    ScrSlot *S = R.M.Loaded(2);
    S->State = (uint8_t)ScrState::Error;
    S->FaultCode = SCR_ERR_BUDGET;
    S->FaultIp = SCR_NO_INSTRUCTION;
    Reply = R.Report(2);
    Print("CID 3 fault outside an instruction", Reply);
    CHECK_EQ(Reply[2] | (Reply[3] << 8), SCR_NO_INSTRUCTION);
    CHECK_EQ(Reply[4], SCR_ERR_BUDGET);

    // A load-failed slot carries the refusal: Error = the code, Word = the item.
    Image Bad;
    Bad.CellCount = (uint16_t)(SCR_CELL_BUDGET + 7);
    Bad.LocalCellCount = Bad.CellCount;
    R.AddFile(Bad, 0x012);
    const std::vector<uint8_t> LoadReply = R.LoadReply(0x012, 5);
    std::printf("  CID 1 refusal frame          %3u B: %02X %02X %02X (code, item lo, item hi)\n",
                (unsigned)LoadReply.size(), LoadReply[0], LoadReply[1], LoadReply[2]);
    Reply = R.Report(5);
    Print("CID 3 load-failed slot", Reply);
    CHECK_EQ(Reply.size(), SCR_REPORT_SIZE);
    CHECK_EQ(Reply[0], (uint8_t)ScrState::LoadFailed);
    CHECK_EQ(Reply[2] | (Reply[3] << 8), SCR_CELL_BUDGET + 7); // the item
    CHECK_EQ(Reply[4], SCR_REFUSE_STACK);                      // the refusal code

    // A slot that holds nothing has no record to report: the request is refused.
    const uint8_t Empty = 9;
    CHECK(!R.Answered(SCR_CID_REPORT, &Empty, 1));
}

//---- CID 4: set state --------------------------------------------------------
static void TestSetState() {
    Rig R;
    Prog F(4, 4, SCR_PROP_ENCODING | SCR_PROP_RUN_ON_LOAD);
    F.imm(1).imm(0).op(ScrOpDivide, 2).store(0).halt();
    R.AddFile(F.I, 0x010);
    CHECK_EQ(R.Load(0x010, 0), SCR_REFUSE_NONE);
    R.M.Tick(0);
    ScrSlot *S = R.M.Loaded(0);
    CHECK(S->State == (uint8_t)ScrState::Error);

    // Start clears the fault, the pointer, the stack and the call depth.
    S->StackTop = 3;
    S->CallDepth = 1;
    S->CallStack[0] = 4;
    S->Ip = 3;
    std::vector<uint8_t> Reply = R.Action(0, ScrActionStart);
    Print("CID 4 start a faulted slot", Reply);
    CHECK_EQ(Reply.size(), 1);
    CHECK_EQ(Reply[0], SCR_REFUSE_NONE);
    CHECK(S->State == (uint8_t)ScrState::Running);
    CHECK_EQ(S->Ip, 0);
    CHECK_EQ(S->StackTop, 0);
    CHECK_EQ(S->CallDepth, 0);
    CHECK_EQ(S->FaultCode, SCR_ERR_NONE);
    CHECK_EQ(S->FaultIp, SCR_NO_INSTRUCTION);

    // Pause keeps the pointer, resume runs again, stop puts it back at instruction 0.
    S->Ip = 2;
    Reply = R.Action(0, ScrActionPause);
    Print("CID 4 pause", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_NONE);
    CHECK(S->State == (uint8_t)ScrState::Paused);
    CHECK_EQ(S->Ip, 2);
    Reply = R.Action(0, ScrActionResume);
    Print("CID 4 resume", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_NONE);
    CHECK(S->State == (uint8_t)ScrState::Running);
    Reply = R.Action(0, ScrActionStop);
    Print("CID 4 stop", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_NONE);
    CHECK(S->State == (uint8_t)ScrState::Stopped);
    CHECK_EQ(S->Ip, 0);
    CHECK_EQ(S->StackTop, 0);

    // An action that cannot be carried out, and an action that is not one.
    Reply = R.Action(0, ScrActionPause); // Stopped: nothing to pause
    Print("CID 4 pause while stopped", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_OPERAND);
    Reply = R.Action(0, 7);
    Print("CID 4 unknown action 7", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_OPERAND);
    const uint8_t NoSlot[2] = { 9, ScrActionStart };
    CHECK(!R.Answered(SCR_CID_SET_STATE, NoSlot, 2));
}

//---- CID 5: the internal state ----------------------------------------------
static void TestInternal() {
    Rig R;
    R.AddFile(Counter(), 0x010);
    CHECK_EQ(R.Load(0x010, 0), SCR_REFUSE_NONE);
    ScrSlot *S = R.M.Loaded(0);

    S->Cells[0] = 0x11111111;
    S->Cells[1] = 0x22222222;
    S->Cells[2] = 0x33333333;
    S->Cells[3] = 0x44444444;
    S->StackTop = 2;
    S->Stack[0] = 0xAABBCCDD; // deepest
    S->Stack[1] = 0x01020304; // top
    S->CallDepth = 2;
    S->CallStack[0] = 0x0011; // deepest
    S->CallStack[1] = 0x0022;

    const uint8_t Slot = 0;
    std::vector<uint8_t> Reply = R.Code(SCR_CID_INTERNAL, &Slot, 1);
    Print("CID 5 cells/stack/call stack", Reply, 40);
    const uint16_t Cells = (uint16_t)(Reply[0] | (Reply[1] << 8));
    CHECK_EQ(Cells, 4); // CellCount
    CHECK_EQ(Reply.size(), (size_t)(2 + 4 * Cells + 1 + 4 * 2 + 1 + 2 * 2));
    CHECK_EQ(Reply[2] | (Reply[3] << 8) | (Reply[4] << 16) | ((uint32_t)Reply[5] << 24), 0x11111111u);
    CHECK_EQ(Reply[6] | (Reply[7] << 8) | (Reply[8] << 16) | ((uint32_t)Reply[9] << 24), 0x22222222u);
    size_t Off = 2 + 4 * Cells;
    CHECK_EQ(Reply[Off], 2); // the operation stack's depth
    CHECK_EQ(Reply[Off + 1] | (Reply[Off + 2] << 8) | (Reply[Off + 3] << 16) |
                 ((uint32_t)Reply[Off + 4] << 24),
             0xAABBCCDDu); // deepest first
    Off += 1 + 4 * 2;
    CHECK_EQ(Reply[Off], 2); // the call stack's depth
    CHECK_EQ(Reply[Off + 1] | (Reply[Off + 2] << 8), 0x0011); // deepest first
    CHECK_EQ(Reply[Off + 3] | (Reply[Off + 4] << 8), 0x0022);

    const uint8_t Empty = 3;
    CHECK(!R.Answered(SCR_CID_INTERNAL, &Empty, 1));
}

//---- Byte-exact reply images and the fragment cut (t_fa415c42) ---------------
//
// A management reply is a byte count and a byte reader, so the failure this section guards is a
// SHIFT: every field still "parses" - from the wrong offsets - and a CHECK on a field's value then
// reads a plausible number. (That is what was reported for CID 5: the two bytes after the count
// read as a gap, when they are the low half of cell 0.) So each payload kind is asserted as a whole
// byte IMAGE, built from the documented layout (Docs/Services/Script.md "Management Commands (050x)")
// by this file's own little-endian writer, never by asking ReplyByte twice.
//
// The five kinds that leave the device and their documented sizes:
//   CID 1  refusal code u8, item u16                                      3 bytes
//   CID 3  the report record: state u8, depth u8, word u16, error u32      8 bytes
//   CID 5  count u16, cells u32xN, top u8, stack u32xT, depth u8,
//          return words u16xD                           2 + 4N + 1 + 4T + 1 + 2D
//   CID 0  a file id u16 per slot, 0xFFFF where the slot is empty 2 * MAX_SCRIPTS
//   CID 7  a result code u8 (so do 2, 4 and 6)                             1 byte
// CID 0 and 5 are the streamed ones, so they are also cut into fragments here through
// ScriptReply.h - the same arithmetic the device layer sends with - and each fragment's 4-byte
// [current u16][total u16] header is written by Packet.h's own WriteFragInfo.

// The reply, as one image, against the image the layout says. On a difference it names the first
// byte that disagrees, because "3 bytes, want 3 bytes" would hide exactly the shift.
static void ExpectBytes(const char *What, const std::vector<uint8_t> &Reply,
                        const std::vector<uint8_t> &Want, size_t PrintMax = 40) {
    Print(What, Reply, PrintMax);
    CHECK_EQ(Reply.size(), Want.size());
    const size_t N = Reply.size() < Want.size() ? Reply.size() : Want.size();
    size_t First = (size_t)-1;
    for (size_t i = 0; i < N; ++i)
        if (Reply[i] != Want[i]) { First = i; break; }
    if (First != (size_t)-1) {
        std::printf("  %-26s want:", "");
        for (size_t i = 0; i < Want.size() && i < PrintMax; ++i) std::printf(" %02X", Want[i]);
        std::printf("%s\n", Want.size() > PrintMax ? " ..." : "");
        std::printf("  first difference at byte %u: got %02X, want %02X\n",
                    (unsigned)First, Reply[First], Want[First]);
    }
    CHECK(First == (size_t)-1);
}

// A slot the layout boundaries need and no file can express: CellCount 0, or 255 cells, or a full
// operation stack. Attached to the registry directly, and owned here (the manager does not free a
// record a load did not create).
struct RawSlot {
    ScrSlot *S = nullptr;
    uint32_t *Cell = nullptr;
    uint32_t *Stack = nullptr;
    RawSlot(Rig &R, uint16_t Slot, uint16_t Cells, uint8_t StackCells) {
        S = new ScrSlot();
        S->Slot = Slot;
        S->FileId = 0x055;
        S->CellCount = Cells;
        S->LocalCellCount = Cells;
        Cell = new uint32_t[Cells ? Cells : 1];
        for (uint16_t i = 0; i < Cells; ++i) Cell[i] = 0xA5B6C7D8u + i * 0x01010101u;
        S->Cells = Cell;
        Stack = new uint32_t[SCR_STACK_CELLS];
        for (uint32_t i = 0; i < SCR_STACK_CELLS; ++i) Stack[i] = 0;
        S->Stack = Stack;
        S->StackTop = StackCells;
        R.M.Slots.Entry[Slot] = S;
    }
    ~RawSlot() {
        delete[] Cell;
        delete[] Stack;
        delete S;
    }
};

// The reply as the device puts it on the wire: one frame per fragment, each 4-byte frag info
// followed by its content slice, concatenated back to the reply it was cut from.
static std::vector<std::vector<uint8_t>> FragmentReply(const std::vector<uint8_t> &Reply,
                                                       bool WordStream) {
    const uint16_t Total = (uint16_t)Reply.size();
    const ScrReplySplit Split = ScrReplySplitFor(Total, WordStream);
    std::vector<std::vector<uint8_t>> Out;
    size_t Covered = 0;
    for (uint16_t F = 0; F < Split.Frags; ++F) {
        const uint16_t Off = ScrReplyFragOffset(Split, F);
        const uint16_t N = ScrReplyFragLen(Split, Total, F);
        std::vector<uint8_t> Frame(4, 0);
        WriteFragInfo(Frame.data(), F, Split.Frags);
        Frame.insert(Frame.end(), Reply.begin() + Off, Reply.begin() + Off + N);
        Out.push_back(std::move(Frame));
        Covered += N;
    }
    // The cut may not drop or repeat a byte of the reply: the fragments' contents ARE the reply.
    CHECK_EQ(Covered, Reply.size());
    CHECK_EQ(Out.size(), Split.Frags);
    return Out;
}

static void PrintFrags(const char *What, const std::vector<std::vector<uint8_t>> &Frags) {
    for (size_t F = 0; F < Frags.size(); ++F) {
        const std::vector<uint8_t> &B = Frags[F];
        std::printf("  %-26s frag %u/%u info=%02X %02X %02X %02X content=%u B:",
                    F == 0 ? What : "", (unsigned)F, (unsigned)Frags.size(),
                    B[0], B[1], B[2], B[3], (unsigned)(B.size() - 4));
        for (size_t i = 4; i < B.size() && i < 44; ++i) std::printf(" %02X", B[i]);
        std::printf("%s\n", B.size() > 44 ? " ..." : "");
    }
}

// CID 5, byte-exact, on the two shapes the rig actually answered (slot 22 of SCR_102 and slot 21 of
// SCR_101). These are the live payloads: 24 B and 20 B, with no gap behind the count - the cell
// pair `00 00 07 00` is ONE little-endian u32 (0x00070000), and the same pattern repeats for every
// integral-looking cell.
static void TestReplyImageCid5() {
    {
        Rig R;
        R.AddFile(Counter(), 0x010); // 4 cells
        CHECK_EQ(R.Load(0x010, 22), SCR_REFUSE_NONE);
        ScrSlot *S = R.M.Loaded(22);
        S->Cells[0] = 0x00070000;
        S->Cells[1] = 0x00010000;
        S->Cells[2] = 0;
        S->Cells[3] = 0;
        S->StackTop = 1;
        S->Stack[0] = 0x00070000;
        S->CallDepth = 0;

        const uint8_t Slot = 22;
        std::vector<uint8_t> Reply = R.Code(SCR_CID_INTERNAL, &Slot, 1);
        std::vector<uint8_t> Want;
        Put16(Want, 4);
        Put32(Want, 0x00070000);
        Put32(Want, 0x00010000);
        Put32(Want, 0);
        Put32(Want, 0);
        Want.push_back(1); // operation-stack depth
        Put32(Want, 0x00070000);
        Want.push_back(0); // call depth
        ExpectBytes("CID 5 slot 22 (the rig's readback)", Reply, Want);
        CHECK_EQ(Reply.size(), 24);

        // The whole reply is one fragment, and that fragment is the reply with a 4-byte header.
        const std::vector<std::vector<uint8_t>> Frags = FragmentReply(Reply, false);
        PrintFrags("CID 5 slot 22 on the wire", Frags);
        CHECK_EQ(Frags.size(), 1);
        CHECK_EQ(Frags[0].size(), Reply.size() + 4);
        CHECK_EQ(Frags[0][0] | (Frags[0][1] << 8), 0); // current
        CHECK_EQ(Frags[0][2] | (Frags[0][3] << 8), 1); // total
        CHECK(std::memcmp(Frags[0].data() + 4, Reply.data(), Reply.size()) == 0);
    }
    {
        // The other live shape: a loop counter and its limit, operation stack empty.
        Rig R;
        R.AddFile(Counter(), 0x010);
        CHECK_EQ(R.Load(0x010, 21), SCR_REFUSE_NONE);
        ScrSlot *S = R.M.Loaded(21);
        S->Cells[0] = 1;
        S->Cells[1] = 400;
        S->Cells[2] = 0;
        S->Cells[3] = 0;
        S->StackTop = 0;
        S->CallDepth = 0;
        const uint8_t Slot = 21;
        std::vector<uint8_t> Reply = R.Code(SCR_CID_INTERNAL, &Slot, 1);
        std::vector<uint8_t> Want;
        Put16(Want, 4);
        Put32(Want, 1);
        Put32(Want, 400);
        Put32(Want, 0);
        Put32(Want, 0);
        Want.push_back(0); // StackTop 0: the depth byte, and no stack bytes behind it
        Want.push_back(0); // CallDepth 0
        ExpectBytes("CID 5 slot 21 (counter and limit)", Reply, Want);
        CHECK_EQ(Reply.size(), 20);
    }
}

// CID 5 at the ends of its three buffers: CellCount 0 and 255, a full operation stack, and the call
// stack at SCR_CALL_DEPTH. The reply length is 2 + 4N + 1 + 4T + 1 + 2D every time, and the last
// fragment is the remainder - the case a split that adds or drops a fragment header gets wrong.
static void TestInternalBoundaries() {
    {
        Rig R;
        RawSlot Slot(R, 4, 0, 0); // CellCount 0: count, depth, depth - four bytes
        const uint8_t Id = 4;
        std::vector<uint8_t> Reply = R.Code(SCR_CID_INTERNAL, &Id, 1);
        std::vector<uint8_t> Want;
        Put16(Want, 0);
        Want.push_back(0);
        Want.push_back(0);
        ExpectBytes("CID 5 CellCount 0", Reply, Want);
    }
    {
        Rig R;
        RawSlot Slot(R, 5, 255, 0); // the widest cell space a reply can report
        const uint8_t Id = 5;
        std::vector<uint8_t> Reply = R.Code(SCR_CID_INTERNAL, &Id, 1);
        std::vector<uint8_t> Want;
        Put16(Want, 255);
        for (uint16_t i = 0; i < 255; ++i) Put32(Want, 0xA5B6C7D8u + i * 0x01010101u);
        Want.push_back(0);
        Want.push_back(0);
        ExpectBytes("CID 5 CellCount 255", Reply, Want, 32);
        CHECK_EQ(Reply.size(), 2 + 4 * 255 + 1 + 0 + 1 + 0);
        const std::vector<std::vector<uint8_t>> Frags = FragmentReply(Reply, false);
        PrintFrags("CID 5 255 cells on the wire", Frags);
        CHECK_EQ(Frags.size(), 10); // 1024 B over 112 B fragments: 9 full, 16 B left
        CHECK_EQ(Frags[9].size() - 4, 16);
    }
    {
        Rig R;
        RawSlot Slot(R, 6, 1, SCR_STACK_CELLS); // the operation stack full
        ScrSlot *S = R.M.At(6);
        for (uint16_t i = 0; i < SCR_STACK_CELLS; ++i) S->Stack[i] = 0x0F0F0000u + i;
        const uint8_t Id = 6;
        std::vector<uint8_t> Reply = R.Code(SCR_CID_INTERNAL, &Id, 1);
        std::vector<uint8_t> Want;
        Put16(Want, 1);
        Put32(Want, 0xA5B6C7D8u);
        Want.push_back((uint8_t)SCR_STACK_CELLS);
        for (uint16_t i = 0; i < SCR_STACK_CELLS; ++i) Put32(Want, 0x0F0F0000u + i);
        Want.push_back(0); // call depth
        ExpectBytes("CID 5 full operation stack", Reply, Want, 32);
        CHECK_EQ(Reply.size(), 2 + 4 * 1 + 1 + 4 * SCR_STACK_CELLS + 1 + 0);
        // 136 B crosses a fragment boundary: 112 + 24, and the joins ARE the reply.
        const std::vector<std::vector<uint8_t>> Frags = FragmentReply(Reply, false);
        PrintFrags("CID 5 stack across a fragment", Frags);
        CHECK_EQ(Frags.size(), 2);
        CHECK_EQ(Frags[0].size() - 4, 112);
        CHECK_EQ(Frags[1].size() - 4, 24);
        std::vector<uint8_t> Joined;
        for (const std::vector<uint8_t> &F : Frags) Joined.insert(Joined.end(), F.begin() + 4, F.end());
        CHECK_EQ(Joined.size(), Reply.size());
        CHECK(std::memcmp(Joined.data(), Reply.data(), Reply.size()) == 0);
    }
    {
        Rig R;
        RawSlot Slot(R, 7, 1, 0); // the call stack at its limit: eight return words
        ScrSlot *S = R.M.At(7);
        S->CallDepth = SCR_CALL_DEPTH;
        for (uint8_t i = 0; i < SCR_CALL_DEPTH; ++i) S->CallStack[i] = (uint16_t)(0x1100 + i);
        const uint8_t Id = 7;
        std::vector<uint8_t> Reply = R.Code(SCR_CID_INTERNAL, &Id, 1);
        std::vector<uint8_t> Want;
        Put16(Want, 1);
        Put32(Want, 0xA5B6C7D8u);
        Want.push_back(0);                    // StackTop 0
        Want.push_back(SCR_CALL_DEPTH);       // call depth at the limit
        for (uint8_t i = 0; i < SCR_CALL_DEPTH; ++i) Put16(Want, (uint16_t)(0x1100 + i));
        ExpectBytes("CID 5 call stack at its limit", Reply, Want);
        CHECK_EQ(Reply.size(), 2 + 4 + 1 + 0 + 1 + 2 * SCR_CALL_DEPTH);
    }
}

// CID 0: a u16 file id per slot, 0xFFFF where the slot is empty, and a word stream cut 32 entries
// (64 B) a fragment. Empty slots are the majority in every real map, so their 0xFFFF pattern is
// what a shifted join would corrupt first.
static void TestReplyImageSlotMap() {
    Rig R;
    R.AddFile(Counter(), 0x010);
    R.AddFile(Counter(), 0x011);
    CHECK_EQ(R.Load(0x010, 3), SCR_REFUSE_NONE);
    CHECK_EQ(R.Load(0x011, 5), SCR_REFUSE_NONE);

    std::vector<uint8_t> Reply = R.Map();
    std::vector<uint8_t> Want;
    for (uint16_t Slot = 0; Slot < SCR_MAX_SLOTS; ++Slot) {
        if (Slot == 3) Put16(Want, 0x010);
        else if (Slot == 5) Put16(Want, 0x011);
        else Put16(Want, 0xFFFF);
    }
    ExpectBytes("CID 0 slot map (256 slots)", Reply, Want, 24);
    CHECK_EQ(Reply.size(), 2 * SCR_MAX_SLOTS);

    const std::vector<std::vector<uint8_t>> Frags = FragmentReply(Reply, true);
    PrintFrags("CID 0 slot map fragments 0 and 1", Frags);
    CHECK_EQ(Frags.size(), 8); // 512 B over 64 B word fragments
    for (const std::vector<uint8_t> &F : Frags) CHECK_EQ(F.size() - 4, MAX_FRAG_WORD_BYTES);
    // Fragment 0 is slots 0..31: three empty, slot 3's file id, one empty, slot 5's, the rest empty.
    CHECK_EQ(Frags[0][4] | (Frags[0][5] << 8), 0xFFFF);
    CHECK_EQ(Frags[0][4 + 6] | (Frags[0][5 + 6] << 8), 0x010);   // slot 3
    CHECK_EQ(Frags[0][4 + 10] | (Frags[0][11] << 8), 0x011);     // slot 5
    CHECK_EQ(Frags[7][4] | (Frags[7][5] << 8), 0xFFFF);          // slot 224 is empty
    std::vector<uint8_t> Joined;
    for (const std::vector<uint8_t> &F : Frags) Joined.insert(Joined.end(), F.begin() + 4, F.end());
    CHECK_EQ(Joined.size(), Reply.size());
    CHECK(std::memcmp(Joined.data(), Reply.data(), Reply.size()) == 0);
}

// CID 1 [code][item] and CID 3's report record, byte-exact - the two fixed-width replies that ride
// behind a load and a report in every app interaction.
static void TestReplyImageFixed() {
    Rig R;
    R.AddFile(Counter(), 0x010);
    std::vector<uint8_t> Reply = R.LoadReply(0x010, 3);
    const uint8_t Loaded[3] = { SCR_REFUSE_NONE, 0x00, 0x00 };
    ExpectBytes("CID 1 load into slot 3", Reply, std::vector<uint8_t>(Loaded, Loaded + 3));

    // A second load into the same slot: the refusal code, then the item (the slot).
    Reply = R.LoadReply(0x010, 3);
    const uint8_t Occupied[3] = { SCR_REFUSE_OCCUPIED, 0x03, 0x00 };
    ExpectBytes("CID 1 occupied slot", Reply, std::vector<uint8_t>(Occupied, Occupied + 3));

    // CID 3 at a stopped slot: state, call depth, the instruction word, the error word.
    const uint8_t Slot = 3;
    Reply = R.Report(Slot);
    const uint8_t Stopped[8] = { (uint8_t)ScrState::Stopped, 0, 0x00, 0x00, 0, 0, 0, 0 };
    ExpectBytes("CID 3 stopped slot", Reply, std::vector<uint8_t>(Stopped, Stopped + 8));

    // CID 3 at a load-failed slot: the refusal code in Error, its item in Word, depth 0.
    Prog Big(SCR_CELL_BUDGET + 1, 4);
    Big.halt();
    R.AddFile(Big.I, 0x012);
    Reply = R.LoadReply(0x012, 8);
    const uint8_t Budget[3] = { SCR_REFUSE_STACK, (uint8_t)((SCR_CELL_BUDGET + 1) & 0xFF),
                                (uint8_t)((SCR_CELL_BUDGET + 1) >> 8) };
    ExpectBytes("CID 1 cell budget refusal", Reply, std::vector<uint8_t>(Budget, Budget + 3));
    Reply = R.Report(8);
    const uint8_t Failed[8] = { (uint8_t)ScrState::LoadFailed, 0, (uint8_t)((SCR_CELL_BUDGET + 1) & 0xFF),
                                (uint8_t)((SCR_CELL_BUDGET + 1) >> 8), SCR_REFUSE_STACK, 0, 0, 0 };
    ExpectBytes("CID 3 load-failed slot", Reply, std::vector<uint8_t>(Failed, Failed + 8));
}

//---- CID 6: move to instruction ---------------------------------------------
static void TestMove() {
    Rig R;
    // `Push 0; PushImm 5; Store 0; Push 1; PushImm 7; Store 1; Halt`
    Prog P(4, 4);
    P.push(0).imm(5).store(0).push(1).imm(7).store(1).halt();
    R.AddFile(P.I, 0x010);
    CHECK_EQ(R.Load(0x010, 0), SCR_REFUSE_NONE);

    // The index is an INSTRUCTION index: 3 is `Push 1`, so the dispatch must write cell 1 only.
    const uint8_t Req[3] = { 0, 3, 0 };
    std::vector<uint8_t> Reply = R.Code(SCR_CID_MOVE, Req, 3);
    Print("CID 6 move to instruction 3", Reply);
    CHECK_EQ(Reply.size(), 1);
    CHECK_EQ(Reply[0], SCR_REFUSE_NONE);
    CHECK_EQ(R.M.Loaded(0)->Ip, 3);
    R.Action(0, ScrActionStart); // clear, then move again: Start puts the pointer back at 0
    CHECK_EQ(R.M.Loaded(0)->Ip, 0);
    R.Code(SCR_CID_MOVE, Req, 3);
    R.M.Tick(0);
    CHECK_EQ(R.M.Loaded(0)->Cells[1], 7u); // executed from instruction 3
    CHECK_EQ(R.M.Loaded(0)->Cells[0], 0u); // the skipped instructions wrote nothing

    // Past the body's last instruction: SCRIPT_REFUSE_OPERAND.
    const uint16_t IpBefore = R.M.Loaded(0)->Ip;
    const uint8_t Past[3] = { 0, 8, 0 }; // the body is 7 instructions, so index 8 is outside
    Reply = R.Code(SCR_CID_MOVE, Past, 3);
    Print("CID 6 move past the body", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_OPERAND);
    CHECK_EQ(R.M.Loaded(0)->Ip, IpBefore); // unchanged
}

//---- CID 7: write cells ------------------------------------------------------
static void TestWriteCells() {
    Rig R;
    R.AddFile(Counter(), 0x010);
    CHECK_EQ(R.Load(0x010, 0), SCR_REFUSE_NONE);
    ScrSlot *S = R.M.Loaded(0);

    // One frame: slot 0, first cell 1, count 3, then the three cells (4-byte header + 12).
    const uint8_t One[4 + 12] = { 0, 1, 0, 3,
                                  0x11, 0x11, 0x11, 0x11,
                                  0x22, 0x22, 0x22, 0x22,
                                  0x33, 0x33, 0x33, 0x33 };
    std::vector<uint8_t> Reply = R.Request(SCR_CID_WRITE_CELLS, One, sizeof(One));
    Print("CID 7 write 3 cells at 1", Reply);
    CHECK_EQ(Reply.size(), 1);
    CHECK_EQ(Reply[0], SCR_REFUSE_NONE);
    CHECK_EQ(S->Cells[1], 0x11111111u);
    CHECK_EQ(S->Cells[2], 0x22222222u);
    CHECK_EQ(S->Cells[3], 0x33333333u);
    CHECK_EQ(S->Cells[0], 0u);

    // Streamed: fragment 0 declares 4 cells and carries 2, fragment 1 carries the rest.
    const uint8_t F0[4 + 8] = { 0, 0, 0, 4,
                                0xAA, 0xAA, 0xAA, 0xAA,
                                0xBB, 0xBB, 0xBB, 0xBB };
    const uint8_t F1[8] = { 0xCC, 0xCC, 0xCC, 0xCC, 0xDD, 0xDD, 0xDD, 0xDD };
    std::vector<uint8_t> R0 = R.Request(SCR_CID_WRITE_CELLS, F0, sizeof(F0), 0, 2);
    std::vector<uint8_t> R1 = R.Request(SCR_CID_WRITE_CELLS, F1, sizeof(F1), 1, 2);
    Print("CID 7 stream fragment 0", R0);
    Print("CID 7 stream fragment 1 (last)", R1);
    CHECK_EQ(R0[0], SCR_REFUSE_NONE);
    CHECK_EQ(R1[0], SCR_REFUSE_NONE);
    CHECK_EQ(S->Cells[0], 0xAAAAAAAAu);
    CHECK_EQ(S->Cells[1], 0xBBBBBBBBu);
    CHECK_EQ(S->Cells[2], 0xCCCCCCCCu);
    CHECK_EQ(S->Cells[3], 0xDDDDDDDDu);

    // A range that ends past CellCount is SCRIPT_REFUSE_OPERAND, and nothing is written.
    const uint8_t Past[4 + 4] = { 0, 3, 0, 4, 0xEE, 0xEE, 0xEE, 0xEE }; // 3 + 4 > 4 cells
    Reply = R.Request(SCR_CID_WRITE_CELLS, Past, sizeof(Past));
    Print("CID 7 range past CellCount", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_OPERAND);
    CHECK_EQ(S->Cells[3], 0xDDDDDDDDu);
    CHECK_EQ(S->Cells[0], 0xAAAAAAAAu);

    // A stream that ends short of the count it declared is refused at its last fragment.
    const uint8_t S0[4 + 8] = { 0, 0, 0, 4, 1, 0, 0, 0, 2, 0, 0, 0 };
    const uint8_t S1[4] = { 3, 0, 0, 0 };
    CHECK_EQ(R.Request(SCR_CID_WRITE_CELLS, S0, sizeof(S0), 0, 2)[0], SCR_REFUSE_NONE);
    Reply = R.Request(SCR_CID_WRITE_CELLS, S1, sizeof(S1), 1, 2);
    Print("CID 7 stream short of its count", Reply);
    CHECK_EQ(Reply[0], SCR_REFUSE_OPERAND);

    // A middle fragment with no stream open is a refused request, not a write.
    CHECK(!R.Answered(SCR_CID_WRITE_CELLS, F1, sizeof(F1), 1, 2));
}

static void TestAccessFaultNames() {
    Rig R;
    WorldField Field;
    Field.Target = 0x00000101u;
    Field.Value = {458752};
    R.F.Fields = {Field};
    R.F.Dynamic = {0}; // block 0 is a dynamic one, so a registry change re-resolves it

    ScrLink Link{};
    Link.Block = 0;
    Link.Field = 0x0101;
    Link.Length = 4;

    Prog P(4, 2);
    P.op(ScrOpReadField, ScrAccessOperand(0, 1)).store(0).halt();
    P.I.Links = {Link};
    R.AddFile(P.I, 0x010);
    CHECK_EQ(R.Load(0x010, 0), SCR_REFUSE_NONE);

    const uint8_t Slot0 = 0;
    std::vector<uint8_t> B = R.Request(SCR_CID_ACCESS_FAULT, &Slot0, 1);
    Print("CID 8 before a fault", B);
    CHECK_EQ((int)B.size(), 6);
    for (uint8_t V : B) CHECK_EQ(V, 0);

    // With the block there the read succeeds, and CID 8 stays empty.
    R.Action(0, ScrActionStart);
    R.M.Tick(0);
    CHECK(R.M.Loaded(0)->State == (uint8_t)ScrState::Finished);

    // The block goes away, the registry moves, and the script runs again: the pass re-resolves the
    // dynamic link to nothing, CID 3 says ACCESS, and CID 8 names the link, the reason, the block
    // and the field.
    R.F.Fields.clear();
    R.F.Changed();
    R.Action(0, ScrActionStart);
    R.M.Tick(1);
    const std::vector<uint8_t> Rep = R.Report(0);
    Print("CID 3 after the block is gone", Rep);
    CHECK_EQ(Rep[SCR_REPORT_OFF_STATE], (uint8_t)ScrState::Error);
    CHECK_EQ(Rep[SCR_REPORT_OFF_ERROR], SCR_ERR_ACCESS);

    B = R.Request(SCR_CID_ACCESS_FAULT, &Slot0, 1);
    Print("CID 8 after the block is gone", B);
    CHECK_EQ((int)B.size(), 6);
    CHECK_EQ(B[0], 0);    // the link
    CHECK_EQ(B[1], SCR_ACCESS_UNRESOLVED);
    CHECK_EQ(B[2], 0x00); // the block index: type 0, instance 0
    CHECK_EQ(B[3], 0x00);
    CHECK_EQ(B[4], 0x01); // the Field&Key: field 1, key 1
    CHECK_EQ(B[5], 0x01);

    // Start clears the fault and the names with it.
    R.Action(0, ScrActionStart);
    B = R.Request(SCR_CID_ACCESS_FAULT, &Slot0, 1);
    CHECK_EQ((int)B.size(), 6);
    for (uint8_t V : B) CHECK_EQ(V, 0);

    // A slot that holds nothing has nothing to answer, and a request without its slot is malformed.
    const uint8_t Slot9 = 9;
    CHECK(R.Request(SCR_CID_ACCESS_FAULT, &Slot9, 1).empty());
    CHECK(R.Request(SCR_CID_ACCESS_FAULT, nullptr, 0).empty());
}

//---- The pass: one dispatch per slot, in slot order -------------------------
static void TestPass() {
    Rig R;
    Prog Zero(4, 4, SCR_PROP_ENCODING | SCR_PROP_RUN_ON_LOAD);
    Zero.push(0).imm(1).op(ScrOpAdd, 2).store(0).halt();
    R.AddFile(Zero.I, 0x010);
    Prog One(4, 4, SCR_PROP_ENCODING | SCR_PROP_RUN_ON_LOAD);
    One.push(1).imm(1).op(ScrOpAdd, 2).store(1).halt();
    R.AddFile(One.I, 0x011);
    CHECK_EQ(R.Load(0x011, 1), SCR_REFUSE_NONE); // the higher slot
    CHECK_EQ(R.Load(0x010, 0), SCR_REFUSE_NONE); // the lower slot

    R.M.Tick(0);
    // Each slot ran one dispatch (each program is a straight line ending in Halt): +1 each, once.
    CHECK_EQ(R.M.Loaded(0)->Cells[0], 1u);
    CHECK_EQ(R.M.Loaded(1)->Cells[1], 1u);
    CHECK(R.M.Loaded(0)->State == (uint8_t)ScrState::Finished);
    CHECK(R.M.Loaded(1)->State == (uint8_t)ScrState::Finished);
    R.M.Tick(1);
    CHECK_EQ(R.M.Loaded(0)->Cells[0], 1u); // a Finished slot is not dispatched again
}

//---- The verbs: LoadScript / UnloadScript reach the same registry ------------
static void TestVerbs() {
    Rig R;
    R.AddFile(Counter(), 0x010);
    R.AddFile(Counter(), 0x011);
    CHECK_EQ(R.Load(0x010, 0), SCR_REFUSE_NONE);

    // `PushImm 0x11 (file id); PushImm 2 (slot); LoadScript; Halt` - the file id is deeper.
    Prog P(4, 4, SCR_PROP_ENCODING | SCR_PROP_RUN_ON_LOAD);
    P.imm(0x011).imm(2).op(ScrOpLoadScript).halt();
    R.AddFile(P.I, 0x012);
    CHECK_EQ(R.Load(0x012, 1), SCR_REFUSE_NONE);
    R.M.Tick(0);
    CHECK(R.M.Loaded(2) != nullptr);
    CHECK_EQ(R.M.Loaded(2)->FileId, 0x011);

    // `PushImm 2; UnloadScript; Halt` in a second script unloads it again.
    Prog U(4, 4, SCR_PROP_ENCODING | SCR_PROP_RUN_ON_LOAD);
    U.imm(2).op(ScrOpUnloadScript).halt();
    R.AddFile(U.I, 0x013);
    CHECK_EQ(R.Load(0x013, 3), SCR_REFUSE_NONE);
    R.M.Tick(1);
    CHECK(R.M.At(2) == nullptr);
}

//---- The boot load -----------------------------------------------------------
static void TestBootLoad() {
    Rig R;
    Image Boot = Counter();
    Boot.Properties = (uint16_t)(SCR_PROP_ENCODING | SCR_PROP_LOAD_ON_BOOT | SCR_PROP_RUN_ON_LOAD |
                                 (5u << SCR_PROP_SLOT_SHIFT));
    R.AddFile(Boot, 0x020);
    R.AddFile(Counter(), 0x021); // no load-on-boot

    CHECK(R.M.LoadIfBoot(0x020));
    CHECK(R.M.Loaded(5) != nullptr);
    CHECK(R.M.Loaded(5)->State == (uint8_t)ScrState::Running);
    CHECK(!R.M.LoadIfBoot(0x021));
    CHECK(R.M.At(0) == nullptr);
    // A library is not a script: Load on boot is skipped even when the bit is set.
    Image Lib = Counter();
    Lib.Properties = (uint16_t)(SCR_PROP_ENCODING | SCR_PROP_LOAD_ON_BOOT | SCR_PROP_FUNCTION_LIBRARY |
                                (6u << SCR_PROP_SLOT_SHIFT));
    R.AddFile(Lib, 0x022);
    CHECK(!R.M.LoadIfBoot(0x022));
}

int main() {
    std::printf("### script management CIDs (0-8) over the real loader and interpreter\n");
    TestSlotMap();
    TestLoad();
    TestUnload();
    TestReport();
    TestSetState();
    TestInternal();
    TestReplyImageCid5();
    TestInternalBoundaries();
    TestReplyImageSlotMap();
    TestReplyImageFixed();
    TestMove();
    TestWriteCells();
    TestPass();
    TestAccessFaultNames();
    TestVerbs();
    TestBootLoad();

    if (failures) {
        std::printf("FAILED %d of %d checks\n", failures, checks);
        return 1;
    }
    std::printf("PASS: %d checks\n", checks);
    return 0;
}
