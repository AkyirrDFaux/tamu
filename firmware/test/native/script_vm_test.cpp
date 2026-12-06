// Host harness for the script VM: real SCR_XXX files, real Load(), real Tick()/Run().
//
// What it is for: the registry (a LoadedScript per slot, allocated at load instead of a 42 KB
// .bss array) and the one-iteration-per-pass gate (one bit per line instead of a 4-byte stamp
// per line) are representation-only changes, so the VM must produce byte-identical output for
// the same programs and the same input sequence. This harness records that output, which makes
// the before/after comparison a diff rather than an argument: build it against the pre-change
// tree and against the change and compare the printed trace.
//
// The eight programs are shaped like the ones the rig runs: fall-through lines, While loops
// (nested included), an If that skips lines, Delay, Wait until, a backward Jump and a
// Call/Return. Storage is an 8 KB in-memory flash with the DAS geometry (256-byte pages), so no
// device is needed and nothing here touches the rig.

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <chrono>
#include <vector>

#include "check.h"

#include "Blocks/DeviceInfo.h"
#include "Core/Functions/Packet.h"

// ---- Stubs the device layer would provide -----------------------------------
//
// Script.h includes Packet.h, Log.h, Memory.h and Storage.h, so a host build needs the globals
// those headers name at file scope. Every one of these is a dispatch or link stub: none of the
// VM's own code is modified.

DeviceStatusStruct DeviceStatus = {};
PacketFrame TxFrame = {};

uint32_t TimeFromBoot() { return 0; }
uint32_t Now() { return 0; }
void DispatchPacket(const PacketFrame &) {}
bool SendAndVerifyPacket(const PacketFrame &) { return true; }

const SerialNumber &GetSerialNumber() {
    static SerialNumber Sn = {};
    return Sn;
}

struct DeviceStatusInit { DeviceStatusInit() { DeviceStatus.ShortAddress = MakeId(1, 2); } } gDeviceStatusInit;

#include "Core/Services/Script.h"

// The storage backend: STORAGE_FLASH_SIZE bytes of RAM standing in for the flash region.
static uint8_t gFlash[STORAGE_FLASH_SIZE];

uint32_t StorageFlashDevice::Read(uint32_t Offset, void *Data, uint32_t Size) {
    if (Offset >= sizeof(gFlash)) return 0;
    if (Size > sizeof(gFlash) - Offset) Size = (uint32_t)(sizeof(gFlash) - Offset);
    memcpy(Data, gFlash + Offset, Size);
    return Size;
}
bool StorageFlashDevice::Write(uint32_t Offset, const void *Data, uint32_t Size) {
    if (Offset + Size > sizeof(gFlash)) return false;
    memcpy(gFlash + Offset, Data, Size);
    return true;
}
bool StorageFlashDevice::Erase(uint32_t Offset, uint32_t Size) {
    if (Offset + Size > sizeof(gFlash)) return false;
    memset(gFlash + Offset, 0xFF, Size);
    return true;
}
bool StorageFlashDevice::Init() { memset(gFlash, 0xFF, sizeof(gFlash)); return true; }
bool StorageFlashDevice::Format() { memset(gFlash, 0xFF, sizeof(gFlash)); return true; }

// The register paths a Service instruction reaches. No program here uses them; they exist so the
// service links exactly as it does on the device.
bool RegisterResolveByBlockInfo(uint32_t, FieldResult &) { return false; }
bool RegisterGetByBlockInfo(uint32_t, ValueInfo &, uint8_t *, uint8_t &) { return false; }
bool RegisterSetByBlockInfo(uint32_t, const ValueInfo &, const uint8_t *, uint16_t) { return false; }

void DeviceLog(const char *, const char *, ...) {}

// ---- A minimal assembler (4-byte symbols; the app's own instruction encoding) ----
//
// Symbol = type | subtype | uint16 value. A line is [dest symbols][instruction][operands][endline],
// which is the shape ScriptProgram.h's BuildProgram walks.
struct Asm
{
    std::vector<uint8_t> S;

    void Sym(uint8_t Type, uint8_t Sub, uint16_t Val) {
        S.push_back(Type); S.push_back(Sub);
        S.push_back((uint8_t)(Val & 0xFF)); S.push_back((uint8_t)(Val >> 8));
    }
    void End() { Sym(SCRIPT_SYM_ENDLINE, 0, 0); }
    void Instr(uint8_t Cat, uint8_t Op) { Sym(SCRIPT_SYM_INSTRUCTION, Cat, Op); }
    void Var(uint8_t i) { Sym(SCRIPT_SYM_VARIABLE, 0, i); }
    void Out(uint8_t i) { Sym(SCRIPT_SYM_OUTPUT, 0, i); }
    void In(uint8_t i) { Sym(SCRIPT_SYM_INPUT, 0, i); }
    void Lit(int16_t Q88) { Sym(SCRIPT_SYM_PREDEFINE, SCRIPT_PRE_NUMBER, (uint16_t)Q88); }
    void MathOp(uint8_t Op) { Sym(SCRIPT_SYM_PREDEFINE, SCRIPT_PRE_MATHOP, Op); }
    void Line(uint16_t Target) { Sym(SCRIPT_SYM_PREDEFINE, SCRIPT_PRE_INDEX, Target); }

    // One whole line: the destination, the instruction, then its operand stream.
    void SetVarAdd(uint8_t Dest, int16_t Q88) {
        Var(Dest); Instr(SCRIPT_CAT_MATH, SCRIPT_OP_MATH_SET);
        Var(Dest); MathOp(SCRIPT_MATHOP_ADD); Lit(Q88); End();
    }
    void SetVarConst(uint8_t Dest, int16_t Q88) {
        Var(Dest); Instr(SCRIPT_CAT_MATH, SCRIPT_OP_MATH_SET); Lit(Q88); End();
    }
    void SetOutConst(uint8_t Dest, int16_t Q88) {
        Out(Dest); Instr(SCRIPT_CAT_MATH, SCRIPT_OP_MATH_SET); Lit(Q88); End();
    }
    void SetOutCopyVar(uint8_t Dest, uint8_t Src) {
        Out(Dest); Instr(SCRIPT_CAT_MATH, SCRIPT_OP_MATH_SET); Var(Src); End();
    }
    void WhileLt(uint8_t VarIdx, int16_t Q88) {
        Instr(SCRIPT_CAT_FLOW, SCRIPT_OP_FLOW_WHILE);
        Var(VarIdx); MathOp(SCRIPT_MATHOP_LT); Lit(Q88); End();
    }
    void IfVar(uint8_t VarIdx) {
        Instr(SCRIPT_CAT_FLOW, SCRIPT_OP_FLOW_IF); Var(VarIdx); End();
    }
    void EndBlock() { Instr(SCRIPT_CAT_FLOW, SCRIPT_OP_FLOW_END); End(); }
    void JumpTo(uint16_t Target) { Instr(SCRIPT_CAT_FLOW, SCRIPT_OP_FLOW_JUMP); Line(Target); End(); }
    void CallTo(uint16_t Target) { Instr(SCRIPT_CAT_FLOW, SCRIPT_OP_FLOW_CALL); Line(Target); End(); }
    void Return() { Instr(SCRIPT_CAT_FLOW, SCRIPT_OP_FLOW_RETURN); End(); }
    void Delay(int16_t Ms) { Instr(SCRIPT_CAT_TIME, SCRIPT_OP_TIME_DELAY); Lit(Ms); End(); }
    void WaitUntilIn(uint8_t InIdx) { Instr(SCRIPT_CAT_TIME, SCRIPT_OP_TIME_WAIT); In(InIdx); End(); }
};

// The 24-byte header plus the meta and instruction blobs, exactly as Docs/Services/Script.md
// "File Blocks" lays them out. Constants, function reservations and UI info are empty here.
static std::vector<uint8_t> BuildFile(uint16_t Props, uint8_t InCount, uint8_t OutCount,
                                      uint8_t VarCount, const std::vector<ValueInfo> &Meta,
                                      const Asm &Program, const std::vector<uint8_t> &Defaults)
{
    const uint32_t ConstLen = 0;
    const uint32_t DefLen = (uint32_t)Defaults.size();
    const uint32_t InstrLen = (uint32_t)Program.S.size();
    const uint32_t UiLen = 0;
    std::vector<uint8_t> B;
    auto U8 = [&](uint8_t v) { B.push_back(v); };
    auto U16 = [&](uint16_t v) { B.push_back((uint8_t)(v & 0xFF)); B.push_back((uint8_t)(v >> 8)); };
    auto U32 = [&](uint32_t v) { U16((uint16_t)(v & 0xFFFF)); U16((uint16_t)(v >> 16)); };
    U16(Props);
    U8(InCount); U8(OutCount); U8(VarCount); U8(0 /*constants*/); U8(0 /*functions*/); U8(0 /*padding*/);
    U32(ConstLen); U32(DefLen); U32(InstrLen); U32(UiLen);
    for (const ValueInfo &V : Meta) { U16(V.Type); U8(V.Size); U8(V.Flags); }
    for (uint8_t b : Defaults) B.push_back(b);
    for (uint8_t b : Program.S) B.push_back(b);
    return B;
}

static void Store(const char Id[9], const std::vector<uint8_t> &File)
{
    char Name[8];
    memcpy(Name, Id, 8); // "SCR_00n " - eight characters, space padded
    if (!Storage.CreateFile(Name, (uint32_t)File.size())) printf("FAIL create %s\n", Id);
    if (!Storage.WriteToFile(Name, 0, (uint32_t)File.size(), (const char *)File.data()))
        printf("FAIL write %s\n", Id);
}

static ValueInfo Vi(DataType T, uint8_t Size) { ValueInfo V; V.Type = (uint16_t)T; V.Size = Size; V.Flags = 0; return V; }

// Load-on-boot (bit 0) plus the slot at bits 8-15, and run-on-load (bit 1) so the harness drives
// every program from the first tick exactly as a rig script configured to run at boot would.
static uint16_t Props(uint8_t Slot) {
    return (uint16_t)(SCRIPT_PROP_LOAD_ON_BOOT | SCRIPT_PROP_RUN_ON_LOAD | ((uint16_t)Slot << SCRIPT_PROP_SLOT_SHIFT));
}

// ---- The eight programs (slot n holds SCR_00(8+n)) --------------------------

static void BuildPrograms()
{
    Storage.Init();
    Storage.Format();

    // 0 (SCR_008): fall-through - four Set lines, every one of which must run on the first pass.
    {
        Asm A;
        A.SetOutConst(0, 1 << 8); A.SetOutConst(1, 2 << 8);
        A.SetOutConst(2, 3 << 8); A.SetOutConst(3, 4 << 8);
        std::vector<ValueInfo> Meta{ Vi(DataType::Number, 4), Vi(DataType::Number, 4),
                                     Vi(DataType::Number, 4), Vi(DataType::Number, 4) };
        Store("SCR_008 ", BuildFile(Props(0), 0, 4, 0, Meta, A, {}));
    }
    // 1 (SCR_009): While counter - one iteration per tick, four ticks, then the tail line.
    {
        Asm A;
        A.WhileLt(0, 4 << 8);                          // 0 While (n < 4)
        A.SetVarAdd(0, 1 << 8);                        // 1   n = n + 1
        A.EndBlock();                                  // 2 End
        A.SetOutCopyVar(0, 0);                         // 3 out0 = n
        std::vector<ValueInfo> Meta{ Vi(DataType::Index, 2), Vi(DataType::Index, 2) }; // out0, var0
        Store("SCR_009 ", BuildFile(Props(1), 0, 1, 1, Meta, A, {}));
    }
    // 2 (SCR_00A): nested While - the inner loop advances one iteration per tick.
    {
        Asm A;
        A.WhileLt(0, 2 << 8);                          // 0 While (a < 2)
        A.WhileLt(1, 3 << 8);                          // 1   While (b < 3)
        A.SetVarAdd(1, 1 << 8);                        // 2     b = b + 1
        A.EndBlock();                                  // 3   End
        A.SetVarAdd(0, 1 << 8);                        // 4   a = a + 1
        A.SetVarConst(1, 0);                           // 5   b = 0
        A.EndBlock();                                  // 6 End
        A.SetOutCopyVar(0, 0);                         // 7 out0 = a
        std::vector<ValueInfo> Meta{ Vi(DataType::Index, 2), Vi(DataType::Index, 2),
                                     Vi(DataType::Index, 2) }; // out0, var0 a, var1 b
        Store("SCR_00A ", BuildFile(Props(2), 0, 1, 2, Meta, A, {}));
    }
    // 3 (SCR_00B): Delay - the tail line runs once the delay has elapsed.
    {
        Asm A;
        A.Delay(5 << 8);                               // 0 Delay 5 ms
        A.SetOutConst(0, 1 << 8);                      // 1 out0 = 1
        std::vector<ValueInfo> Meta{ Vi(DataType::Number, 4) };
        Store("SCR_00B ", BuildFile(Props(3), 0, 1, 0, Meta, A, {}));
    }
    // 4 (SCR_00C): Wait until - held until the host writes the input, then the tail line runs.
    {
        Asm A;
        A.WaitUntilIn(0);                              // 0 Wait until in0
        A.SetOutConst(0, 7 << 8);                      // 1 out0 = 7
        std::vector<ValueInfo> Meta{ Vi(DataType::Bool, 1), Vi(DataType::Number, 4) }; // in0, out0
        std::vector<uint8_t> Def{ 0 };                 // in0 defaults to false
        Store("SCR_00C ", BuildFile(Props(4), 1, 1, 0, Meta, A, Def));
    }
    // 5 (SCR_00D): If that skips a line - the skipped line must not run, the line after End must.
    {
        Asm A;
        A.IfVar(0);                                    // 0 If (var0)  - false
        A.SetOutConst(0, 9 << 8);                      // 1   out0 = 9 (skipped)
        A.EndBlock();                                  // 2 End
        A.SetOutConst(1, 5 << 8);                      // 3 out1 = 5   (runs)
        std::vector<ValueInfo> Meta{ Vi(DataType::Number, 4), Vi(DataType::Number, 4),
                                     Vi(DataType::Index, 2) }; // out0, out1, var0
        Store("SCR_00D ", BuildFile(Props(5), 0, 2, 1, Meta, A, {}));
    }
    // 6 (SCR_00E): backward Jump - line 0 runs once per tick; the jump back must yield, not spin.
    {
        Asm A;
        A.SetOutConst(0, 1 << 8);                      // 0 out0 = 1
        A.JumpTo(0);                                   // 1 jump 0
        std::vector<ValueInfo> Meta{ Vi(DataType::Number, 4) };
        Store("SCR_00E ", BuildFile(Props(6), 0, 1, 0, Meta, A, {}));
    }
    // 7 (SCR_00F): Call/Return - the body runs, then the caller's next line runs.
    {
        Asm A;
        A.CallTo(2);                                   // 0 call 2
        A.SetOutCopyVar(0, 0);                         // 1 out0 = var0
        A.SetVarAdd(0, 5 << 8);                        // 2 var0 = var0 + 5
        A.Return();                                    // 3 return
        std::vector<ValueInfo> Meta{ Vi(DataType::Index, 2), Vi(DataType::Index, 2) }; // out0, var0
        Store("SCR_00F ", BuildFile(Props(7), 0, 1, 1, Meta, A, {}));
    }
}

// ---- The run ----------------------------------------------------------------

static const uint32_t kTicks = 12;

static uint32_t ReadValue(const uint8_t *Data, uint8_t Size) {
    uint32_t V = 0;
    memcpy(&V, Data, Size > 4 ? 4 : Size);
    return V;
}

// A loaded script's I/O is its own memory: the Scripts register range is retired, so nothing
// serves a `Script.<slot>` row over the Register any more and a test reads the row where the VM
// holds it - the script's IoSpace, at the offset its own prefix-sum table gives.
static uint32_t OutValue(LoadedScript *S, uint8_t k) {
    return k < S->OutCount ? ReadValue(S->IoSpace + S->OutputOffset(k), S->OutMeta[k].Size) : 0;
}

static void DumpTick(uint32_t Tick)
{
    printf("t=%02u", (unsigned)Tick);
    for (uint16_t Slot = 0; Slot < 8; Slot++) {
        LoadedScript *S = Script.Active(Slot);
        if (!S) { printf(" | s%u=none", (unsigned)Slot); continue; }
        printf(" | s%u=st%u/ic%u", (unsigned)Slot, (unsigned)S->State, (unsigned)S->Ic);
        for (uint8_t k = 0; k < S->OutCount; k++)
            printf(" o%u=%u", (unsigned)k, (unsigned)OutValue(S, k));
        for (uint8_t k = 0; k < S->VarCount; k++)
            printf(" v%u=%u", (unsigned)k,
                   (unsigned)ReadValue(S->VarSpace + S->VarOffset(k), S->VarMeta[k].Size));
    }
    printf("\n");
}

int main()
{
    BuildPrograms();

    const auto T0 = std::chrono::steady_clock::now();
    Script.BootLoad();
    const auto T1 = std::chrono::steady_clock::now();

    unsigned Loaded = 0;
    for (uint16_t Slot = 0; Slot < 8; Slot++) {
        LoadedScript *S = Script.Active(Slot);
        if (!S) { printf("FAIL slot %u did not load\n", (unsigned)Slot); failures++; continue; }
        Loaded++;
        // The per-line tables, in the shape both the before and the after tree allocate them
        // (Lines 4 + BlockMatch 2 + BlockKind 1); the loop gate's own cost is quoted in the
        // handoff, since how it is stored is the thing the change altered.
        const uint32_t Tables = (uint32_t)S->LineCount * (uint32_t)(sizeof(ScriptLineInfo) + sizeof(uint16_t) + 1u);
        printf("load s%u file=SCR_%03X lines=%u instr=%u B record=%u B tables=%u B\n",
               (unsigned)Slot, (unsigned)S->FileId, (unsigned)S->LineCount, (unsigned)S->InstrLen,
               (unsigned)sizeof(LoadedScript), (unsigned)Tables);
        if (S->State != (uint8_t)ScriptState::Running) {
            printf("FAIL s%u did not start (run-on-load)\n", (unsigned)Slot);
            failures++;
        }
    }
    CHECK_EQ(Loaded, 8);
    printf("loaded=%u of 8 in %.3f ms (host clock)\n", Loaded,
           std::chrono::duration<double, std::milli>(T1 - T0).count());

    // Snapshot per tick, then assert on the snapshots: the assertions are the gate, the printed
    // trace is what a before/after diff compares.
    struct Snap { uint8_t State; uint16_t Ic; uint32_t Out[4]; uint32_t Var[3]; };
    static Snap Snaps[kTicks][8];
    for (uint32_t Tick = 0; Tick < kTicks; Tick++) {
        // A fixed input sequence: the Wait-until program's input goes true at tick 3.
        if (Tick == 3) {
            LoadedScript *W = Script.Active(4);
            CHECK(W != nullptr && W->InCount > 0 && W->InMeta[0].Size >= 1);
            if (W && W->InCount > 0 && W->InMeta[0].Size >= 1)
                *(W->IoSpace + W->InputOffset(0)) = 1;
        }
        Script.Tick(Tick);
        for (uint16_t Slot = 0; Slot < 8; Slot++) {
            LoadedScript *S = Script.Active(Slot);
            if (!S) continue;
            Snap &P = Snaps[Tick][Slot];
            P.State = S->State;
            P.Ic = S->Ic;
            for (uint8_t k = 0; k < 4; k++) P.Out[k] = 0;
            for (uint8_t k = 0; k < 3; k++) P.Var[k] = 0;
            for (uint8_t k = 0; k < S->OutCount && k < 4; k++) P.Out[k] = OutValue(S, k);
            for (uint8_t k = 0; k < S->VarCount && k < 3; k++)
                P.Var[k] = ReadValue(S->VarSpace + S->VarOffset(k), S->VarMeta[k].Size);
        }
        DumpTick(Tick);
    }

    const uint8_t Finished = (uint8_t)ScriptState::Finished;
    const uint8_t Running = (uint8_t)ScriptState::Running;
    const uint32_t Q8 = 1u << 8;   // one Q8.8 unit, i.e. 1.0 as the program literals spell it
    const uint32_t Q16 = 1u << 16; // one whole unit in the Q16.16 Number a Number output holds

    // s0 (fall-through): every line ran on the FIRST pass - no line skipped - so the program is
    // Finished at tick 0 with all four outputs written.
    CHECK_EQ(Snaps[0][0].State, Finished);
    CHECK_EQ(Snaps[0][0].Out[0], 1 * Q16);
    CHECK_EQ(Snaps[0][0].Out[1], 2 * Q16);
    CHECK_EQ(Snaps[0][0].Out[2], 3 * Q16);
    CHECK_EQ(Snaps[0][0].Out[3], 4 * Q16);

    // s1 (While counter): exactly ONE iteration per tick - the gate yields after the End jumps
    // back - so the counter reads 1,2,3 after the first three ticks and the loop exits on the
    // fourth. A gate that let the loop iterate twice in a pass would read 4 after tick 0.
    CHECK_EQ(Snaps[0][1].Var[0], 1);
    CHECK_EQ(Snaps[1][1].Var[0], 2);
    CHECK_EQ(Snaps[2][1].Var[0], 3);
    CHECK_EQ(Snaps[3][1].Var[0], 4);
    // The While re-checks on the tick after the counter reaches 4, so the program finishes then.
    CHECK_EQ(Snaps[4][1].State, Finished);
    CHECK_EQ(Snaps[4][1].Out[0], 4);

    // s2 (nested While): the inner loop advances one iteration per tick too (b = 1,2,3), and the
    // outer loop needs three ticks of its own; a=2 at the end.
    CHECK_EQ(Snaps[0][2].Var[1], 1);
    CHECK_EQ(Snaps[1][2].Var[1], 2);
    CHECK_EQ(Snaps[2][2].Var[1], 3);
    CHECK_EQ(Snaps[7][2].State, Finished);
    CHECK_EQ(Snaps[7][2].Out[0], 2);

    // s3 (Delay): held in Waiting until the delay elapses; the tail line runs after it.
    CHECK_EQ(Snaps[0][3].Out[0], 0);
    CHECK_EQ(Snaps[5][3].Out[0], 0);
    CHECK_EQ(Snaps[6][3].Out[0], 1 * Q16);
    CHECK_EQ(Snaps[6][3].State, Finished);

    // s4 (Wait until): held until the host writes the input at tick 3, then the tail line runs.
    CHECK_EQ(Snaps[0][4].Out[0], 0);
    CHECK_EQ(Snaps[3][4].Out[0], 0);
    CHECK_EQ(Snaps[4][4].Out[0], 7 * Q16);
    CHECK_EQ(Snaps[4][4].State, Finished);

    // s5 (If that skips): the line between If and End must NOT run; the line after End must.
    CHECK_EQ(Snaps[0][5].Out[0], 0);
    CHECK_EQ(Snaps[0][5].Out[1], 5 * Q16);
    CHECK_EQ(Snaps[0][5].State, Finished);

    // s6 (backward Jump): line 0 runs once per tick and the jump back yields instead of spinning
    // the 512-step budget inside one tick.
    for (uint32_t Tick = 0; Tick < kTicks; Tick++) {
        CHECK_EQ(Snaps[Tick][6].Out[0], 1 * Q16);
        CHECK_EQ(Snaps[Tick][6].Ic, 0);
        CHECK_EQ(Snaps[Tick][6].State, Running);
    }

    // s7 (Call/Return): the body ran (var0 = 5) and the caller's next line ran (out0 = 5). The
    // program is still mid-call at tick 0 (it falls into the body's line again next pass) and
    // finishes on the tick after.
    CHECK_EQ(Snaps[0][7].Out[0], 5);
    CHECK_EQ(Snaps[1][7].State, Finished);
    (void)Q8;

    // No program may end in Error, and no slot may have lost its record.
    for (uint16_t Slot = 0; Slot < 8; Slot++) {
        LoadedScript *S = Script.Active(Slot);
        CHECK(S != nullptr);
        if (!S) continue;
        CHECK(S->State != (uint8_t)ScriptState::Error);
        CHECK_EQ(S->Slot, Slot);
    }

    std::printf("== script vm harness: %u programs, %u ticks, %d checks, %d failures ==\n",
                Loaded, (unsigned)kTicks, checks, failures);
    return failures == 0 ? 0 : 1;
}
