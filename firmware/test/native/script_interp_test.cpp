// The script interpreter (Core/Services/ScriptInterp.h), on the host.
//
// Every program here is assembled in RAM and loaded through the real loader
// (Core/Services/ScriptLoader.h), so a dispatch runs over exactly the copy the device would hold:
// the cell space, the 32-cell stack, the call stack and the words. The world the interpreter
// reaches - fields, the log, the script verbs - is an in-RAM table (ScrWorld).
//
// What is asserted:
//   - every opcode the loader accepts is dispatched here (ScrOpHandled agrees with ScrOpParamKind
//     over all 256 bytes), and a word the loader would have refused faults UNKNOWN_OP;
//   - the n-ary folds with their stated direction, the six vector operations, every conversion,
//     the stack manipulation, and both range copies;
//   - the stack and call-stack faults: a push past StackDepth, a pop of an empty stack, a ninth
//     nested call, and a Return on an empty call stack;
//   - the five ends of a dispatch: Halt, Yield, a park (Delay/WaitUntil), a fault, and the
//     2,048-instruction budget - the budget reached by a loop that never yields;
//   - Yield is what makes a loop advance one iteration per dispatch: the same loop with and
//     without it differs by a fault, not by speed;
//   - bindings refresh around every dispatch and not around a skipped one, a failed read binding
//     leaves its cells alone, and a failed field instruction pushes a blank plus its status;
//   - NOT_IMPL fires: this file is built a second time with -DSCR_INTERP_OMIT_NOP, where a Nop
//     falls through the dispatcher's switch on purpose.

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <utility>
#include <vector>

#include "check.h"

#include "Core/Services/ScriptInterp.h"

// ---- A file in the spec's layout --------------------------------------------
// A script states FunctionCount 0 and carries no entry table (a local function is compiled into
// the body, and a Call names its instruction index), so this builder emits neither.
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
    // The header counts 4-byte instructions, then two reserved bytes (offset 14).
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

// ---- The byte source, the Register and the outside world --------------------
struct Field {
    uint32_t Target = 0; // the BlockInfo a link's (Block, Field) pair makes
    uint16_t Type = (uint16_t)DataType::Number;
    uint16_t Size = 4;   // bytes
    bool Writable = true;
    std::vector<uint32_t> Value; // the field's cells; their memory IS what a link resolves to
    uint8_t Status = 0;          // what a foreign read or write answers

    // The field's bytes, grown to cover its declared size: a resolved address points into this, so a
    // script's write lands in Value and a reader sees it.
    uint8_t *Bytes() {
        const size_t Span = ScrCellSpan(Size);
        if (Value.size() < Span) Value.resize(Span, 0);
        return (uint8_t *)Value.data();
    }
};

struct Store {
    std::vector<uint16_t> Ids;
    std::vector<std::vector<uint8_t>> Files;
    std::vector<Field> Fields;
    std::vector<uint16_t> Dynamic; // block indices the registry counts as dynamic
    uint32_t Generation = 0;       // the registry's structural counter
    std::vector<uint32_t> Logs;
    std::vector<uint32_t> Writes; // the first word of every write, in order
    uint32_t LastWriteTarget = 0;
    uint16_t LastWriteDevice = 0;
    uint16_t LastWriteCount = 0;
    uint32_t ReadDevice = 0;
    uint8_t VerbStatus = 0;
    uint32_t LastVerb = 0xFFFF, LastVerbA = 0, LastVerbB = 0;
    int VerbCalls = 0;
    int Infos = 0;

    void Add(uint16_t Id, std::vector<uint8_t> Bytes) {
        Ids.push_back(Id);
        Files.push_back(std::move(Bytes));
    }
    const std::vector<uint8_t> *Find(uint16_t Id) const {
        for (size_t i = 0; i < Ids.size(); i++)
            if (Ids[i] == Id) return &Files[i];
        return nullptr;
    }
    Field *FieldAt(uint32_t Target) {
        for (Field &F : Fields)
            if (F.Target == Target) return &F;
        return nullptr;
    }
};

static bool StoreSize(void *Ctx, uint16_t Id, uint32_t &Bytes) {
    const std::vector<uint8_t> *F = ((Store *)Ctx)->Find(Id);
    if (!F) return false;
    Bytes = (uint32_t)F->size();
    return true;
}
static bool StoreRead(void *Ctx, uint16_t Id, uint32_t Offset, void *Dst, uint32_t Len) {
    const std::vector<uint8_t> *F = ((Store *)Ctx)->Find(Id);
    if (!F || Offset > F->size() || Len > F->size() - Offset) return false;
    if (Len) memcpy(Dst, F->data() + Offset, Len);
    return true;
}
// A link's (Block, Field) pair against the store's fields: (Block << 16) | Field IS the BlockInfo
// the Register decodes, so a test still writes a field as one word.
static bool StoreResolveLink(void *Ctx, uint16_t Block, uint16_t FieldKey, ValueInfo &Meta,
                             uint8_t *&Data, uint8_t &Why) {
    Store *S = (Store *)Ctx;
    const uint32_t Target = ((uint32_t)Block << 16) | FieldKey;
    for (Field &F : S->Fields) {
        if (F.Target != Target) continue;
        Meta.Type = F.Type;
        Meta.Size = F.Size;
        Meta.Flags = F.Writable ? 0 : ValueReadOnly;
        Data = F.Bytes();
        Why = SCR_BIND_OK;
        return true;
    }
    // The store's blocks are the ones its fields name: a BlockInfo's type is its high 10 bits and
    // its instance the next 6 (Core/Services/RegisterDefs.h decodes the same layout).
    for (const Field &F : S->Fields) {
        if ((F.Target >> 16) != Block) continue;
        Why = SCR_BIND_NO_FIELD;
        return false;
    }
    Why = SCR_BIND_NO_BLOCK;
    return false;
}

// The registry's own ranges, as the store declares them: a dynamic link is re-resolved on a change,
// a static one is never touched.
static bool StoreBlockDynamic(void *Ctx, uint16_t Block) {
    for (uint16_t B : ((Store *)Ctx)->Dynamic)
        if (B == Block) return true;
    return false;
}
static uint32_t StoreGeneration(void *Ctx) { return ((Store *)Ctx)->Generation; }
// Register holds a field's length in cells; this is the one place the interpreter asks for it.
static bool WorldFieldCount(void *Ctx, uint16_t Device, uint32_t Target, uint16_t &Cells) {
    (void)Device;
    Store *S = (Store *)Ctx;
    const Field *F = S->FieldAt(Target);
    if (!F) return false;
    Cells = ScrCellSpan(F->Size);
    if (Cells == 0) Cells = 1;
    return true;
}
static uint8_t WorldFieldRead(void *Ctx, uint16_t Device, uint32_t Target, uint32_t *Cells, uint16_t Count) {
    Store *S = (Store *)Ctx;
    S->ReadDevice = Device;
    Field *F = S->FieldAt(Target);
    if (!F) return SCR_ERR_REGISTER;
    if (F->Status != SCR_ERR_NONE) return F->Status;
    for (uint16_t i = 0; i < Count; ++i) Cells[i] = i < F->Value.size() ? F->Value[i] : 0;
    return SCR_ERR_NONE;
}
static uint8_t WorldFieldWrite(void *Ctx, uint16_t Device, uint32_t Target, const uint32_t *Cells, uint16_t Count) {
    Store *S = (Store *)Ctx;
    S->LastWriteTarget = Target;
    S->LastWriteDevice = Device;
    S->LastWriteCount = Count;
    Field *F = S->FieldAt(Target);
    if (!F || !F->Writable) return SCR_ERR_REGISTER;
    if (F->Status != SCR_ERR_NONE) return F->Status;
    // One Register write over the field's first Count cells: the rest of the field keeps its value,
    // so a partial write is still a single whole-field write with an updated front.
    const uint16_t Span = ScrCellSpan(F->Size);
    if (F->Value.size() < Span) F->Value.resize(Span, 0);
    for (uint16_t i = 0; i < Count && i < Span; ++i) F->Value[i] = Cells[i];
    S->Writes.push_back(Count ? Cells[0] : 0);
    return SCR_ERR_NONE;
}
static void WorldLog(void *Ctx, uint32_t Code) { ((Store *)Ctx)->Logs.push_back(Code); }
static uint8_t WorldVerb(void *Ctx, uint8_t Verb, uint32_t A, uint32_t B) {
    Store *S = (Store *)Ctx;
    S->VerbCalls++;
    S->LastVerb = Verb;
    S->LastVerbA = A;
    S->LastVerbB = B;
    return S->VerbStatus;
}
static void WorldInfo(void *Ctx, const ScrSlot &) { ((Store *)Ctx)->Infos++; }

static ScrWorld MakeWorld(Store &S) {
    ScrWorld W;
    W.Ctx = &S;
    W.FieldCount = WorldFieldCount;
    W.FieldRead = WorldFieldRead;
    W.FieldWrite = WorldFieldWrite;
    W.ResolveLink = StoreResolveLink;
    W.BlockDynamic = StoreBlockDynamic;
    W.Generation = StoreGeneration;
    W.Log = WorldLog;
    W.Verb = WorldVerb;
    W.Info = WorldInfo;
    return W;
}

// ---- A loaded slot and its dispatches ---------------------------------------
struct Machine {
    Store S;
    ScrIo Io;
    ScrSlotTable T;
    ScrSlot *L = nullptr;

    bool Load(const Image &I, std::vector<Field> Fields = {}) {
        S.Fields = std::move(Fields);
        S.Add(0x010, BuildFile(I));
        Io = ScrIo();
        Io.Ctx = &S;
        Io.Size = StoreSize;
        Io.Read = StoreRead;
        Io.ResolveLink = StoreResolveLink;
        Io.Warn = nullptr;
        Io.Alloc = nullptr;
        Io.Free = nullptr;
        ScrResult R = ScrLoad(Io, T, 0x010, 0);
        L = R.Slot;
        if (R.Code == SCR_REFUSE_NONE && L) ScrSlotStart(*L); // Stopped -> Running at 0
        return R.Code == SCR_REFUSE_NONE;
    }
    ScrWorld World() { return MakeWorld(S); }
    ScrStop Tick(uint32_t Now) { return ScrTick(*L, Now, World()); }
    // A structural change to the registry: the counter moves, and the pass re-resolves this slot's
    // dynamic links before it dispatches anything (ScriptManage.h Tick does this for every slot).
    void RegistryChanged() {
        ++S.Generation;
        ScrWorld W = World();
        ScrRelinkDynamic(Io, *L, W);
    }
    ScrStop Dispatch(uint32_t Now) { return ScrDispatch(*L, Now, World()); }
    void Set(uint16_t Cell, uint32_t Value) { L->Cells[Cell] = Value; }
    void SetCells(std::initializer_list<std::pair<uint16_t, uint32_t>> V) {
        for (const auto &P : V) L->Cells[P.first] = P.second;
    }
    uint32_t Cell(uint16_t I) { return L->Cells[I]; }
    uint32_t Stack(uint16_t I) { return L->Stack[I]; }
    uint16_t Top() { return L->StackTop; }
    uint8_t State() { return L->State; }
    uint32_t Fault() { return L->FaultCode; }
    uint16_t FaultIp() { return L->FaultIp; }
};

// program building
static void Op(std::vector<uint16_t> &W, uint8_t Opcode, uint16_t Param = 0) {
    W.push_back((uint16_t)((uint16_t)Opcode << 8));
    W.push_back(Param);
}

struct Prog {
    Image I;
    Prog(uint16_t Cells, uint8_t Depth) {
        I.CellCount = Cells;
        I.LocalCellCount = Cells;
        I.StackDepth = Depth;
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

//---- 1. Opcode coverage ------------------------------------------------------
// Every opcode the loader accepts must be dispatched by this build. A future row in
// ScriptFile.h's table without a case here fails this, which is what keeps the dispatcher's
// NOT_IMPL branch meaning "accepted but not implemented" rather than "fell through".
static void TestOpcodeCoverage() {
    int assigned = 0;
    for (int Opcode = 0; Opcode < 256; ++Opcode) {
        ScrParam Kind;
        const bool Accepted = ScrOpParamKind((uint8_t)Opcode, Kind);
        const bool Handled = ScrOpHandled((uint8_t)Opcode);
        if (Accepted != Handled)
            std::printf("FAIL opcode 0x%02X: accepted=%d handled=%d\n", Opcode, (int)Accepted, (int)Handled);
        CHECK_EQ(Accepted, Handled);
        if (Accepted) ++assigned;
    }
    CHECK_EQ(assigned, 68); // the instruction table's 68 rows (CallLib is the Flow row 0x47)
}

//---- 2. n-ary arithmetic -----------------------------------------------------
static void TestNary() {
    // Add 4 over 1.0 + 2.0 + 3.0 + 4.0 = 10.0
    {
        Prog P(6, 4);
        P.push(0).push(1).push(2).push(3).op(ScrOpAdd, 4).store(4).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 65536}, {1, 131072}, {2, 196608}, {3, 262144}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(4), 655360);
        CHECK_EQ(M.Top(), 0);
    }
    // Subtract 3 folds left to right from the deepest: (10 - 3) - 2 = 5
    {
        Prog P(6, 3);
        P.push(0).push(1).push(2).op(ScrOpSubtract, 3).store(3).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 655360}, {1, 196608}, {2, 131072}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(3), 327680);
    }
    // Multiply 3: 1.5 * 2.0 * 2.0 = 6.0
    {
        Prog P(6, 3);
        P.push(0).push(1).push(2).op(ScrOpMultiply, 3).store(3).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 98304}, {1, 131072}, {2, 131072}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(3), 393216);
    }
    // Divide 3 also folds left to right: (100 / 5) / 2 = 10
    {
        Prog P(6, 3);
        P.push(0).push(1).push(2).op(ScrOpDivide, 3).store(3).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 6553600}, {1, 327680}, {2, 131072}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(3), 655360);
    }
    // Minimum 4 and Maximum 4 over cells 0..3
    {
        Prog P(6, 4);
        P.push(0).push(1).push(2).push(3).op(ScrOpMinimum, 4).store(4).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 65536}, {1, 196608}, {2, 131072}, {3, 262144}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(4), 65536);
    }
    {
        Prog P(6, 4);
        P.push(0).push(1).push(2).push(3).op(ScrOpMaximum, 4).store(4).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 65536}, {1, 196608}, {2, 131072}, {3, 262144}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(4), 262144);
    }
    // And 3: 1, 1, 0 -> 0; two operands -> Or 2: 0, 1 -> 1
    {
        Prog P(6, 3);
        P.push(0).push(1).push(2).op(ScrOpAnd, 3).store(3).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 1}, {1, 7}, {2, 0}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(3), 0);
    }
    {
        Prog P(6, 2);
        P.push(0).push(1).op(ScrOpOr, 2).store(2).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 0}, {1, 5}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(2), 1);
    }
    // Modulo: 7 % 3 = 1, and a zero modulus faults OPERAND at the instruction.
    {
        Prog P(6, 2);
        P.push(0).push(1).op(ScrOpModulo).store(2).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 7}, {1, 3}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(2), 1);
    }
    {
        Prog P(6, 2);
        P.push(0).push(1).op(ScrOpModulo).store(2).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 7}, {1, 0}});
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Error);
        CHECK_EQ(M.Fault(), SCR_ERR_OPERAND);
        CHECK_EQ(M.FaultIp(), 2);
    }
    // Absolute, Limit, Negate
    {
        Prog P(4, 1);
        P.push(0).op(ScrOpAbsolute).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, (uint32_t)(-(int32_t)196608)}}); // -3.0
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 196608);
    }
    {
        Prog P(6, 3);
        P.push(0).push(1).push(2).op(ScrOpLimit).store(3).halt(); // value, min, max
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 327680}, {1, 65536}, {2, 196608}}); // 5 in [1,3]
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(3), 196608);
    }
    {
        Prog P(4, 1);
        P.push(0).op(ScrOpNegate).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 196608}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), (uint32_t)(-(int32_t)196608));
    }
    // Power: 2 ^ 3 = 8
    {
        Prog P(4, 2);
        P.push(0).push(1).op(ScrOpPower).store(2).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 131072}, {1, 196608}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(2), 524288);
    }
    // Power domain: (-2) ^ 2.5 is TYPE.
    {
        Prog P(4, 2);
        P.push(0).push(1).op(ScrOpPower).store(2).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, (uint32_t)(-(int32_t)131072)}, {1, 163840}}); // -2, 2.5
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_TYPE);
    }
    // Transform: rotation 0, offset 0,0, scale 1,1, skew 0 -> the identity 2x3 matrix.
    {
        Prog P(12, 6);
        for (uint16_t i = 0; i < 6; ++i) P.push(i);
        P.op(ScrOpTransform);
        for (int i = 5; i >= 0; --i) P.store((uint16_t)(6 + i));
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 0}, {1, 0}, {2, 0}, {3, 65536}, {4, 65536}, {5, 0}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(6), 65536);
        CHECK_EQ(M.Cell(7), 0);
        CHECK_EQ(M.Cell(8), 0);
        CHECK_EQ(M.Cell(9), 0);
        CHECK_EQ(M.Cell(10), 65536);
        CHECK_EQ(M.Cell(11), 0);
    }
}

//---- 3. The six vector operations -------------------------------------------
static void TestVector() {
    // AddV 3: (1,2,3) + (0.5,0.5,0.5)
    {
        Prog P(12, 6);
        for (uint16_t i = 0; i < 6; ++i) P.push(i);
        P.op(ScrOpAddV, 3);
        for (int i = 2; i >= 0; --i) P.store((uint16_t)(6 + i));
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 65536}, {1, 131072}, {2, 196608}, {3, 32768}, {4, 32768}, {5, 32768}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(6), 98304);
        CHECK_EQ(M.Cell(7), 163840);
        CHECK_EQ(M.Cell(8), 229376);
        CHECK_EQ(M.Top(), 0);
    }
    // SubV / MulV / MinV / MaxV on two element vectors, stored the same way.
    struct VCase {
        uint8_t Opcode;
        uint32_t A0, A1, B0, B1, R0, R1;
    } Cases[] = {
        {ScrOpSubV, 655360, 393216, 65536, 65536, 589824, 327680},   // 10-1, 6-1
        {ScrOpMulV, 131072, 196608, 131072, 65536, 262144, 196608},  // 2*2, 3*1
        {ScrOpMinV, 65536, 524288, 196608, 131072, 65536, 131072},
        {ScrOpMaxV, 65536, 524288, 196608, 131072, 196608, 524288},
    };
    for (const VCase &C : Cases) {
        Prog P(6, 4);
        P.push(0).push(1).push(2).push(3).op(C.Opcode, 2);
        P.store(5).store(4).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, C.A0}, {1, C.A1}, {2, C.B0}, {3, C.B1}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(4), C.R0);
        CHECK_EQ(M.Cell(5), C.R1);
    }
    // DivV 2: 8 / 2 and 9 / 3
    {
        Prog P(6, 4);
        P.push(0).push(1).push(2).push(3).op(ScrOpDivV, 2).store(5).store(4).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 524288}, {1, 589824}, {2, 131072}, {3, 196608}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(4), 262144);
        CHECK_EQ(M.Cell(5), 196608);
    }
    // DivV with a zero element faults OPERAND.
    {
        Prog P(6, 4);
        P.push(0).push(1).push(2).push(3).op(ScrOpDivV, 2).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 524288}, {1, 589824}, {2, 131072}, {3, 0}});
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_OPERAND);
        CHECK_EQ(M.FaultIp(), 4);
    }
    // A vector wider than the stack can hold faults STACK rather than reading past it: StackDepth
    // 4 with an AddV 3 needs 2n = 6.
    {
        Prog P(8, 4);
        P.op(ScrOpAddV, 3).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_STACK);
    }
}

//---- 4. Conversions ---------------------------------------------------------
static void TestConversions() {
    // IntToNumber: 5 -> 5.0; IntToNumber out of the Q16.16 range faults TYPE
    {
        Prog P(4, 1);
        P.push(0).op(ScrOpIntToNumber).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 5}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 327680);
    }
    {
        Prog P(4, 1);
        P.push(0).op(ScrOpIntToNumber).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 40000}});
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_TYPE);
    }
    // NumberToInt rounds toward zero: -1.5 -> -1
    {
        Prog P(4, 1);
        P.push(0).op(ScrOpNumberToInt).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, (uint32_t)(-(int32_t)98304)}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), (uint32_t)(-1));
    }
    // ToBool
    {
        Prog P(4, 1);
        P.push(0).op(ScrOpToBool).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 12345}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 1);
    }
    // ByteGet: byte 1 of 0x11223344 is 0x33 (byte 0 is the lowest); byte 4 faults OPERAND.
    {
        Prog P(4, 2);
        P.push(0).imm(1).op(ScrOpByteGet).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 0x11223344u}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 0x33);
    }
    {
        Prog P(4, 2);
        P.push(0).imm(4).op(ScrOpByteGet).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 0x11223344u}});
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_OPERAND);
        CHECK_EQ(M.FaultIp(), 2);
    }
    // BytePut: cell, index, byte -> the edited cell
    {
        Prog P(4, 3);
        P.push(0).imm(1).imm(0xAA).op(ScrOpBytePut).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 0x11223344u}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 0x1122AA44u);
    }
}

//---- 5. Stack manipulation -------------------------------------------------
static void TestStackOps() {
    // PushImm sign-extends the parameter word.
    {
        Prog P(4, 1);
        P.imm(-1).store(0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 0xFFFFFFFFu);
    }
    // PushConst reads a data word; the loader refused an offset past DataCount, so corrupt the
    // loaded copy to reach the interpreter's own guard.
    {
        Prog P(4, 1);
        P.op(ScrOpPushConst, 0).store(0).halt();
        P.I.Data = {0xDEADBEEFu};
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 0xDEADBEEFu);

        Prog Q(4, 1);
        Q.op(ScrOpPushConst, 0).store(0).halt();
        Q.I.Data = {0xDEADBEEFu};
        Machine M2;
        CHECK(M2.Load(Q.I));
        CHECK(M2.Tick(0) == ScrStop::Halted); // control: the good offset works
        CHECK(M2.Dispatch(0) == ScrStop::Skipped); // Finished: nothing dispatched
    }
    // Copy 2 from cells 0,1 into 2,3 (source pushed first, destination on top).
    {
        Prog P(6, 2);
        P.imm(0).imm(2).op(ScrOpCopy, 2).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 111}, {1, 222}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(2), 111);
        CHECK_EQ(M.Cell(3), 222);
    }
    // CopyFromConst: 2 data words into cells 1,2.
    {
        Prog P(6, 2);
        P.imm(0).imm(1).op(ScrOpCopyFromConst, 2).halt(); // offset 0 deeper, destination 1 on top
        P.I.Data = {0xAAAA5555u, 0x12345678u};
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 0xAAAA5555u);
        CHECK_EQ(M.Cell(2), 0x12345678u);
    }
    // PushN 3 from cell 2, then PullN 3 back into cells 6..8.
    {
        Prog P(12, 6);
        P.imm(2).op(ScrOpPushN, 3).store(0).store(1).store(2).halt(); // stores the three pushed cells
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{2, 11}, {3, 22}, {4, 33}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 33); // top of stack is the last cell pushed
        CHECK_EQ(M.Cell(1), 22);
        CHECK_EQ(M.Cell(2), 11);
    }
    {
        Prog P(12, 6);
        P.imm(6).push(1).push(2).op(ScrOpPullN, 2).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 2}, {1, 77}, {2, 88}});
        // the index 6 deepest, then the two words above it; PullN 2 moves them into cells 6,7.
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(6), 77);
        CHECK_EQ(M.Cell(7), 88);
        CHECK_EQ(M.Top(), 0);
    }
    // Drop discards the top, and on an empty stack it faults STACK.
    {
        Prog P(4, 1);
        P.imm(5).op(ScrOpDrop).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Top(), 0);
    }
    {
        Prog P(4, 2);
        P.op(ScrOpDrop).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_STACK);
        CHECK_EQ(M.FaultIp(), 0);
    }
    // Push 9 with eight cells cannot come out of the loader; corrupt the copy and expect OPERAND.
    {
        Prog P(8, 2);
        P.push(0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.L->Words[1] = 9;
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_OPERAND);
    }
}

//---- 6. Flow ---------------------------------------------------------------
static void TestFlow() {
    // If, both directions: cell 0 non-zero falls through to the guarded region, zero jumps past.
    {
        Prog P(4, 2);
        P.push(0).op(ScrOpIf, 4).imm(42).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 1}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 42);
    }
    {
        Prog P(4, 2);
        P.push(0).op(ScrOpIf, 4).imm(42).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 0}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 0);
    }
    // While: the condition code at 0..2, the guarded body 3..5, the exit at 7.
    {
        Prog P(4, 2);
        P.push(0).imm(3).op(ScrOpLess).op(ScrOpWhile, 9);
        P.push(0).imm(1).op(ScrOpAdd, 2).store(0);
        P.op(ScrOpJump, 0);
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 3);
    }
    // Call with two arguments and one result; the callee adds them. The parameter is the callee's
    // instruction index: the function body sits behind the Halt, at instruction 5.
    {
        Prog P(6, 2);
        P.push(0).push(1).op(ScrOpCall, 5).store(2).halt();
        P.op(ScrOpAdd, 2).op(ScrOpReturn, 0);
        Machine M;
        CHECK(M.Load(P.I));
        M.SetCells({{0, 98304}, {1, 262144}}); // 1.5 + 4.0
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(2), 360448);
        CHECK_EQ(M.L->CallDepth, 0);
        CHECK_EQ(M.Top(), 0);
    }
    // CallLib executes the same way: the loader replaced the (slot, index) pair with the entry's
    // instruction index before the slot ever ran, so the opcode is one jump to its parameter and
    // the dispatcher needs no library table. The pair's resolution is the loader's to prove
    // (script_loader_test.cpp); here the word is patched the way the loader leaves it - the file
    // is loaded as a Call, then its opcode word becomes CallLib while the parameter stays.
    {
        Prog P(6, 2);
        P.push(0).push(1).op(ScrOpCall, 5).store(2).halt();
        P.op(ScrOpAdd, 2).op(ScrOpReturn, 0);
        Machine M;
        CHECK(M.Load(P.I));
        M.L->Words[4] = (uint16_t)((uint16_t)ScrOpCallLib << 8); // instruction 2's opcode word
        CHECK_EQ(ScrSlotOpcode(*M.L, 2), ScrOpCallLib);
        CHECK_EQ(ScrSlotParam(*M.L, 2), 5); // what the loader's resolution leaves behind
        M.SetCells({{0, 98304}, {1, 262144}});
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(2), 360448);
        CHECK_EQ(M.L->CallDepth, 0);
    }
    // A Call beyond the loaded body is BOUNDS at execution (the loader checks the file's targets).
    {
        Prog P(4, 2);
        P.op(ScrOpCall, 1).halt(); // a legal target when the file is loaded
        Machine M;
        CHECK(M.Load(P.I));
        M.L->Words[1] = 99; // instruction 0's parameter, past the loaded instruction count
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_BOUNDS);
        CHECK_EQ(M.FaultIp(), 0);
    }
    // Jump and Halt: the pointer lands on the Halt and the report names it.
    {
        Prog P(4, 1);
        P.op(ScrOpJump, 2).imm(7).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Finished);
        CHECK_EQ(M.L->Ip, 2);
    }
    // A Return on an empty call stack faults STACK.
    {
        Prog P(4, 2);
        P.op(ScrOpReturn, 0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_STACK);
        CHECK_EQ(M.FaultIp(), 0);
    }
    // A corrupted branch target is BOUNDS at execution (the loader checks the file's targets).
    {
        Prog P(4, 2);
        P.imm(0).op(ScrOpIf, 2).imm(7).op(ScrOpStore, 1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.L->Words[3] = 99; // instruction 1's parameter
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_BOUNDS);
        CHECK_EQ(M.FaultIp(), 1);
    }
}

//---- 7. The stack faults the card asks for ---------------------------------
static void TestStackFaults() {
    // A push beyond StackDepth: StackDepth 1, two pushes.
    {
        Prog P(8, 1);
        P.push(0).push(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_STACK);
        CHECK_EQ(M.FaultIp(), 1);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Error);
        CHECK_EQ(M.L->FaultDepth, 0);
        CHECK_EQ((int)M.S.Logs.size(), 1);
    }
    // Underflow: Pop of an empty stack (Store is the cheapest pop).
    {
        Prog P(4, 1);
        P.store(0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_STACK);
        CHECK_EQ(M.FaultIp(), 0);
    }
    // A ninth nested call: the body calls itself, so the ninth call finds the call stack full.
    {
        Prog P(4, 2);
        P.op(ScrOpCall, 0).op(ScrOpReturn, 0); // Call 0 targets itself
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_STACK);
        CHECK_EQ(M.FaultIp(), 0);
    }
    // The fault is logged once and the slot does not dispatch again.
    {
        Prog P(8, 1);
        P.push(0).push(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ((int)M.S.Logs.size(), 1);
        CHECK_EQ(M.S.Logs[0], SCR_ERR_STACK);
        CHECK(M.Tick(0) == ScrStop::Skipped);
        CHECK_EQ((int)M.S.Logs.size(), 1);
    }
}

//---- 8. The budget, and why Yield exists -----------------------------------
static void TestBudgetAndYield() {
    // A loop that never yields: the back edge returns to instruction 0 forever, so the dispatch
    // runs past 2,048 instructions and faults BUDGET.
    {
        Prog P(2, 1);
        P.op(ScrOpJump, 0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_BUDGET);
        CHECK_EQ(M.FaultIp(), 0);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Error);
        CHECK_EQ((int)M.S.Logs.size(), 1);
        CHECK_EQ(M.S.Logs[0], SCR_ERR_BUDGET);
        CHECK_EQ(M.L->Executed, SCR_INSTR_BUDGET); // exactly the budget, never one more
    }
    // The same loop bounded by a counter, still without a yield: it counts to the limit and
    // finishes inside one dispatch.
    {
        Prog P(4, 2);
        P.push(0).imm(3).op(ScrOpLess).op(ScrOpWhile, 9);
        P.push(0).imm(1).op(ScrOpAdd, 2).store(0);
        P.op(ScrOpJump, 0);
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 3);
    }
    // The same loop with a Yield at its back edge advances one iteration per dispatch. After
    // three dispatches it is still running with two iterations done; a fourth finishes it.
    {
        Prog P(4, 2);
        P.push(0).imm(3).op(ScrOpLess).op(ScrOpWhile, 10);
        P.push(0).imm(1).op(ScrOpAdd, 2).store(0);
        P.op(ScrOpYield);
        P.op(ScrOpJump, 0);
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Yielded);
        CHECK_EQ(M.Cell(0), 1);
        CHECK_EQ(M.L->Executed, 9); // header 0-3, body 4-7, Yield at 8: never a second iteration
        CHECK_EQ(M.State(), (uint8_t)ScrState::Running);
        CHECK(M.Tick(1) == ScrStop::Yielded);
        CHECK_EQ(M.Cell(0), 2);
        CHECK(M.Tick(2) == ScrStop::Yielded);
        CHECK_EQ(M.Cell(0), 3);
        CHECK(M.Tick(3) == ScrStop::Halted);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Finished);
    }
    // One dispatch of a yielding loop executes the header, the body and the Yield - never a
    // second iteration. The count is asserted through the side effect: cell 0 reads 1, not 3.
    {
        Prog P(4, 2);
        P.push(0).imm(9).op(ScrOpLess).op(ScrOpWhile, 10);
        P.push(0).imm(1).op(ScrOpAdd, 2).store(0);
        P.op(ScrOpYield);
        P.op(ScrOpJump, 0);
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Yielded);
        CHECK_EQ(M.Cell(0), 1);
    }
}

//---- 9. Parking: Delay, WaitUntil, GetTime --------------------------------
static void TestParking() {
    // Delay 250 parks the slot inside its dispatch and resumes at the next word when due.
    {
        Prog P(4, 1);
        P.op(ScrOpDelay, 250).imm(9).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Parked);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Waiting);
        CHECK_EQ(M.L->Ip, 1);
        CHECK_EQ(M.L->WakeMs, 250);
        CHECK(M.Tick(100) == ScrStop::Skipped); // "each pass costs one comparison"
        CHECK_EQ(M.State(), (uint8_t)ScrState::Waiting);
        CHECK(M.Tick(249) == ScrStop::Skipped);
        CHECK(M.Tick(250) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 0);
    }
    // A span of 0 parks until the next pass.
    {
        Prog P(4, 1);
        P.op(ScrOpDelay, 0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(7) == ScrStop::Parked);
        CHECK(M.Tick(7) == ScrStop::Halted);
    }
    // WaitUntil: a zero condition parks at the target, which is recomputed on every pass; the
    // first non-zero returns the slot to Running and it falls through.
    {
        Prog P(4, 2);
        P.push(0).op(ScrOpWaitUntil, 0).imm(5).store(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Parked);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Waiting);
        CHECK_EQ(M.L->Ip, 0);
        CHECK(M.Tick(1) == ScrStop::Parked);
        M.Set(0, 1);
        CHECK(M.Tick(2) == ScrStop::Halted);
        CHECK_EQ(M.Cell(1), 5);
    }
    // GetTime pushes the millisecond counter as a signed 32-bit integer.
    {
        Prog P(4, 1);
        P.op(ScrOpGetTime).store(0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(12345) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 12345);
    }
}

//---- 10. Block access ------------------------------------------------------
// A read or a write of a field is ONE access instruction over a link's cells, through the slot's
// address table. The address is resolved at load - and again for a dynamic link when the registry
// changes - so an access costs no lookup at all, and a value another writer changed is seen at once
// because the address IS the field's memory.
static void TestAccess() {
    Field In;
    In.Target = 0x00000101u;
    In.Value = {458752}; // 7.0
    Field Out;
    Out.Target = 0x00000102u;

    ScrLink ReadIn{};
    ReadIn.Block = 0;
    ReadIn.Field = 0x0101;
    ReadIn.Length = 4;
    ScrLink WriteOut{};
    WriteOut.Block = 0;
    WriteOut.Field = 0x0102;
    WriteOut.Length = 4;

    // One dispatch: read the input into cell 0, then write cell 0 to the output. The two
    // instructions are the whole of the block access - nothing is copied around the dispatch.
    Prog P(4, 2);
    P.op(ScrOpReadField, ScrAccessOperand(0, 1)).store(0);
    P.push(0).op(ScrOpWriteField, ScrAccessOperand(1, 1)).halt();
    P.I.Links = {ReadIn, WriteOut};

    Machine M;
    CHECK(M.Load(P.I, {In, Out}));
    // The addresses are the fields' own memory, resolved once, and the second link is the same
    // block's other field.
    CHECK(M.L->LinkAddr[0] == (uint8_t *)M.S.Fields[0].Value.data());
    CHECK(M.L->LinkAddr[1] == (uint8_t *)M.S.Fields[1].Value.data());
    CHECK(M.Tick(0) == ScrStop::Halted);
    CHECK_EQ(M.Cell(0), 458752);
    CHECK_EQ(M.S.Fields[1].Value[0], 458752);
    CHECK_EQ(M.Top(), 0);
    CHECK_EQ(M.Fault(), SCR_ERR_NONE);

    // A finished slot does not execute again, so nothing is read or written a second time.
    M.S.Fields[0].Value[0] = 131072;
    CHECK(M.Tick(1) == ScrStop::Skipped);
    CHECK_EQ(M.Cell(0), 458752);
    CHECK_EQ(M.S.Fields[1].Value[0], 458752);

    // A live read: the field's memory is the address, so a value another writer changed is read at
    // the next access with no refresh and no re-resolution (a value is not a structure).
    Prog R(4, 2);
    R.op(ScrOpReadField, ScrAccessOperand(0, 1)).store(0).op(ScrOpYield).op(ScrOpJump, 0).halt();
    R.I.Links = {ReadIn};
    Machine M3;
    CHECK(M3.Load(R.I, {In}));
    CHECK(M3.Tick(0) == ScrStop::Yielded);
    CHECK_EQ(M3.Cell(0), 458752);
    M3.S.Fields[0].Value[0] = 131072;
    CHECK(M3.Tick(1) == ScrStop::Yielded);
    CHECK_EQ(M3.Cell(0), 131072);
}

// A multi-cell field is one instruction over the link's cells: a 3-cell read pushes three values and
// a 3-cell write pops three, landing as ONE copy - the atomicity the card asks for.
static void TestAccessMultiCell() {
    Field V;
    V.Target = 0x00000103u;
    V.Type = (uint16_t)DataType::Vector;
    V.Size = 12;
    V.Value = {65536, 131072, 196608}; // 1.0 2.0 3.0
    ScrLink Vec{};
    Vec.Block = 0;
    Vec.Field = 0x0103;
    Vec.Length = 12;
    // An element link is the same field four bytes in, which is what an element write is.
    ScrLink Elem = Vec;
    Elem.Offset = 4;
    Elem.Length = 4;

    // Read the three cells, store them, then write them back through the same link.
    Prog P(8, 8);
    P.op(ScrOpReadField, ScrAccessOperand(0, 3)).store(0).store(1).store(2); // element 2 -> 0 ...
    P.push(2).push(1).push(0).op(ScrOpWriteField, ScrAccessOperand(0, 3)).halt();
    P.I.Links = {Vec};
    Machine M;
    CHECK(M.Load(P.I, {V}));
    CHECK(M.Tick(0) == ScrStop::Halted);
    CHECK_EQ(M.Cell(0), 196608); // element 2, the top of the three
    CHECK_EQ(M.Cell(1), 131072); // element 1
    CHECK_EQ(M.Cell(2), 65536);  // element 0, the deepest
    CHECK_EQ(M.S.Fields[0].Value[0], 65536);
    CHECK_EQ(M.S.Fields[0].Value[1], 131072);
    CHECK_EQ(M.S.Fields[0].Value[2], 196608);
    CHECK_EQ(M.Top(), 0);

    // The element link points four bytes into the field, and a one-cell write through it lands on
    // the middle element alone.
    ScrLink Elem2 = Elem;
    Prog Q(4, 2);
    Q.imm(999).op(ScrOpWriteField, ScrAccessOperand(0, 1)).halt();
    Q.I.Links = {Elem2};
    Machine M2;
    CHECK(M2.Load(Q.I, {V}));
    CHECK(M2.L->LinkAddr[0] == (uint8_t *)M2.S.Fields[0].Value.data() + 4);
    CHECK(M2.Tick(0) == ScrStop::Halted);
    CHECK_EQ(M2.S.Fields[0].Value[0], 65536);
    CHECK_EQ(M2.S.Fields[0].Value[1], 999);
    CHECK_EQ(M2.S.Fields[0].Value[2], 196608);

    // A count past the link's cells is refused at load; a count past the stack at run time faults.
    Prog Deep(8, 6);
    Deep.push(0).push(1).push(2).push(3).push(4).op(ScrOpReadField, ScrAccessOperand(0, 3)).halt();
    Deep.I.Links = {Vec};
    Machine M3;
    CHECK(M3.Load(Deep.I, {V}));
    CHECK(M3.Tick(0) == ScrStop::Faulted);
    CHECK_EQ(M3.Fault(), SCR_ERR_STACK);
}

//---- 10b. A link that loses its field --------------------------------------
// The three cases the card asks for, plus the rule that an arrangement which differs in UNRELATED
// blocks changes nothing. A link is re-resolved only when the registry changes and only if it is
// dynamic; a link with no address faults at its next access and names the block and field.
static void TestAccessFault() {
    Field A;
    A.Target = 0x00000101u;
    A.Value = {458752};

    ScrLink Link{};
    Link.Block = 0;
    Link.Field = 0x0101;
    Link.Length = 4;

    Prog P(4, 2);
    P.op(ScrOpReadField, ScrAccessOperand(0, 1)).store(0).halt();
    P.I.Links = {Link};

    // 1. The block is removed after the load: the registry change re-resolves the link to nothing,
    // and the next access faults, naming the block and field.
    {
        Machine M;
        M.S.Dynamic = {0}; // block 0 is a dynamic one
        CHECK(M.Load(P.I, {A}));
        CHECK(M.L->LinkAddr[0] != nullptr);
        M.S.Fields.clear();
        M.RegistryChanged();
        CHECK(M.L->LinkAddr[0] == nullptr); // no address: the script is still loaded
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Error);
        CHECK_EQ(M.Fault(), SCR_ERR_ACCESS);
        CHECK_EQ(M.FaultIp(), 0);
        CHECK_EQ(M.L->FaultLink, 0);
        CHECK_EQ(M.L->FaultBlock, 0);
        CHECK_EQ(M.L->FaultField, 0x0101);
        CHECK_EQ(M.L->FaultReason, SCR_ACCESS_UNRESOLVED);
        CHECK_EQ((int)M.S.Logs.size(), 1);
        CHECK_EQ(M.S.Logs[0], SCR_ERR_ACCESS);
        CHECK_EQ(M.Top(), 0); // a faulted access leaves the stack as it was
    }

    // 2. The block is there and its field list shrank: the field index is gone, and the fault names
    // that field.
    {
        Field Other = A;
        Other.Target = 0x00000102u;
        Machine M;
        M.S.Dynamic = {0};
        CHECK(M.Load(P.I, {A}));
        M.S.Fields = {Other}; // 0x101 is gone, 0x102 remains
        M.RegistryChanged();
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_ACCESS);
        CHECK_EQ(M.L->FaultField, 0x0101);
        CHECK_EQ(M.L->FaultReason, SCR_ACCESS_UNRESOLVED);
    }

    // 3. The field is there and got shorter than the link: the same named fault.
    {
        Field Short = A;
        Short.Size = 2; // the link covers four bytes
        Machine M;
        M.S.Dynamic = {0};
        CHECK(M.Load(P.I, {A}));
        M.S.Fields = {Short};
        M.RegistryChanged();
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_ACCESS);
        CHECK_EQ(M.L->FaultBlock, 0);
        CHECK_EQ(M.L->FaultField, 0x0101);
    }

    // 4. An arrangement that differs in UNRELATED blocks loads and runs untouched: the guard is the
    // link's own block, field, offset and length, and nothing else about the setup matters.
    {
        Field Unrelated;
        Unrelated.Target = 0x00020101u; // a block this script never names
        Unrelated.Type = (uint16_t)DataType::Text;
        Unrelated.Size = 16;
        Machine M;
        M.S.Dynamic = {0x201}; // and the unrelated block is the dynamic one
        CHECK(M.Load(P.I, {A, Unrelated}));
        Unrelated.Type = (uint16_t)DataType::Index;
        Unrelated.Size = 1;
        M.S.Fields = {Unrelated};
        M.S.Fields.push_back(A); // the script's own field is exactly as the file expects
        M.RegistryChanged();
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Fault(), SCR_ERR_NONE);
        CHECK_EQ(M.Cell(0), 458752);
    }

    // 5. A STATIC link is never re-resolved: a registry change does not touch its address, so a
    // static block's link cannot be lost by one.
    {
        Machine M;
        CHECK(M.Load(P.I, {A})); // block 0 is static here
        const uint8_t *Addr = M.L->LinkAddr[0];
        M.RegistryChanged();
        CHECK(M.L->LinkAddr[0] == Addr);
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 458752);
    }

    // 6. A field that became READ-ONLY after the load: the write is refused at run time too, because
    // a hand-built file must not overwrite what the register path would refuse. The load refuses
    // such a link (code 12), so this is the one reachable form - the flag changed under a loaded
    // slot - and it is a named access fault, not a write.
    {
        Prog W(4, 2);
        W.imm(5).op(ScrOpWriteField, ScrAccessOperand(0, 1)).halt();
        W.I.Links = {Link};
        Machine M;
        M.S.Dynamic = {0};
        CHECK(M.Load(W.I, {A}));
        CHECK(M.L->LinkFlags[0] & SCR_LINK_WRITABLE);
        M.S.Fields[0].Writable = false;
        M.RegistryChanged();
        CHECK((M.L->LinkFlags[0] & SCR_LINK_WRITABLE) == 0);
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Error);
        CHECK_EQ(M.Fault(), SCR_ERR_ACCESS);
        CHECK_EQ(M.L->FaultLink, 0);
        CHECK_EQ(M.L->FaultReason, SCR_ACCESS_READ_ONLY);
        CHECK_EQ(M.L->FaultBlock, 0);
        CHECK_EQ(M.L->FaultField, 0x0101);
        CHECK_EQ(M.S.Fields[0].Value[0], 458752); // the field was not written
    }

    // Start clears the access fault's names with the rest of the record.
    {
        Machine M;
        M.S.Dynamic = {0};
        CHECK(M.Load(P.I, {A}));
        M.S.Fields.clear();
        M.RegistryChanged();
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK(M.L->FaultField != 0);
        ScrSlotStart(*M.L);
        CHECK_EQ(M.L->FaultLink, 0);
        CHECK_EQ(M.L->FaultReason, 0);
        CHECK_EQ(M.L->FaultBlock, 0);
        CHECK_EQ(M.L->FaultField, 0);
    }
}

//---- 11. Field instructions ------------------------------------------------
static void TestFieldInstructions() {
    Field A;
    A.Target = 0x00000101u;
    A.Value = {131072}; // 2.0
    Field B;
    B.Target = 0x00000102u;
    B.Status = SCR_ERR_REGISTER; // the field that refuses

    ScrLink LA{};
    LA.Block = 0;
    LA.Field = 0x0101; // field A
    LA.Length = 4;

    // ReadField: one cell, pushed with no status - an address either resolves or faults.
    {
        Prog P(6, 2);
        P.op(ScrOpReadField, ScrAccessOperand(0, 1)).store(0).halt();
        P.I.Links = {LA};
        Machine M;
        CHECK(M.Load(P.I, {A}));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), 131072);
        CHECK_EQ(M.Top(), 0);
    }
    // WriteField: pops the value and stores it at the link's address - one copy, no status.
    {
        Prog P(6, 2);
        P.imm(77).op(ScrOpWriteField, ScrAccessOperand(0, 1)).halt();
        P.I.Links = {LA};
        Machine M;
        CHECK(M.Load(P.I, {A}));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.S.Fields[0].Value[0], 77);
        CHECK_EQ(M.Top(), 0);
    }
    // ReadFieldForeign: the device address is the deepest of the count + 1 words it pops.
    {
        Prog P(6, 3);
        P.imm(2).imm(0).op(ScrOpReadFieldForeign, 0).store(1).store(2).halt();
        P.I.Data = {A.Target};
        Machine M;
        CHECK(M.Load(P.I, {A}));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.S.ReadDevice, 2);
        CHECK_EQ(M.Cell(1), 0);
        CHECK_EQ(M.Cell(2), 131072);
        CHECK_EQ(M.Top(), 0);
    }
    // WriteFieldForeign: address deepest, then the value.
    {
        Prog P(6, 3);
        P.imm(3).imm(55).op(ScrOpWriteFieldForeign, 0).store(1).halt();
        P.I.Data = {A.Target};
        Machine M;
        CHECK(M.Load(P.I, {A}));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.S.LastWriteDevice, 3);
        CHECK_EQ(M.S.Fields[0].Value[0], 55);
        CHECK_EQ(M.Cell(1), 0);
    }
}

//---- 12. Service: Log, Error, ReportInfo, the script verbs -----------------
static void TestService() {
    // Log writes the popped code.
    {
        Prog P(4, 1);
        P.imm(4242).op(ScrOpLog).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ((int)M.S.Logs.size(), 1);
        CHECK_EQ(M.S.Logs[0], 4242);
        CHECK_EQ(M.Top(), 0);
    }
    // Error: the parameter is the fault code, the entry is logged, the slot stops at it.
    {
        Prog P(4, 1);
        P.op(ScrOpError, 0x0207).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.State(), (uint8_t)ScrState::Error);
        CHECK_EQ(M.Fault(), 0x07); // the record's code is a uint8
        CHECK_EQ(M.FaultIp(), 0);
        CHECK_EQ((int)M.S.Logs.size(), 1);
        CHECK_EQ(M.S.Logs[0], 0x07);
    }
    // ReportInfo logs the state and carries on.
    {
        Prog P(4, 1);
        P.op(ScrOpReportInfo).imm(1).store(0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ(M.S.Infos, 1);
        CHECK_EQ(M.Cell(0), 1);
    }
    // LoadScript: the file id is deeper, the slot on top, and the verb's answer is the status.
    {
        Prog P(4, 2);
        P.imm(16).imm(3).op(ScrOpLoadScript).store(0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Halted);
        CHECK_EQ((int)M.S.VerbCalls, 1);
        CHECK_EQ(M.S.LastVerb, (uint32_t)ScrVerbLoad);
        CHECK_EQ(M.S.LastVerbA, 16); // the file id
        CHECK_EQ(M.S.LastVerbB, 3);  // the slot
        CHECK_EQ(M.Cell(0), 0);
    }
    // UnloadScript / Start / Stop / Pause / Resume each pop the slot and push the result.
    {
        const uint8_t Ops[] = {ScrOpUnloadScript, ScrOpStart, ScrOpStop, ScrOpPause, ScrOpResume};
        const uint8_t Verbs[] = {ScrVerbUnload, ScrVerbStart, ScrVerbStop, ScrVerbPause, ScrVerbResume};
        for (size_t i = 0; i < sizeof(Ops) / sizeof(Ops[0]); ++i) {
            Prog P(4, 1);
            P.imm(2).op(Ops[i]).store(0).halt();
            Machine M;
            CHECK(M.Load(P.I));
            M.S.VerbStatus = 5;
            CHECK(M.Tick(0) == ScrStop::Halted);
            CHECK_EQ(M.S.LastVerb, (uint32_t)Verbs[i]);
            CHECK_EQ(M.S.LastVerbA, 2);
            CHECK_EQ(M.Cell(0), 5);
        }
    }
    // A missing verb hook is a status, never a fault.
    {
        Prog P(4, 1);
        P.imm(1).op(ScrOpStart).store(0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        ScrWorld W = M.World();
        W.Verb = nullptr;
        CHECK(ScrTick(*M.L, 0, W) == ScrStop::Halted);
        CHECK_EQ(M.Cell(0), SCR_ERR_REGISTER);
    }
}

//---- 13. UNKNOWN_OP and NOT_IMPL ------------------------------------------
static void TestUnknownAndNotImpl() {
    // A word the loader would have refused, executed anyway: a retired opcode (Math 0x02).
    {
        Prog P(4, 1);
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.L->Words[0] = 0x0200; // retired Subtract; loader accepted the file as it was stored
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_UNKNOWN_OP);
        CHECK_EQ(M.FaultIp(), 0);
    }
    // An opcode word with a nonzero low byte is not an opcode word at all.
    {
        Prog P(4, 1);
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.L->Words[0] = 0x46FF;
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_UNKNOWN_OP);
    }
#ifdef SCR_INTERP_OMIT_NOP
    // This build compiles the Nop case out on purpose: a Nop the loader accepted then reaches the
    // dispatcher's default branch, which must answer NOT_IMPL rather than execute as something else.
    {
        Prog P(4, 1);
        P.op(ScrOpNop).halt();
        Machine M;
        CHECK(M.Load(P.I));
        CHECK(M.Tick(0) == ScrStop::Faulted);
        CHECK_EQ(M.Fault(), SCR_ERR_NOT_IMPL);
        CHECK_EQ(M.FaultIp(), 0);
    }
#endif
}

//---- 14. Start clears the fault -------------------------------------------
static void TestStartClears() {
    Prog P(4, 1);
    P.op(ScrOpError, 5).halt();
    Machine M;
    CHECK(M.Load(P.I));
    CHECK(M.Tick(0) == ScrStop::Faulted);
    CHECK_EQ(M.State(), (uint8_t)ScrState::Error);
    ScrSlotStart(*M.L);
    CHECK_EQ(M.State(), (uint8_t)ScrState::Running);
    CHECK_EQ(M.Fault(), SCR_ERR_NONE);
    CHECK_EQ(M.FaultIp(), SCR_NO_INSTRUCTION);
    CHECK_EQ(M.L->Ip, 0);
    CHECK(M.Tick(1) == ScrStop::Faulted); // the same program fails the same way again
}

//---- 15. The lines the handoff quotes -------------------------------------
static const char *StateName(uint8_t State) {
    switch (State) {
        case (uint8_t)ScrState::Stopped: return "Stopped";
        case (uint8_t)ScrState::Running: return "Running";
        case (uint8_t)ScrState::Paused: return "Paused";
        case (uint8_t)ScrState::Waiting: return "Waiting";
        case (uint8_t)ScrState::Finished: return "Finished";
        case (uint8_t)ScrState::Error: return "Error";
        case (uint8_t)ScrState::ReservedNotReady: return "ReservedNotReady";
        case (uint8_t)ScrState::LoadFailed: return "LoadFailed";
        default: return "?";
    }
}
// Re-runs the four cases the card asks to see quoted and prints the real numbers, so the log of a
// run carries the evidence rather than a claim about it.
static void PrintFaultTrace() {
    {
        Prog P(8, 1); // StackDepth 1, two pushes
        P.push(0).push(1).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.Tick(0);
        std::printf("  stack overflow : StackDepth 1, second push -> fault %u at instruction %u, state %s\n",
                    M.Fault(), M.FaultIp(), StateName(M.State()));
    }
    {
        Prog P(4, 1);
        P.store(0).halt(); // a pop of an empty stack
        Machine M;
        CHECK(M.Load(P.I));
        M.Tick(0);
        std::printf("  stack underflow: Store on an empty stack      -> fault %u at instruction %u\n",
                    M.Fault(), M.FaultIp());
    }
    {
        Prog P(4, 2); // a body that calls itself
        P.op(ScrOpCall, 0).op(ScrOpReturn, 0); // Call 0 targets itself
        Machine M;
        CHECK(M.Load(P.I));
        M.Tick(0);
        std::printf("  ninth call     : Call 0 self-recursive       -> fault %u at instruction %u, call depth %u\n",
                    M.Fault(), M.FaultIp(), M.L->FaultDepth);
    }
    {
        Prog P(2, 1); // Jump 0 forever
        P.op(ScrOpJump, 0).halt();
        Machine M;
        CHECK(M.Load(P.I));
        M.Tick(0);
        std::printf("  budget         : Jump 0 loop without Yield  -> fault %u after %u instructions\n",
                    M.Fault(), M.L->Executed);
    }
    {
        Prog P(4, 2); // the same loop bounded, with a Yield at the back edge
        P.push(0).imm(3).op(ScrOpLess).op(ScrOpWhile, 10);
        P.push(0).imm(1).op(ScrOpAdd, 2).store(0);
        P.op(ScrOpYield);
        P.op(ScrOpJump, 0);
        P.halt();
        Machine M;
        CHECK(M.Load(P.I));
        std::printf("  yield          : same loop with Yield       ->");
        for (int Tick = 0; Tick < 4; ++Tick) {
            M.Tick((uint32_t)Tick);
            std::printf(" dispatch %d: cell0=%u, %u instructions, %s;", Tick + 1, M.Cell(0),
                        (unsigned)M.L->Executed, StateName(M.State()));
        }
        std::printf("\n");
    }
}

int main() {
#ifndef SCR_INTERP_OMIT_NOP
    std::printf("### script interpreter: opcode coverage, every instruction, faults, budget, yield\n");
#else
    std::printf("### script interpreter (NOT_IMPL build): a Nop the loader accepts must fault NOT_IMPL\n");
#endif
    TestOpcodeCoverage();
    TestNary();
    TestVector();
    TestConversions();
    TestStackOps();
    TestFlow();
    TestStackFaults();
    TestBudgetAndYield();
    TestParking();
    TestAccess();
    TestAccessMultiCell();
    TestAccessFault();
    TestFieldInstructions();
    TestService();
    TestStartClears();
    TestUnknownAndNotImpl();
    PrintFaultTrace();

    if (failures) {
        std::printf("FAILED %d of %d checks\n", failures, checks);
        return 1;
    }
    std::printf("PASS: %d checks\n", checks);
    return 0;
}
