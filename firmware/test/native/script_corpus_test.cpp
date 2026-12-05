// The golden corpus (firmware/test/corpus/*.json), executed on the host.
//
// Each case is one hand-assembled SCR_XXX file plus the cells it starts from and what the run must
// leave behind. The runner loads the image through the real loader, dispatches it through the real
// interpreter (ScrTick), and compares the final cells, the final stack, the state, the fault and
// the log. A failure names the case and the differing cell, which is what makes a compiler bug in
// the app readable instead of a wall of hex.
//
// This is the harness the app's Dart test reads too: the schema below is the contract between them
// (firmware/test/corpus/README.md states it for the app lane).
//
//   {
//     "name":        "add_nary",                     // the case, and its file name
//     "description": "one line of prose",
//     "image":       ["0x0008", ...],                // the WHOLE file as u16 words, little endian
//     "libraries":   [{"id": "0x020", "image": [...]}],  // optional linked library files
//     "cells":       {"0": 65536},                   // initial cell contents, index -> u32
//     "stack_depth": 4,                              // the header's StackDepth, asserted against the image
//     "fields":      [{"target": 257, "type": 6, "size": 4, "writable": false,
//                      "value": [458752], "status": 0}],   // optional block fields ("target" is
//                                                          // the BlockInfo a link's block and
//                                                          // Field&Key make)
//     "ticks":       1,                              // dispatches to run (default 1)
//     "tick_ms":     0,                              // ms added to the clock per tick (default 0)
//     "expect": {
//       "state":    "Finished",                      // a ScrState name
//       "fault":    0,                               // SCR_ERR_*
//       "fault_ip": 2,                               // optional
//       "cells":    {"4": 655360},                   // the cells that must hold these values
//       "stack":    [],                              // optional: deepest first
//       "words":    {"1": 7},                        // optional: parameter word by instruction index
//       "log":      [3],                             // optional: log codes, in order
//       "fields":   {"257": [7]},                     // optional: a field's cells after the run
//       "refusal":  7, "item": 9                     // a loader-side case instead of a run
//     }
//   }
//
// A value may be a decimal JSON number or a hex string ("0x..."), in either direction.

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dirent.h>
#include <string>
#include <utility>
#include <vector>

#include "Core/Services/ScriptInterp.h"

static int case_checks = 0, case_failures = 0;

// ---- A very small JSON reader ----------------------------------------------
// The corpus is a schema the firmware lane owns, not arbitrary JSON: objects, arrays, strings,
// numbers, true/false/null. It is enough to read the cases and to keep the runner dependency-free.
struct JVal {
    enum Kind { KNull, KNum, KStr, KArr, KObj } K = KNull;
    double Num = 0;
    std::string Str;
    std::vector<JVal> Arr;
    std::vector<std::pair<std::string, JVal>> Obj;

    const JVal *Get(const char *Key) const {
        for (const auto &P : Obj)
            if (P.first == Key) return &P.second;
        return nullptr;
    }
    bool Has(const char *Key) const { return Get(Key) != nullptr; }
};

struct JParser {
    const std::string &S;
    size_t I = 0;
    bool Ok = true;

    explicit JParser(const std::string &Text) : S(Text) {}

    void Ws() {
        while (I < S.size() && (S[I] == ' ' || S[I] == '\t' || S[I] == '\n' || S[I] == '\r')) ++I;
    }
    bool Eat(char C) {
        Ws();
        if (I < S.size() && S[I] == C) {
            ++I;
            return true;
        }
        return false;
    }
    bool Parse(JVal &Out) {
        Ws();
        if (I >= S.size()) return Fail();
        const char C = S[I];
        if (C == '{') return ParseObj(Out);
        if (C == '[') return ParseArr(Out);
        if (C == '"') {
            Out.K = JVal::KStr;
            return ParseStr(Out.Str);
        }
        if (S.compare(I, 4, "true") == 0) {
            I += 4;
            Out.K = JVal::KNum;
            Out.Num = 1;
            return true;
        }
        if (S.compare(I, 5, "false") == 0) {
            I += 5;
            Out.K = JVal::KNum;
            Out.Num = 0;
            return true;
        }
        if (S.compare(I, 4, "null") == 0) {
            I += 4;
            Out.K = JVal::KNull;
            return true;
        }
        return ParseNum(Out);
    }
    bool Fail() {
        Ok = false;
        return false;
    }
    bool ParseNum(JVal &Out) {
        const size_t Start = I;
        if (I < S.size() && (S[I] == '-' || S[I] == '+')) ++I;
        while (I < S.size() && ((S[I] >= '0' && S[I] <= '9') || S[I] == '.' || S[I] == 'e' || S[I] == 'E' ||
                                (S[I] >= 'a' && S[I] <= 'f') || (S[I] >= 'A' && S[I] <= 'F') || S[I] == 'x'))
            ++I;
        if (I == Start) return Fail();
        Out.K = JVal::KNum;
        Out.Num = (double)strtod(S.c_str() + Start, nullptr);
        return true;
    }
    bool ParseStr(std::string &Out) {
        if (!Eat('"')) return Fail();
        while (I < S.size() && S[I] != '"') {
            if (S[I] == '\\' && I + 1 < S.size()) {
                ++I;
                switch (S[I]) {
                    case 'n': Out.push_back('\n'); break;
                    case 't': Out.push_back('\t'); break;
                    case '"': Out.push_back('"'); break;
                    case '\\': Out.push_back('\\'); break;
                    default: Out.push_back(S[I]); break;
                }
            } else {
                Out.push_back(S[I]);
            }
            ++I;
        }
        if (I >= S.size()) return Fail();
        ++I; // the closing quote
        return true;
    }
    bool ParseArr(JVal &Out) {
        Out.K = JVal::KArr;
        if (!Eat('[')) return Fail();
        if (Eat(']')) return true;
        for (;;) {
            JVal Item;
            if (!Parse(Item)) return false;
            Out.Arr.push_back(std::move(Item));
            if (Eat(']')) return true;
            if (!Eat(',')) return Fail();
        }
    }
    bool ParseObj(JVal &Out) {
        Out.K = JVal::KObj;
        if (!Eat('{')) return Fail();
        if (Eat('}')) return true;
        for (;;) {
            Ws();
            std::string Key;
            if (!ParseStr(Key)) return false;
            if (!Eat(':')) return Fail();
            JVal Item;
            if (!Parse(Item)) return false;
            Out.Obj.emplace_back(std::move(Key), std::move(Item));
            if (Eat('}')) return true;
            if (!Eat(',')) return Fail();
        }
    }
};

static uint32_t AsU32(const JVal &V) {
    if (V.K == JVal::KStr) return (uint32_t)strtoul(V.Str.c_str(), nullptr, 0);
    return (uint32_t)(int64_t)V.Num;
}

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

static bool StateFromName(const std::string &Name, uint8_t &Out) {
    for (int s = 0; s <= 7; ++s) {
        if (Name == StateName((uint8_t)s)) {
            Out = (uint8_t)s;
            return true;
        }
    }
    return false;
}

// ---- The world a case describes -------------------------------------------
struct CorpusField {
    uint32_t Target = 0; // the BlockInfo a link's (Block, Field) pair makes
    uint16_t Type = (uint16_t)DataType::Number;
    uint16_t Size = 4;
    bool Writable = true;
    std::vector<uint32_t> Value; // its cells; their memory is what a link resolves to
    uint8_t Status = 0;

    uint8_t *Bytes() {
        const size_t Span = ScrCellSpan(Size);
        if (Value.size() < Span) Value.resize(Span, 0);
        return (uint8_t *)Value.data();
    }
};

struct CorpusWorld {
    std::vector<CorpusField> Fields;
    std::vector<uint32_t> Logs;
};

static CorpusField *FieldAt(CorpusWorld &W, uint32_t Target) {
    for (CorpusField &F : W.Fields)
        if (F.Target == Target) return &F;
    return nullptr;
}

// A link resolves to the field's bytes: a script reads and writes the register's own memory, and a
// value another writer changed is what the next access sees.
static bool CorpusResolveLink(void *Ctx, uint16_t Block, uint16_t FieldKey, ValueInfo &Meta,
                              uint8_t *&Data, uint8_t &Why) {
    CorpusWorld &W = *(CorpusWorld *)Ctx;
    const uint32_t Target = ((uint32_t)Block << 16) | FieldKey;
    for (CorpusField &F : W.Fields) {
        if (F.Target != Target) continue;
        Meta.Type = F.Type;
        Meta.Size = F.Size;
        Meta.Flags = F.Writable ? 0 : ValueReadOnly;
        Data = F.Bytes();
        Why = SCR_BIND_OK;
        return true;
    }
    for (const CorpusField &F : W.Fields) {
        if ((F.Target >> 16) != Block) continue;
        Why = SCR_BIND_NO_FIELD;
        return false;
    }
    Why = SCR_BIND_NO_BLOCK;
    return false;
}
static bool CorpusFieldCount(void *Ctx, uint16_t, uint32_t Target, uint16_t &Cells) {
    CorpusField *F = FieldAt(*(CorpusWorld *)Ctx, Target);
    if (!F) return false;
    Cells = ScrCellSpan(F->Size);
    if (Cells == 0) Cells = 1;
    return true;
}
static uint8_t CorpusFieldRead(void *Ctx, uint16_t, uint32_t Target, uint32_t *Cells, uint16_t Count) {
    CorpusField *F = FieldAt(*(CorpusWorld *)Ctx, Target);
    if (!F) return SCR_ERR_REGISTER;
    if (F->Status != SCR_ERR_NONE) return F->Status;
    for (uint16_t i = 0; i < Count; ++i) Cells[i] = i < F->Value.size() ? F->Value[i] : 0;
    return SCR_ERR_NONE;
}
static uint8_t CorpusFieldWrite(void *Ctx, uint16_t, uint32_t Target, const uint32_t *Cells, uint16_t Count) {
    CorpusField *F = FieldAt(*(CorpusWorld *)Ctx, Target);
    if (!F || !F->Writable) return SCR_ERR_REGISTER;
    if (F->Status != SCR_ERR_NONE) return F->Status;
    F->Value.assign(Cells, Cells + Count);
    return SCR_ERR_NONE;
}
static void CorpusLog(void *Ctx, uint32_t Code) { ((CorpusWorld *)Ctx)->Logs.push_back(Code); }

// ---- The load's byte source ------------------------------------------------
// The script is always file 0x010, and a case may carry the library files it links as
// `"libraries": [{"id": "0x020", "image": [...]}]` - the script's own library table names them.
struct CorpusLib {
    uint16_t Id = 0;
    std::vector<uint8_t> File;
};

struct CorpusStore {
    std::vector<uint8_t> File;
    std::vector<CorpusLib> Libraries;
    CorpusWorld World;

    const std::vector<uint8_t> *Find(uint16_t Id) const {
        if (Id == 0x010) return &File;
        for (const CorpusLib &L : Libraries)
            if (L.Id == Id) return &L.File;
        return nullptr;
    }
};

static bool CorpusSize(void *Ctx, uint16_t Id, uint32_t &Bytes) {
    const std::vector<uint8_t> *F = ((CorpusStore *)Ctx)->Find(Id);
    if (!F) return false;
    Bytes = (uint32_t)F->size();
    return true;
}
static bool CorpusReadFile(void *Ctx, uint16_t Id, uint32_t Offset, void *Dst, uint32_t Len) {
    const std::vector<uint8_t> *F = ((CorpusStore *)Ctx)->Find(Id);
    if (!F || Offset > F->size() || Len > F->size() - Offset) return false;
    if (Len) memcpy(Dst, F->data() + Offset, Len);
    return true;
}
// The same resolve, for the loader: it fills the address table of the slot a case loads.
static bool CorpusResolveBinding(void *Ctx, uint16_t Block, uint16_t FieldKey, ValueInfo &Meta,
                                 uint8_t *&Data, uint8_t &Why) {
    return CorpusResolveLink(&((CorpusStore *)Ctx)->World, Block, FieldKey, Meta, Data, Why);
}

// The whole file as 16-bit words, each little endian: word `i` is bytes `2i` (low), `2i+1` (high).
static bool DecodeImage(const JVal &ImageJ, std::vector<uint8_t> &Out) {
    if (ImageJ.K != JVal::KArr) return false;
    Out.reserve(ImageJ.Arr.size() * 2);
    for (const JVal &W : ImageJ.Arr) {
        const uint16_t Word = (uint16_t)AsU32(W);
        Out.push_back((uint8_t)(Word & 0xFF));
        Out.push_back((uint8_t)(Word >> 8));
    }
    return true;
}

// ---- Assertions that name the case ----------------------------------------
static void Expect(bool Ok, const std::string &Case, const std::string &What) {
    case_checks++;
    if (!Ok) {
        case_failures++;
        std::printf("FAIL %s: %s\n", Case.c_str(), What.c_str());
    }
}

static void ExpectEq(uint32_t Got, uint32_t Want, const std::string &Case, const std::string &What) {
    case_checks++;
    if (Got != Want) {
        case_failures++;
        std::printf("FAIL %s: %s = 0x%08X, want 0x%08X\n", Case.c_str(), What.c_str(), Got, Want);
    }
}

// ---- One case --------------------------------------------------------------
static bool RunCase(const std::string &Path) {
    FILE *F = fopen(Path.c_str(), "rb");
    if (!F) {
        std::printf("FAIL %s: cannot open\n", Path.c_str());
        case_failures++;
        return false;
    }
    std::string Text;
    char Buf[4096];
    size_t N = 0;
    while ((N = fread(Buf, 1, sizeof(Buf), F)) > 0) Text.append(Buf, N);
    fclose(F);

    JParser Parser(Text);
    JVal Root;
    if (!Parser.Parse(Root) || Root.K != JVal::KObj) {
        std::printf("FAIL %s: not a JSON object\n", Path.c_str());
        case_failures++;
        return false;
    }
    const JVal *NameJ = Root.Get("name");
    const std::string Case = NameJ && NameJ->K == JVal::KStr ? NameJ->Str : Path;

    // The image: the whole file, u16 words, little endian.
    const JVal *ImageJ = Root.Get("image");
    if (!ImageJ || ImageJ->K != JVal::KArr) {
        Expect(false, Case, "no image array");
        return false;
    }
    CorpusStore Store;
    if (!DecodeImage(*ImageJ, Store.File)) {
        Expect(false, Case, "the image is not a word array");
        return false;
    }
    // The library files this case links, if any: the script's own library table names their ids.
    if (const JVal *LibsJ = Root.Get("libraries")) {
        for (const JVal &LJ : LibsJ->Arr) {
            CorpusLib Lib;
            Lib.Id = (uint16_t)AsU32(*LJ.Get("id"));
            const JVal *LibImage = LJ.Get("image");
            if (!LibImage || !DecodeImage(*LibImage, Lib.File)) {
                Expect(false, Case, "a library has no word image");
                continue;
            }
            Store.Libraries.push_back(std::move(Lib));
        }
    }

    // The fields the case declares, for bindings and field instructions.
    if (const JVal *FieldsJ = Root.Get("fields")) {
        for (const JVal &FJ : FieldsJ->Arr) {
            CorpusField Field;
            Field.Target = AsU32(*FJ.Get("target"));
            Field.Type = (uint16_t)AsU32(*FJ.Get("type"));
            Field.Size = (uint16_t)AsU32(*FJ.Get("size"));
            const JVal *WritableJ = FJ.Get("writable");
            Field.Writable = WritableJ ? AsU32(*WritableJ) != 0 : true;
            if (const JVal *ValueJ = FJ.Get("value")) {
                if (ValueJ->K == JVal::KArr) {
                    for (const JVal &V : ValueJ->Arr) Field.Value.push_back(AsU32(V));
                } else {
                    Field.Value.push_back(AsU32(*ValueJ));
                }
            }
            if (const JVal *StatusJ = FJ.Get("status")) Field.Status = (uint8_t)AsU32(*StatusJ);
            Store.World.Fields.push_back(Field);
        }
    }

    // Load through the real loader.
    ScrIo Io;
    Io.Ctx = &Store;
    Io.Size = CorpusSize;
    Io.Read = CorpusReadFile;
    Io.ResolveLink = CorpusResolveBinding;
    ScrSlotTable Table;
    ScrResult R = ScrLoad(Io, Table, 0x010, 0);

    const JVal *ExpectJ = Root.Get("expect");
    if (!ExpectJ || ExpectJ->K != JVal::KObj) {
        Expect(false, Case, "no expect object");
        return false;
    }

    // A loader-side case: the refusal, its item, and the slot it left behind.
    if (const JVal *RefusalJ = ExpectJ->Get("refusal")) {
        ExpectEq(R.Code, AsU32(*RefusalJ), Case, "refusal code");
        if (const JVal *ItemJ = ExpectJ->Get("item")) ExpectEq(R.Item, AsU32(*ItemJ), Case, "refusal item");
        Expect(R.Slot != nullptr && R.Slot->State == (uint8_t)ScrState::LoadFailed, Case,
               "a refused load leaves a load-failed record");
        if (R.Slot) {
            ExpectEq(R.Slot->FaultCode, R.Code, Case, "the record's Error");
            ExpectEq(R.Slot->FaultIp, R.Item, Case, "the record's Word");
            Expect(R.Slot->Cells == nullptr && R.Slot->Words == nullptr, Case,
                   "a load-failed slot holds no cells and no words");
        }
        return true;
    }

    Expect(R.Code == SCR_REFUSE_NONE, Case, "the image must load");
    if (R.Code != SCR_REFUSE_NONE || !R.Slot) return false;
    ScrSlot &L = *R.Slot;

    // The case states the depth the header carries; a corpus image that disagrees is a broken case.
    if (const JVal *DepthJ = Root.Get("stack_depth"))
        ExpectEq(L.StackDepth, AsU32(*DepthJ), Case, "header StackDepth");

    // The loaded copy's parameter words, by instruction index: this is where a CallLib pair shows
    // that the loader replaced it with the instruction index of the entry it resolved.
    if (const JVal *WordsJ = ExpectJ->Get("words")) {
        for (const auto &P : WordsJ->Obj) {
            const uint32_t Index = (uint32_t)strtoul(P.first.c_str(), nullptr, 0);
            if (Index >= L.InstructionCount) {
                Expect(false, Case, "an expected word index is outside the loaded body");
                continue;
            }
            char What[64];
            snprintf(What, sizeof(What), "param %u", Index);
            ExpectEq(ScrSlotParam(L, Index), AsU32(P.second), Case, What);
        }
    }

    // Initial cells.
    if (const JVal *CellsJ = Root.Get("cells")) {
        for (const auto &P : CellsJ->Obj) {
            const uint32_t Index = (uint32_t)strtoul(P.first.c_str(), nullptr, 0);
            if (Index >= L.CellCount) {
                Expect(false, Case, "an initial cell index is outside the cell space");
                continue;
            }
            L.Cells[Index] = AsU32(P.second);
        }
    }

    ScrSlotStart(L);

    // Run the dispatches the case asks for, with its clock.
    const uint32_t Ticks = Root.Get("ticks") ? AsU32(*Root.Get("ticks")) : 1;
    const uint32_t TickMs = Root.Get("tick_ms") ? AsU32(*Root.Get("tick_ms")) : 0;
    ScrWorld World;
    World.Ctx = &Store.World;
    World.FieldCount = CorpusFieldCount;
    World.FieldRead = CorpusFieldRead;
    World.FieldWrite = CorpusFieldWrite;
    World.ResolveLink = CorpusResolveLink;
    World.Log = CorpusLog;
    for (uint32_t Tick = 0; Tick < Ticks; ++Tick) ScrTick(L, Tick * TickMs, World);

    // The state.
    if (const JVal *StateJ = ExpectJ->Get("state")) {
        uint8_t Want = 0;
        if (!StateFromName(StateJ->Str, Want)) {
            Expect(false, Case, "unknown state name in expect");
        } else {
            ExpectEq(L.State, Want, Case, "state");
        }
    }
    // The fault.
    if (const JVal *FaultJ = ExpectJ->Get("fault")) ExpectEq(L.FaultCode, AsU32(*FaultJ), Case, "fault code");
    if (const JVal *FaultIpJ = ExpectJ->Get("fault_ip"))
        ExpectEq(L.FaultIp, AsU32(*FaultIpJ), Case, "fault instruction");
    // The final cells.
    if (const JVal *CellsJ = ExpectJ->Get("cells")) {
        for (const auto &P : CellsJ->Obj) {
            const uint32_t Index = (uint32_t)strtoul(P.first.c_str(), nullptr, 0);
            if (Index >= L.CellCount) {
                Expect(false, Case, "an expected cell index is outside the cell space");
                continue;
            }
            char What[64];
            snprintf(What, sizeof(What), "cell %u", Index);
            ExpectEq(L.Cells[Index], AsU32(P.second), Case, What);
        }
    }
    // The final stack, deepest first.
    if (const JVal *StackJ = ExpectJ->Get("stack")) {
        ExpectEq(L.StackTop, (uint32_t)StackJ->Arr.size(), Case, "stack depth");
        for (size_t i = 0; i < StackJ->Arr.size() && i < L.StackTop; ++i) {
            char What[64];
            snprintf(What, sizeof(What), "stack[%u]", (unsigned)i);
            ExpectEq(L.Stack[i], AsU32(StackJ->Arr[i]), Case, What);
        }
    }
    // The fields the run must have left in these values, by BlockInfo: a write-only alias has no
    // cell to check, so its result is read here.
    if (const JVal *FieldsJ = ExpectJ->Get("fields")) {
        for (const auto &P : FieldsJ->Obj) {
            const uint32_t Target = (uint32_t)strtoul(P.first.c_str(), nullptr, 0);
            CorpusField *F = FieldAt(Store.World, Target);
            if (!F) {
                Expect(false, Case, "an expected field is not in the case's world");
                continue;
            }
            const size_t Cells = P.second.Arr.size();
            for (size_t i = 0; i < Cells; ++i) {
                char What[80];
                snprintf(What, sizeof(What), "field 0x%08X cell %u", Target, (unsigned)i);
                const uint32_t Want = AsU32(P.second.Arr[i]);
                const uint32_t Got = i < F->Value.size() ? F->Value[i] : 0;
                ExpectEq(Got, Want, Case, What);
            }
        }
    }
    // The log, in order.
    if (const JVal *LogJ = ExpectJ->Get("log")) {
        ExpectEq((uint32_t)Store.World.Logs.size(), (uint32_t)LogJ->Arr.size(), Case, "log entries");
        for (size_t i = 0; i < LogJ->Arr.size() && i < Store.World.Logs.size(); ++i) {
            char What[64];
            snprintf(What, sizeof(What), "log[%u]", (unsigned)i);
            ExpectEq(Store.World.Logs[i], AsU32(LogJ->Arr[i]), Case, What);
        }
    }
    ScrUnload(Io, Table, 0);
    return true;
}

int main(int argc, char **argv) {
    const std::string Dir = argc > 1 ? argv[1] : "test/corpus";
    std::printf("### script golden corpus (%s)\n", Dir.c_str());

    std::vector<std::string> Names;
    DIR *D = opendir(Dir.c_str());
    if (!D) {
        std::printf("FAIL: cannot open %s\n", Dir.c_str());
        return 1;
    }
    while (struct dirent *E = readdir(D)) {
        std::string Name = E->d_name;
        if (Name.size() > 5 && Name.compare(Name.size() - 5, 5, ".json") == 0)
            Names.push_back(Name);
    }
    closedir(D);
    // Sorted, so the run is the same every time.
    for (size_t i = 1; i < Names.size(); ++i) {
        for (size_t j = i; j > 0 && Names[j - 1] > Names[j]; --j) std::swap(Names[j - 1], Names[j]);
    }

    int cases = 0;
    for (const std::string &Name : Names) {
        if (RunCase(Dir + "/" + Name)) ++cases;
    }
    std::printf("%d cases\n", cases);
    if (case_failures) {
        std::printf("FAILED %d of %d checks\n", case_failures, case_checks);
        return 1;
    }
    std::printf("PASS: %d cases, %d checks\n", cases, case_checks);
    return 0;
}
