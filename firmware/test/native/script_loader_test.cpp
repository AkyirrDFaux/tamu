// The script loader (Core/Services/ScriptLoader.h), on the host.
//
// Every file here is assembled in RAM by the small builder below, so nothing needs flash: the
// loader's byte source is an interface (ScrIo) and this test binds it to an in-memory table.
// That makes each refusal of Docs/Services/Script.md's load order reachable with its exact code
// and item, and it makes the accept path checkable against an expected word array rather than
// against "it did not crash".
//
// What is asserted:
//   - refusal codes 1-10 and 12-14, each with the item the loader promises for it (ScriptFile.h
//     has the item table); code 11 is reserved and no load produces it;
//   - the accept path: the body, the data section and the records are copied, the cells and the
//     stack are zeroed, and the slot is Stopped (or Running with the run-on-load flag);
//   - a previous-format file (properties bit 3 clear) is refused, not decoded;
//   - a library body is appended and every reference rebased - branch targets, cell indices,
//     constant offsets, record operands, applied record entries;
//   - the description block's hash mismatch warns SCR_WARN_BODY_CHANGED and the load proceeds;
//   - the load allocates exactly once per part (one block + one slot record) and frees the same,
//     which is the "allocated once, never resized, never aliased" rule;
//   - the CRC the two hashes use is CRC-32/ISO-HDLC, pinned against the standard check value so
//     the app's implementation and the device's cannot drift apart silently.

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "check.h"

#include "Core/Services/ScriptLoader.h"

// ---- The builder ------------------------------------------------------------
// An Image is a file in the spec's layout: header fields as given, every part written from the
// vectors, and the one 2-byte round-up the spec allows (before the code, when an odd
// LibraryCount puts the code at 2 mod 4). The counts in the header are DERIVED from the vectors
// unless `GivenCounts` says otherwise, so a test only has to describe the inconsistency it cares
// about.
//
// `Functions` is a LIBRARY's entry table (a script states FunctionCount 0 and carries none), and
// `Libraries` is a script's library table (a library states LibraryCount 0 and carries none).
struct Image {
    uint16_t Properties = SCR_PROP_ENCODING;
    uint16_t CellCount = 8;
    uint16_t LocalCellCount = 8;
    uint8_t StackDepth = 8;
    uint16_t ConstantFileId = 0xFFFF;
    uint32_t ConstantHash = 0;
    uint8_t Reserved8 = 0;
    uint8_t Reserved = 0;
    uint16_t Reserved16 = 0;
    uint32_t Reserved32 = 0;

    bool GivenCounts = false;
    uint16_t InstructionCount = 0;
    uint16_t DataCount = 0;
    uint8_t FunctionCount = 0;
    uint8_t LibraryCount = 0;
    uint32_t DescriptionLength = 0;

    std::vector<uint16_t> Libraries;
    std::vector<ScrFunction> Functions; // a library's own entry table
    std::vector<uint16_t> Words; // opcode word, parameter word, in instruction order
    std::vector<uint32_t> Data;
    std::vector<ScrBinding> Bindings;

    bool HasDescription = false;
    bool BadDescriptionHash = false;
    std::vector<uint8_t> Payload;

    void Derive() {
        InstructionCount = (uint16_t)(Words.size() / 2u);
        DataCount = (uint16_t)Data.size();
        FunctionCount = (uint8_t)Functions.size();
        LibraryCount = (uint8_t)Libraries.size();
        DescriptionLength = HasDescription ? (uint32_t)(SCR_DESCRIPTION_HASH_SIZE + Payload.size()) : 0u;
    }
};

static void Put16(std::vector<uint8_t> &B, uint16_t V) {
    B.push_back((uint8_t)(V & 0xFF));
    B.push_back((uint8_t)(V >> 8));
}
static void Put32(std::vector<uint8_t> &B, uint32_t V) {
    for (int i = 0; i < 4; i++) B.push_back((uint8_t)((V >> (8 * i)) & 0xFF));
}

static std::vector<uint8_t> Build(Image I) {
    if (!I.GivenCounts) I.Derive();
    std::vector<uint8_t> B;
    Put16(B, I.Properties);
    Put16(B, I.CellCount);
    Put16(B, I.LocalCellCount);
    B.push_back(I.StackDepth);
    B.push_back(I.FunctionCount);
    B.push_back(I.Reserved8);
    B.push_back(I.LibraryCount);
    B.push_back((uint8_t)I.Bindings.size());
    B.push_back(I.Reserved);
    Put16(B, I.InstructionCount);
    Put16(B, I.Reserved16);
    Put16(B, I.DataCount);
    Put16(B, I.ConstantFileId);
    Put32(B, I.DescriptionLength);
    Put32(B, I.ConstantHash);
    Put32(B, I.Reserved32);
    for (uint16_t Id : I.Libraries) Put16(B, Id);
    for (const ScrFunction &F : I.Functions) {
        Put16(B, F.Entry);
        B.push_back(F.InCount);
        B.push_back(F.OutCount);
    }
    // The ONE 2-byte round-up the spec allows: with an odd LibraryCount the code starts at 2 mod
    // 4, so it begins one halfword later. Nothing follows the code that would need aligning - an
    // instruction, a data word and a binding record are all 4 bytes.
    while (B.size() % SCR_PART_ALIGN) Put16(B, 0x0000);
    for (uint16_t W : I.Words) Put16(B, W);
    for (uint32_t D : I.Data) Put32(B, D);
    for (const ScrBinding &R : I.Bindings) {
        Put32(B, R.Target);
        Put16(B, R.Cell);
        B.push_back(R.Kind);
        B.push_back(R.Reserved);
        Put16(B, R.Value.Type);
        B.push_back(R.Value.Size);
        B.push_back(R.Value.Flags);
    }
    if (I.HasDescription) {
        uint32_t Hash = Bootloader::Crc32(B.data(), (uint32_t)B.size());
        if (I.BadDescriptionHash) Hash ^= 0xFFFFFFFFu;
        Put32(B, Hash);
        for (uint8_t P : I.Payload) B.push_back(P);
    }
    return B;
}

// ---- The byte source --------------------------------------------------------
struct Store {
    std::vector<uint16_t> Ids;
    std::vector<std::vector<uint8_t>> Files;

    struct Field {
        uint32_t Target;
        uint16_t Type;
        uint8_t Size;
        bool Writable;
    };
    std::vector<Field> Fields;

    std::vector<uint8_t> Warnings;
    int Allocs = 0;
    int Frees = 0;
    bool FailAlloc = false;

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
static bool StoreResolve(void *Ctx, uint32_t Target, ValueInfo &Meta, bool &Writable) {
    Store *S = (Store *)Ctx;
    for (const Store::Field &F : S->Fields) {
        if (F.Target != Target) continue;
        Meta.Type = F.Type;
        Meta.Size = F.Size;
        Meta.Flags = 0;
        Writable = F.Writable;
        return true;
    }
    return false;
}
static void StoreWarn(void *Ctx, uint8_t Code, uint16_t) { ((Store *)Ctx)->Warnings.push_back(Code); }
static void *StoreAlloc(void *Ctx, uint32_t Bytes) {
    Store *S = (Store *)Ctx;
    S->Allocs++;
    if (S->FailAlloc) return nullptr;
    return malloc(Bytes);
}
static void StoreFree(void *Ctx, void *Ptr) {
    ((Store *)Ctx)->Frees++;
    free(Ptr);
}

static ScrIo MakeIo(Store &S) {
    ScrIo Io;
    Io.Ctx = &S;
    Io.Size = StoreSize;
    Io.Read = StoreRead;
    Io.ResolveBinding = StoreResolve;
    Io.Warn = StoreWarn;
    Io.Alloc = StoreAlloc;
    Io.Free = StoreFree;
    return Io;
}

// ---- A base file that loads -------------------------------------------------
// PushImm 7; Push 0; Store 1; Halt - four instructions, two data words, no records, no bindings.
static Image Base() {
    Image I;
    I.Words = {0xC400, 7, 0xC100, 0, 0xC200, 1, 0x4600, 0};
    I.Data = {0x11111111u, 0x22222222u};
    return I;
}

static void LoadBase(Store &S) { S.Add(0x010, Build(Base())); }

// A fresh table per case: a refused load leaves a load-failed record behind, which is the point
// of the state, and the next case must not inherit it.
static ScrSlotTable Fresh() { return ScrSlotTable(); }

// ---- Refusals ---------------------------------------------------------------
static void TestRefuseId() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();
    ScrResult R = ScrLoad(Io, T, 0x010, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_ID);
    CHECK_EQ(R.Item, 0x010);
    CHECK(T.Entry[0] != nullptr); // the refusal leaves its record
    CHECK_EQ(T.Entry[0]->State, (uint8_t)ScrState::LoadFailed);
    CHECK_EQ(T.Entry[0]->FaultCode, SCR_REFUSE_ID);
    CHECK_EQ(T.Entry[0]->FaultIp, 0x010);
    CHECK(T.Entry[0]->Cells == nullptr && T.Entry[0]->Words == nullptr);
    ScrUnload(Io, T, 0);

    R = ScrLoad(Io, T, SCR_MAX_FILES, 1); // outside the file table
    CHECK_EQ(R.Code, SCR_REFUSE_ID);
    CHECK_EQ(R.Item, SCR_MAX_FILES);
}

static void TestRefuseHeader() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    S.Add(0x011, std::vector<uint8_t>(20, 0)); // shorter than the 32-byte header
    ScrResult R = ScrLoad(Io, T, 0x011, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x011);

    // A part the counts imply that lies outside the file: a good image cut 4 bytes short.
    std::vector<uint8_t> Cut = Build(Base());
    Cut.resize(Cut.size() - 4);
    S.Add(0x012, Cut);
    R = ScrLoad(Io, T, 0x012, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x012);

    // A nonzero reserved field is a header that disagrees with its own table.
    Image I = Base();
    I.Reserved = 1;
    S.Add(0x013, Build(I));
    R = ScrLoad(Io, T, 0x013, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x013);

    // The byte at offset 8 is Reserved in this layout: it was a count before the link-call edit,
    // and a file that still fills it is not this format either.
    Image R8 = Base();
    R8.Reserved8 = 1;
    S.Add(0x018, Build(R8));
    R = ScrLoad(Io, T, 0x018, 6);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x018);

    // The uint16 Reserved at offset 14 is a reserved field of the same kind.
    Image Oz = Base();
    Oz.Reserved16 = 1;
    S.Add(0x015, Build(Oz));
    R = ScrLoad(Io, T, 0x015, 4);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x015);

    // A count that contradicts the file's kind: a script states 0 in FunctionCount (the entry
    // table belongs to a library), and a library states 0 in LibraryCount (spec load order 2).
    Image F = Base();
    F.GivenCounts = true;
    F.InstructionCount = (uint16_t)(F.Words.size() / 2u);
    F.DataCount = (uint16_t)F.Data.size();
    F.FunctionCount = 1; // no entry table behind the header, and a script carries none
    S.Add(0x019, Build(F));
    R = ScrLoad(Io, T, 0x019, 7);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x019);

    Image Lib = Base();
    Lib.Properties = SCR_PROP_ENCODING | SCR_PROP_FUNCTION_LIBRARY;
    Lib.GivenCounts = true;
    Lib.InstructionCount = (uint16_t)(Lib.Words.size() / 2u);
    Lib.DataCount = (uint16_t)Lib.Data.size();
    Lib.LibraryCount = 1; // a library links nothing
    Lib.Libraries = {0x042};
    S.Add(0x01A, Build(Lib));
    R = ScrLoad(Io, T, 0x01A, 8);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x01A);

    // More libraries than the 4-bit slot of a CallLib can name.
    Image Many = Base();
    Many.GivenCounts = true;
    Many.InstructionCount = (uint16_t)(Many.Words.size() / 2u);
    Many.DataCount = (uint16_t)Many.Data.size();
    Many.LibraryCount = (uint8_t)(SCR_MAX_LIBRARIES + 1);
    for (uint16_t k = 0; k <= SCR_MAX_LIBRARIES; ++k) Many.Libraries.push_back((uint16_t)(0x100 + k));
    S.Add(0x01B, Build(Many));
    R = ScrLoad(Io, T, 0x01B, 9);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x01B);

    // An InstructionCount whose code part runs past the end of the file: four instructions
    // declared over a body of three, so the data section (and therefore End) lies outside it.
    Image Long = Base();
    Long.GivenCounts = true;
    Long.InstructionCount = 8;
    Long.DataCount = (uint16_t)Long.Data.size();
    S.Add(0x016, Build(Long));
    R = ScrLoad(Io, T, 0x016, 5);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x016);

    // A description length of 1-3 cannot hold the 4-byte hash.
    Image D = Base();
    D.GivenCounts = true;
    D.InstructionCount = (uint16_t)(D.Words.size() / 2u);
    D.DataCount = (uint16_t)D.Data.size();
    D.DescriptionLength = 3;
    S.Add(0x014, Build(D));
    R = ScrLoad(Io, T, 0x014, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x014);
}

static void TestRefuseEncoding() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    // A previous-format file: 32 bytes, properties bit 3 clear, no parts. The loader refuses it
    // rather than decoding its 24-byte header as this one.
    std::vector<uint8_t> Old(32, 0);
    Old[0] = 0x01; // the old "load on boot" property
    S.Add(0x020, Old);
    ScrResult R = ScrLoad(Io, T, 0x020, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_ENCODING);
    CHECK_EQ(R.Item, 0x020);

    // A retired opcode (Math 0x02, the previous Subtract) at instruction 0.
    Image I = Base();
    I.Words[0] = 0x0200;
    S.Add(0x021, Build(I));
    R = ScrLoad(Io, T, 0x021, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_ENCODING);
    CHECK_EQ(R.Item, 0);

    // An unassigned category (Compose 0xA0) at instruction 2: the item is the instruction
    // index, not the index of its opcode word within the code part.
    Image C = Base();
    C.Words[4] = 0xA000;
    S.Add(0x022, Build(C));
    R = ScrLoad(Io, T, 0x022, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_ENCODING);
    CHECK_EQ(R.Item, 2);

    // An opcode word with a non-zero low byte is not an opcode word: instruction 1's opcode.
    Image W = Base();
    W.Words[2] = 0xC1FF;
    S.Add(0x023, Build(W));
    R = ScrLoad(Io, T, 0x023, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_ENCODING);
    CHECK_EQ(R.Item, 1);

    // An instruction in the middle of the body: the item names it by its instruction index, so
    // instruction 3 of a four-instruction body reports 3 and not the word pair's offset.
    Image M = Base();
    M.Words[6] = 0xA100; // Compose 0xA1, unassigned
    S.Add(0x024, Build(M));
    R = ScrLoad(Io, T, 0x024, 4);
    CHECK_EQ(R.Code, SCR_REFUSE_ENCODING);
    CHECK_EQ(R.Item, 3);
}

static void TestRefuseOccupied() {
    Store S;
    LoadBase(S);
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    ScrResult R = ScrLoad(Io, T, 0x010, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    ScrSlot *First = T.Entry[3];
    CHECK(First != nullptr);

    R = ScrLoad(Io, T, 0x010, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_OCCUPIED);
    CHECK_EQ(R.Item, 3);
    CHECK(T.Entry[3] == First); // the occupant is untouched
    CHECK_EQ(First->State, (uint8_t)ScrState::Stopped);

    ScrUnload(Io, T, 3);
    CHECK(T.Entry[3] == nullptr);
}

static void TestRefuseStack() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    Image Zero = Base();
    Zero.StackDepth = 0;
    S.Add(0x030, Build(Zero));
    ScrResult R = ScrLoad(Io, T, 0x030, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_STACK);
    CHECK_EQ(R.Item, 0);

    Image Deep = Base();
    Deep.StackDepth = SCR_STACK_CELLS + 1;
    S.Add(0x031, Build(Deep));
    R = ScrLoad(Io, T, 0x031, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_STACK);
    CHECK_EQ(R.Item, SCR_STACK_CELLS + 1);

    Image Big = Base();
    Big.CellCount = SCR_CELL_BUDGET + 1;
    Big.LocalCellCount = SCR_CELL_BUDGET + 1;
    S.Add(0x032, Build(Big));
    R = ScrLoad(Io, T, 0x032, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_STACK);
    CHECK_EQ(R.Item, SCR_CELL_BUDGET + 1);

    Image Local = Base();
    Local.CellCount = 8;
    Local.LocalCellCount = 9;
    S.Add(0x033, Build(Local));
    R = ScrLoad(Io, T, 0x033, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_STACK);
    CHECK_EQ(R.Item, 9);
}

static void TestRefuseLibraryAbsent() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    Image I = Base();
    I.Libraries = {0x042};
    I.FunctionCount = 0;
    I.LibraryCount = 1;
    I.GivenCounts = true;
    I.InstructionCount = (uint16_t)(I.Words.size() / 2u);
    I.DataCount = (uint16_t)I.Data.size();
    S.Add(0x040, Build(I));
    ScrResult R = ScrLoad(Io, T, 0x040, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_LIBRARY);
    CHECK_EQ(R.Item, 0x042);
}

static void TestRefuseTarget() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    // If 9, with four instructions in the body.
    Image I = Base();
    I.Words[0] = 0x4000;
    I.Words[1] = 9;
    S.Add(0x050, Build(I));
    ScrResult R = ScrLoad(Io, T, 0x050, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_TARGET);
    CHECK_EQ(R.Item, 9);

    // A Call whose target is outside the body: the parameter is the callee's instruction index,
    // patched like a branch target, so an index at or above InstructionCount is the same refusal.
    Image C = Base();
    C.Words[0] = 0x4400;
    C.Words[1] = 5;
    S.Add(0x051, Build(C));
    R = ScrLoad(Io, T, 0x051, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_TARGET);
    CHECK_EQ(R.Item, 5);

    // A CallLib whose slot is above the file's library table (there is none): the item is the
    // parameter word, so the app can name the pair it wrote (spec "Refusal and Fault Codes").
    Image L = Base();
    L.Words[0] = 0x4700;
    L.Words[1] = ScrLibOperand(1, 0);
    S.Add(0x052, Build(L));
    R = ScrLoad(Io, T, 0x052, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_TARGET);
    CHECK_EQ(R.Item, ScrLibOperand(1, 0));
}

static void TestRefuseOperand() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    // Push 9 with eight cells.
    Image C = Base();
    C.Words[2] = 0xC100;
    C.Words[3] = 9;
    S.Add(0x060, Build(C));
    ScrResult R = ScrLoad(Io, T, 0x060, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_OPERAND);
    CHECK_EQ(R.Item, 9);

    // A Call is a target, not a table index: an in-range index is not an operand refusal even
    // with no function table in the file (the table belongs to a library now), so this case is
    // the loader accepting a call into its own body.
    Image F = Base();
    F.Words[0] = 0x4400;
    F.Words[1] = 3;
    S.Add(0x061, Build(F));
    R = ScrLoad(Io, T, 0x061, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    ScrUnload(Io, T, 1);

    // PushConst 2 with two data words (offsets 0 and 1).
    Image K = Base();
    K.Words[0] = 0xC300;
    K.Words[1] = 2;
    S.Add(0x062, Build(K));
    R = ScrLoad(Io, T, 0x062, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_OPERAND);
    CHECK_EQ(R.Item, 2);

    // ReadField 3 with two data words: the field address is a constant too.
    Image Rf = Base();
    Rf.Words[0] = 0x8100;
    Rf.Words[1] = 3;
    S.Add(0x063, Build(Rf));
    R = ScrLoad(Io, T, 0x063, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_OPERAND);
    CHECK_EQ(R.Item, 3);

    // A slot outside the slot space: the file is present, so the refusal is about the slot.
    R = ScrLoad(Io, T, 0x063, SCR_MAX_SLOTS);
    CHECK_EQ(R.Code, SCR_REFUSE_OPERAND);
    CHECK_EQ(R.Item, SCR_MAX_SLOTS);
}

static void TestRefuseConstant() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    Image I = Base();
    I.ConstantFileId = 5;
    I.ConstantHash = 0;
    S.Add(0x070, Build(I));

    ScrResult R = ScrLoad(Io, T, 0x070, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_CONSTANT);
    CHECK_EQ(R.Item, 5);

    // Present, and its hash is the one the header names.
    S.Add(5, {1, 2, 3, 4, 5});
    Image Good = Base();
    Good.ConstantFileId = 5;
    Good.ConstantHash = Bootloader::Crc32((const uint8_t *)"\x01\x02\x03\x04\x05", 5);
    S.Add(0x071, Build(Good));
    R = ScrLoad(Io, T, 0x071, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);

    // Present, and its bytes hash to something else.
    Image Bad = Base();
    Bad.ConstantFileId = 5;
    Bad.ConstantHash = Good.ConstantHash ^ 1u;
    S.Add(0x072, Build(Bad));
    R = ScrLoad(Io, T, 0x072, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_CONSTANT_HASH);
    CHECK_EQ(R.Item, 5);

    // 0xFFFF shares none, and skips the check whatever ConstantHash holds.
    Image None = Base();
    None.ConstantHash = 0xDEADBEEFu;
    S.Add(0x073, Build(None));
    R = ScrLoad(Io, T, 0x073, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
}

static void TestRefuseBinding() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    S.Fields.push_back({0x00000401u, (uint16_t)DataType::Number, 4, true});

    ScrBinding Read{};
    Read.Target = 0x00000401u;
    Read.Cell = 0;
    Read.Kind = SCR_BINDING_KIND_READ;
    Read.Value.Type = (uint16_t)DataType::Number;
    Read.Value.Size = 4;

    // Absent field.
    Image A = Base();
    ScrBinding Absent = Read;
    Absent.Target = 0x00000409u;
    A.Bindings = {Absent};
    S.Add(0x080, Build(A));
    ScrResult R = ScrLoad(Io, T, 0x080, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING);
    CHECK_EQ(R.Item, 0);

    // Present but a different type.
    Image Ty = Base();
    ScrBinding Wrong = Read;
    Wrong.Value.Type = (uint16_t)DataType::Index;
    Ty.Bindings = {Wrong};
    S.Add(0x081, Build(Ty));
    R = ScrLoad(Io, T, 0x081, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING_TYPE);
    CHECK_EQ(R.Item, 0);

    // Present but a different size.
    Image Sz = Base();
    ScrBinding Size = Read;
    Size.Value.Size = 8;
    Sz.Bindings = {Size};
    S.Add(0x082, Build(Sz));
    R = ScrLoad(Io, T, 0x082, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING_TYPE);
    CHECK_EQ(R.Item, 0);

    // A write binding to a read-only field.
    S.Fields[0].Writable = false;
    Image Wo = Base();
    ScrBinding Write = Read;
    Write.Kind = SCR_BINDING_KIND_WRITE;
    Wo.Bindings = {Write};
    S.Add(0x083, Build(Wo));
    R = ScrLoad(Io, T, 0x083, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING);
    CHECK_EQ(R.Item, 0);

    // A range that ends above the cell space: eight cells, the range starts at 6 with 3 cells.
    S.Fields[0].Writable = true;
    S.Fields[0].Size = 12;
    S.Fields[0].Type = (uint16_t)DataType::Vector;
    Image Rg = Base();
    ScrBinding Range{};
    Range.Target = 0x00000401u;
    Range.Cell = 6;
    Range.Kind = SCR_BINDING_KIND_READ;
    Range.Value.Type = (uint16_t)DataType::Vector;
    Range.Value.Size = 12;
    Rg.Bindings = {Range};
    S.Add(0x084, Build(Rg));
    R = ScrLoad(Io, T, 0x084, 4);
    CHECK_EQ(R.Code, SCR_REFUSE_OPERAND);
    CHECK_EQ(R.Item, 6);

    // And a binding the Register accepts loads.
    ScrBinding Ok = Range;
    Ok.Cell = 4;
    Image Good = Base();
    Good.Bindings = {Ok};
    S.Add(0x085, Build(Good));
    R = ScrLoad(Io, T, 0x085, 5);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    if (R.Slot && R.Slot->Bindings) {
        CHECK_EQ(R.Slot->BindingCount, 1);
        CHECK_EQ(R.Slot->Bindings[0].Cell, 4);
        CHECK_EQ(R.Slot->Bindings[0].Value.Size, 12);
    }
}

static void TestRefuseMemory() {
    Store S;
    LoadBase(S);
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    S.FailAlloc = true;
    ScrResult R = ScrLoad(Io, T, 0x010, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_MEMORY);
    // The bytes a base file needs: 8 cells + 32 stack cells + 4 instructions + 2 data words.
    CHECK_EQ(R.Item, 8 * 4 + SCR_STACK_CELLS * 4 + 4 * SCR_INSTRUCTION_SIZE + 2 * 4);
    // The body block is asked for first and fails; the refusal's own record is the second ask,
    // and it fails too, so the slot stays empty.
    CHECK_EQ(S.Allocs, 2);
    CHECK(T.Entry[0] == nullptr);
}

// ---- The accept path --------------------------------------------------------
static void TestAccept() {
    Store S;
    LoadBase(S);
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    ScrResult R = ScrLoad(Io, T, 0x010, 4);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    CHECK_EQ(R.Item, 0);
    CHECK(R.Slot != nullptr);
    CHECK(T.Entry[4] == R.Slot);

    ScrSlot &L = *R.Slot;
    CHECK_EQ(L.Slot, 4);
    CHECK_EQ(L.FileId, 0x010);
    CHECK_EQ(L.State, (uint8_t)ScrState::Stopped);
    CHECK_EQ(L.Properties, SCR_PROP_ENCODING);
    CHECK_EQ(L.CellCount, 8);
    CHECK_EQ(L.StackDepth, 8);
    CHECK_EQ(L.InstructionCount, 4);
    CHECK_EQ(L.DataCount, 2);
    CHECK_EQ(L.LibraryCount, 0);
    CHECK_EQ(L.BindingCount, 0);
    CHECK(L.FaultCode == SCR_REFUSE_NONE);
    CHECK_EQ(L.FaultIp, SCR_NO_INSTRUCTION);
    CHECK_EQ(L.Ip, 0);

    const uint16_t Expected[8] = {0xC400, 7, 0xC100, 0, 0xC200, 1, 0x4600, 0};
    for (int i = 0; i < 8; i++) CHECK_EQ(L.Words[i], Expected[i]);
    // The interpreter's seam reads the same words: opcode byte and parameter word by index.
    CHECK_EQ(ScrSlotOpcode(L, 0), 0xC4);
    CHECK_EQ(ScrSlotParam(L, 0), 7);
    CHECK_EQ(ScrSlotOpcode(L, 3), 0x46);

    CHECK_EQ(L.Data[0], 0x11111111u);
    CHECK_EQ(L.Data[1], 0x22222222u);

    // Cells and the stack are allocated and zeroed; nothing is shared with the file.
    for (int i = 0; i < 8; i++) CHECK_EQ(L.Cells[i], 0);
    for (int i = 0; i < SCR_STACK_CELLS; i++) CHECK_EQ(L.Stack[i], 0);
    CHECK_EQ(L.StackTop, 0);
    CHECK_EQ(L.CallDepth, 0);

    // One block plus one slot record, and the same count back on unload.
    CHECK_EQ(S.Allocs, 2);
    ScrUnload(Io, T, 4);
    CHECK_EQ(S.Frees, 2);
    CHECK(T.Entry[4] == nullptr);
}

static void TestAcceptRunOnLoad() {
    Store S;
    Image I = Base();
    I.Properties = SCR_PROP_ENCODING | SCR_PROP_RUN_ON_LOAD | (uint16_t)(5 << SCR_PROP_SLOT_SHIFT);
    S.Add(0x011, Build(I));
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    ScrResult R = ScrLoad(Io, T, 0x011, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    CHECK(R.Slot != nullptr);
    CHECK_EQ(R.Slot->State, (uint8_t)ScrState::Running);
    CHECK_EQ(ScrPropSlot(R.Slot->Properties), 5);
}

// A description block whose hash matches loads silently; one that does not warns and loads.
static void TestDescription() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    Image Good = Base();
    Good.HasDescription = true;
    Good.Payload = {0xAA, 0xBB, 0xCC};
    S.Add(0x090, Build(Good));
    ScrResult R = ScrLoad(Io, T, 0x090, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    CHECK_EQ((int)S.Warnings.size(), 0);

    Image Bad = Base();
    Bad.HasDescription = true;
    Bad.BadDescriptionHash = true;
    Bad.Payload = {0xAA, 0xBB, 0xCC};
    S.Add(0x091, Build(Bad));
    R = ScrLoad(Io, T, 0x091, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE); // the load proceeds
    CHECK_EQ((int)S.Warnings.size(), 1);
    CHECK_EQ(S.Warnings[0], SCR_WARN_BODY_CHANGED);
    CHECK(R.Slot != nullptr && R.Slot->Words != nullptr);
}

// ---- The library link -------------------------------------------------------
// A script's CallLib is resolved at load: the pair (slot 0, index 0) becomes the instruction
// index of the entry the library's own table holds, at the library's instruction base, and the
// library body behind it is rebased (data, cell, branch). Its entries are read from the library
// file and no copy of them is kept in the slot.
static void TestLibraryLink() {
    Store S;

    // The library: PushConst 0; Push 0; If 0; Return 0 - each parameter in the library's own
    // space, so every one of them has to move. Two entries, the second at instruction 2.
    Image Lib;
    Lib.Properties = SCR_PROP_ENCODING | SCR_PROP_FUNCTION_LIBRARY;
    Lib.CellCount = 4;
    Lib.LocalCellCount = 4;
    Lib.StackDepth = 3;
    Lib.Words = {0xC300, 0, 0xC100, 0, 0x4500, 0, 0x4500, 0};
    Lib.Data = {0xBBBBBBBBu};
    Lib.Functions = {{0, 0, 1}, {2, 0, 1}};
    S.Add(0x020, Build(Lib));

    // The caller: PushImm 5; CallLib (slot 0, index 1); PushImm 1; CallLib (slot 0, index 0);
    // Halt. Both pairs resolve to the library's base (5) plus the entry they name - 7 and 5.
    Image Main;
    Main.CellCount = 8;      // 4 of its own + 4 of the library's
    Main.LocalCellCount = 4;
    Main.StackDepth = 6;
    Main.Libraries = {0x020};
    Main.Words = {0xC400, 5, 0x4700, ScrLibOperand(0, 1), 0xC400, 1, 0x4700, ScrLibOperand(0, 0), 0x4600, 0};
    Main.Data = {0xAAAAAAAAu};
    S.Add(0x010, Build(Main));

    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();
    ScrResult R = ScrLoad(Io, T, 0x010, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    CHECK(R.Slot != nullptr);
    if (!R.Slot) return;

    ScrSlot &L = *R.Slot;
    CHECK_EQ(L.InstructionCount, 9); // 5 of its own + the library's 4
    CHECK_EQ(L.CellCount, 8);
    CHECK_EQ(L.LocalCellCount, 4);
    CHECK_EQ(L.DataCount, 2);
    CHECK_EQ(L.LibraryCount, 1);

    // This file's own words first, with both CallLib pairs replaced by an instruction index; then
    // the library, rebased: data 0->1, cell 0->4, and its Returns carry no parameter.
    const uint16_t Expected[18] = {
        0xC400, 5, 0x4700, 7, 0xC400, 1, 0x4700, 5, 0x4600, 0, // caller, pairs resolved
        0xC300, 1, 0xC100, 4, 0x4500, 0, 0x4500, 0             // library, rebased
    };
    for (int i = 0; i < 18; i++) CHECK_EQ(L.Words[i], Expected[i]);
    CHECK_EQ(ScrSlotOpcode(L, 1), 0x47); // the opcode still names the library call
    CHECK_EQ(ScrSlotParam(L, 1), 7);     // base 5 + the entry index 1 holds
    CHECK_EQ(ScrSlotParam(L, 3), 5);     // base 5 + the entry index 0 holds
    CHECK_EQ(ScrSlotOpcode(L, 5), 0xC3); // the appended body starts at instruction 5
    CHECK_EQ(ScrSlotParam(L, 5), 1);

    // The caller's data, then the library's.
    CHECK_EQ(L.Data[0], 0xAAAAAAAAu);
    CHECK_EQ(L.Data[1], 0xBBBBBBBBu);
}

// A library body's own Call target is rebased like a branch target: a function may call another
// function compiled into the same library.
static void TestLibraryCallRebased() {
    Store S;

    Image Lib;
    Lib.Properties = SCR_PROP_ENCODING | SCR_PROP_FUNCTION_LIBRARY;
    Lib.CellCount = 4;
    Lib.LocalCellCount = 4;
    Lib.StackDepth = 3;
    Lib.Words = {0x4400, 3, 0x4500, 0, 0x4500, 0, 0x4500, 0}; // Call 3; Return; Return; Return
    Lib.Functions = {{0, 0, 1}};
    S.Add(0x021, Build(Lib));

    Image Main;
    Main.CellCount = 8;
    Main.LocalCellCount = 4;
    Main.StackDepth = 6;
    Main.Libraries = {0x021};
    Main.Words = {0x4700, ScrLibOperand(0, 0), 0x4500, 0, 0x4600, 0};
    S.Add(0x011, Build(Main));

    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();
    ScrResult R = ScrLoad(Io, T, 0x011, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    if (!R.Slot) return;
    // The script calls the entry at its base 3; the library's own Call 3 moves to 3 + 3 = 6.
    CHECK_EQ(ScrSlotParam(*R.Slot, 0), 3);
    CHECK_EQ(ScrSlotParam(*R.Slot, 3), 6);
}

// A library whose body does not decode is refused before it is appended, with the item naming
// the offending word inside the library.
static void TestLibraryBodyRefused() {
    Store S;

    Image Lib;
    Lib.CellCount = 4;
    Lib.LocalCellCount = 4;
    Lib.StackDepth = 3;
    Lib.Words = {0x4600, 0, 0xC100, 9}; // Push 9 with four cells
    S.Add(0x021, Build(Lib));

    Image Main;
    Main.CellCount = 8;
    Main.LocalCellCount = 4;
    Main.StackDepth = 6;
    Main.Libraries = {0x021};
    Main.GivenCounts = true;
    Main.InstructionCount = 1;
    Main.DataCount = 0;
    Main.FunctionCount = 0;
    Main.LibraryCount = 1;
    Main.Words = {0x4600, 0};
    S.Add(0x011, Build(Main));

    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();
    ScrResult R = ScrLoad(Io, T, 0x011, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_OPERAND);
    CHECK_EQ(R.Item, 9);

    // A library's entry table is checked against the library's own array: entry 6 of a
    // two-instruction body is a TARGET refusal whose item is that entry.
    Image BadEntry;
    BadEntry.Properties = SCR_PROP_ENCODING | SCR_PROP_FUNCTION_LIBRARY;
    BadEntry.CellCount = 4;
    BadEntry.LocalCellCount = 4;
    BadEntry.StackDepth = 3;
    BadEntry.Words = {0x4600, 0, 0x4500, 0};
    BadEntry.Functions = {{6, 0, 1}};
    S.Add(0x026, Build(BadEntry));
    Image M0 = Main;
    M0.Libraries = {0x026};
    S.Add(0x016, Build(M0));
    R = ScrLoad(Io, T, 0x016, 5);
    CHECK_EQ(R.Code, SCR_REFUSE_TARGET);
    CHECK_EQ(R.Item, 6);

    // A CallLib whose function index is at or above the library's own FunctionCount is refused
    // at load with TARGET and the parameter word: the pair never reaches execution, and the app
    // can resolve it against its copy of the file (index 1 of a one-entry library).
    Image LibOne;
    LibOne.Properties = SCR_PROP_ENCODING | SCR_PROP_FUNCTION_LIBRARY;
    LibOne.CellCount = 4;
    LibOne.LocalCellCount = 4;
    LibOne.StackDepth = 3;
    LibOne.Words = {0x4500, 0};
    LibOne.Functions = {{0, 0, 1}};
    S.Add(0x027, Build(LibOne));
    Image BadIndex;
    BadIndex.CellCount = 8;
    BadIndex.LocalCellCount = 4;
    BadIndex.StackDepth = 6;
    BadIndex.Libraries = {0x027};
    BadIndex.Words = {0x4700, ScrLibOperand(0, 1), 0x4600, 0};
    S.Add(0x017, Build(BadIndex));
    R = ScrLoad(Io, T, 0x017, 6);
    CHECK_EQ(R.Code, SCR_REFUSE_TARGET);
    CHECK_EQ(R.Item, ScrLibOperand(0, 1));

    // A library body that carries a CallLib names a slot in the caller's table, which it does
    // not have (a library states LibraryCount 0): refused at step 13, the item its parameter word.
    Image LibCalls;
    LibCalls.Properties = SCR_PROP_ENCODING | SCR_PROP_FUNCTION_LIBRARY;
    LibCalls.CellCount = 4;
    LibCalls.LocalCellCount = 4;
    LibCalls.StackDepth = 3;
    LibCalls.Words = {0x4700, ScrLibOperand(0, 0), 0x4500, 0};
    LibCalls.Functions = {{0, 0, 1}};
    S.Add(0x028, Build(LibCalls));
    Image M6 = Main;
    M6.Libraries = {0x028};
    S.Add(0x018, Build(M6));
    R = ScrLoad(Io, T, 0x018, 7);
    CHECK_EQ(R.Code, SCR_REFUSE_TARGET);
    CHECK_EQ(R.Item, ScrLibOperand(0, 0));

    // A retired opcode in the library is an encoding refusal whose item is the instruction index
    // inside that library's own body - instruction 1.
    Image Bad;
    Bad.CellCount = 4;
    Bad.LocalCellCount = 4;
    Bad.StackDepth = 3;
    Bad.Words = {0x4600, 0, 0x4200, 0};
    S.Add(0x022, Build(Bad));
    Image M2 = Main;
    M2.Libraries = {0x022};
    S.Add(0x012, Build(M2));
    R = ScrLoad(Io, T, 0x012, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_ENCODING);
    CHECK_EQ(R.Item, 1);

    // A library whose StackDepth exceeds the caller's is refused as a stack failure.
    Image Deep;
    Deep.CellCount = 4;
    Deep.LocalCellCount = 4;
    Deep.StackDepth = 7;
    Deep.Words = {0x4600, 0};
    S.Add(0x023, Build(Deep));
    Image M3 = Main;
    M3.Libraries = {0x023};
    S.Add(0x013, Build(M3));
    R = ScrLoad(Io, T, 0x013, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_STACK);
    CHECK_EQ(R.Item, 7);

    // A library whose CellCounts do not add up to the caller's CellCount is a stack failure too
    // (the header's relation is an equality).
    Image Short;
    Short.CellCount = 3;
    Short.LocalCellCount = 3;
    Short.StackDepth = 3;
    Short.Words = {0x4600, 0};
    S.Add(0x024, Build(Short));
    Image M4 = Main;
    M4.Libraries = {0x024};
    S.Add(0x014, Build(M4));
    R = ScrLoad(Io, T, 0x014, 3);
    CHECK_EQ(R.Code, SCR_REFUSE_STACK);
    CHECK_EQ(R.Item, 8);

    // A library that declares binding records is refused: a linked body is a function, which has
    // no block I/O of its own, and the file's binding table is the whole table.
    Image WithBind;
    WithBind.CellCount = 4;
    WithBind.LocalCellCount = 4;
    WithBind.StackDepth = 3;
    WithBind.Words = {0x4600, 0};
    ScrBinding B{};
    B.Target = 0x00000401u;
    B.Cell = 0;
    B.Kind = SCR_BINDING_KIND_READ;
    B.Value.Type = (uint16_t)DataType::Number;
    B.Value.Size = 4;
    WithBind.Bindings = {B};
    S.Add(0x025, Build(WithBind));
    Image M5 = Main;
    M5.Libraries = {0x025};
    S.Add(0x015, Build(M5));
    R = ScrLoad(Io, T, 0x015, 4);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x025);
}

// A library's own header is a header, so step 12 holds it to the reserved-field and
// description-length rules step 2 applies to the main file, and the item is the library's file
// id - as it is for every other refusal raised while that library's header is read. Two of the
// four conditions prove the path: the uint16 Reserved, and a description length below the hash.
static void TestLibraryHeaderRefused() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    Image Main;
    Main.CellCount = 8; // 4 of its own + 4 of the library's
    Main.LocalCellCount = 4;
    Main.StackDepth = 6;
    Main.Libraries = {0x026};
    Main.GivenCounts = true;
    Main.InstructionCount = 1;
    Main.DataCount = 0;
    Main.FunctionCount = 0;
    Main.LibraryCount = 1;
    Main.Words = {0x4600, 0};
    S.Add(0x016, Build(Main));

    // A library that is otherwise whole, with a non-zero Reserved at offset 14.
    Image Lib;
    Lib.CellCount = 4;
    Lib.LocalCellCount = 4;
    Lib.StackDepth = 3;
    Lib.Reserved16 = 1;
    Lib.Words = {0x4600, 0};
    S.Add(0x026, Build(Lib));
    ScrResult R = ScrLoad(Io, T, 0x016, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x026);

    // A DescriptionLength of 2 with its bytes present, so nothing is missing from the file and
    // only the length itself is wrong: 1-3 cannot hold the description block's 4-byte hash.
    Image Short;
    Short.CellCount = 4;
    Short.LocalCellCount = 4;
    Short.StackDepth = 3;
    Short.Words = {0x4600, 0};
    Short.GivenCounts = true;
    Short.InstructionCount = 1;
    Short.DataCount = 0;
    Short.HasDescription = true; // Build writes the 4 hash bytes; the header still says 2
    Short.DescriptionLength = 2;
    S.Add(0x027, Build(Short));
    Image M2 = Main;
    M2.Libraries = {0x027};
    S.Add(0x017, Build(M2));
    R = ScrLoad(Io, T, 0x017, 1);
    CHECK_EQ(R.Code, SCR_REFUSE_HEADER);
    CHECK_EQ(R.Item, 0x027);
}

// ---- Structure guards -------------------------------------------------------
int main() {
    // The two hashes are CRC-32/ISO-HDLC. This is the variant's standard check value, so the app
    // and the device agree by definition and not by two implementations happening to match.
    CHECK_EQ(Bootloader::Crc32((const uint8_t *)"123456789", 9), 0xCBF43926U);

    // The parts the spec's table sizes.
    static_assert(sizeof(ScrFunction) == 4, "a library entry is 4 bytes");
    static_assert(sizeof(ScrBinding) == 12, "a binding record is 12 bytes");
    static_assert(SCR_HEADER_SIZE == 32, "the header is 32 bytes");

    // ScrLayout: a library's entry table starts directly behind its header at 32, a script's code
    // starts behind its library table rounded up to 4 B, and the data section sits behind the code
    // with no further padding (spec "Script File").
    {
        // A library: no library table, two entries, four instructions.
        ScrHeader H{};
        H.LibraryCount = 0;
        H.FunctionCount = 2;
        H.InstructionCount = 4;
        H.DataCount = 3;
        H.BindingCount = 1;
        H.DescriptionLength = 7;
        const ScrParts P = ScrLayout(H);
        CHECK_EQ(P.LibraryOffset, 32);
        CHECK_EQ(P.EntryOffset, 32); // directly behind the header
        CHECK_EQ(P.CodeOffset, 40);  // 32 + 8, already 4-byte aligned
        CHECK_EQ(P.DataOffset, 56);  // 40 + 16
        CHECK_EQ(P.BindingOffset, 68);
        CHECK_EQ(P.DescriptionOffset, 80);
        CHECK_EQ(P.End, 87);
    }
    {
        // A script: one library id (so the code starts at 2 mod 4 and one halfword pads it), no
        // entry table at all.
        ScrHeader H{};
        H.LibraryCount = 1;
        H.FunctionCount = 0;
        H.InstructionCount = 4;
        H.DataCount = 3;
        H.BindingCount = 1;
        H.DescriptionLength = 7;
        const ScrParts P = ScrLayout(H);
        CHECK_EQ(P.EntryOffset, 34); // 32 + 2
        CHECK_EQ(P.CodeOffset, 36);  // 34 rounded up to 36
        CHECK_EQ(P.DataOffset, 52);
        CHECK_EQ(P.BindingOffset, 64);
        CHECK_EQ(P.DescriptionOffset, 76);
        CHECK_EQ(P.End, 83);
    }

    TestRefuseId();
    TestRefuseHeader();
    TestRefuseEncoding();
    TestRefuseOccupied();
    TestRefuseStack();
    TestRefuseLibraryAbsent();
    TestRefuseTarget();
    TestRefuseOperand();
    TestRefuseConstant();
    TestRefuseBinding();
    TestRefuseMemory();
    TestAccept();
    TestAcceptRunOnLoad();
    TestDescription();
    TestLibraryLink();
    TestLibraryCallRebased();
    TestLibraryBodyRefused();
    TestLibraryHeaderRefused();

    if (failures) {
        std::printf("FAILED %d of %d checks\n", failures, checks);
        return 1;
    }
    std::printf("PASS: %d checks\n", checks);
    return 0;
}
