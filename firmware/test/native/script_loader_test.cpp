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
    std::vector<ScrLink> Links;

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
    B.push_back((uint8_t)I.Links.size());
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
    for (const ScrLink &L : I.Links) {
        Put16(B, L.Block);
        Put16(B, L.Field);
        Put16(B, L.Offset);
        Put16(B, L.Length);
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
        uint32_t Target; // the BlockInfo the link's (Block, Field) pair makes
        uint16_t Type;
        uint16_t Size;
        bool Writable;
        std::vector<uint8_t> Value; // the field's bytes, the memory a link resolves to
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
// A link's (Block, Field) pair against the store's fields. The pair is exactly the BlockInfo the
// Register decodes - (Block << 16) | Field - so the test's fields are still written as one word.
static bool StoreResolveLink(void *Ctx, uint16_t Block, uint16_t Field, ValueInfo &Meta, uint8_t *&Data,
                             uint8_t &Why) {
    Store *S = (Store *)Ctx;
    const uint32_t Target = ((uint32_t)Block << 16) | Field;
    for (Store::Field &F : S->Fields) {
        if (F.Target != Target) continue;
        Meta.Type = F.Type;
        Meta.Size = F.Size;
        Meta.Flags = F.Writable ? 0 : ValueReadOnly;
        if (F.Value.size() < F.Size) F.Value.resize(F.Size, 0);
        Data = F.Value.data();
        Why = SCR_BIND_OK;
        return true;
    }
    // The store's blocks are the ones its fields name: a BlockInfo's type is its high 10 bits and
    // its instance the next 6 (Core/Services/RegisterDefs.h decodes the same layout), so a target
    // that shares those bits with a declared field is a block that is there and a field that is not.
    for (const Store::Field &F : S->Fields) {
        if ((F.Target >> 16) != Block) continue;
        Why = SCR_BIND_NO_FIELD;
        return false;
    }
    Why = SCR_BIND_NO_BLOCK;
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
    Io.ResolveLink = StoreResolveLink;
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

    // A ReadField whose param names record 3 of a file that declares none: the access operand's
    // record index is a space the loader checks, so this is OPERAND with the parameter word.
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

static void TestRefuseLink() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    // Block 0 (type 0, instance 0) has field 1 in three shapes; block 2 is another block entirely.
    S.Fields.push_back({0x00000101u, (uint16_t)DataType::Number, 4, true, {}});
    S.Fields.push_back({0x00000102u, (uint16_t)DataType::Vector, 12, true, {}});
    S.Fields.push_back({0x00020101u, (uint16_t)DataType::Text, 16, true, {}});

    ScrLink Read{};
    Read.Block = 0;
    Read.Field = 0x0101; // field 1, key 1 - the store's 0x00000101
    Read.Offset = 0;
    Read.Length = 4;

    // The block is not registered at all: code 12, and the item is the link's index.
    Image A = Base();
    ScrLink NoBlock = Read;
    NoBlock.Block = 5; // no such block
    A.Links = {NoBlock};
    S.Add(0x080, Build(A));
    ScrResult R = ScrLoad(Io, T, 0x080, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING);
    CHECK_EQ(R.Item, 0);

    // The block is registered and has no such field: its own code, so the app can say which of the
    // three the load refused.
    Image F = Base();
    ScrLink NoField = Read;
    NoField.Field = 0x0202; // block 0, field 2 - not declared
    F.Links = {NoField};
    S.Add(0x086, Build(F));
    R = ScrLoad(Io, T, 0x086, 6);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING_FIELD);
    CHECK_EQ(R.Item, 0);

    // The field is there and the link reaches past it: a length mismatch, and the item is the link.
    Image Lg = Base();
    ScrLink Long = Read;
    Long.Length = 8; // the field is 4 bytes
    Lg.Links = {Long};
    S.Add(0x082, Build(Lg));
    R = ScrLoad(Io, T, 0x082, 2);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING_TYPE);
    CHECK_EQ(R.Item, 0);

    // An offset within the field but a length past its end: the same refusal.
    Image Off = Base();
    ScrLink Past = Read;
    Past.Offset = 4;
    Past.Length = 4; // [4, 8) of a 4-byte field
    Off.Links = {Past};
    S.Add(0x084, Build(Off));
    R = ScrLoad(Io, T, 0x084, 4);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING_TYPE);
    CHECK_EQ(R.Item, 0);

    // A zero length has nothing to reach: also the third check.
    Image Zero = Base();
    ScrLink Empty = Read;
    Empty.Length = 0;
    Zero.Links = {Empty};
    S.Add(0x087, Build(Zero));
    R = ScrLoad(Io, T, 0x087, 7);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING_TYPE);
    CHECK_EQ(R.Item, 0);

    // And the links a Register accepts load, with their addresses resolved: offset 0 is the field's
    // first byte, offset 4 is four bytes further in.
    ScrLink Vec{};
    Vec.Block = 0;
    Vec.Field = 0x0102; // the 12-byte vector
    Vec.Offset = 0;
    Vec.Length = 12;
    ScrLink Elem = Vec;
    Elem.Offset = 4;
    Elem.Length = 4;
    Image Good = Base();
    Good.Links = {Vec, Elem};
    S.Add(0x085, Build(Good));
    R = ScrLoad(Io, T, 0x085, 5);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    if (R.Slot && R.Slot->Links && R.Slot->LinkAddr) {
        CHECK_EQ(R.Slot->LinkCount, 2);
        CHECK_EQ(R.Slot->Links[0].Length, 12);
        const uint8_t *Base0 = S.Fields[1].Value.data();
        CHECK(R.Slot->LinkAddr[0] == Base0);
        CHECK(R.Slot->LinkAddr[1] == Base0 + 4);
    } else {
        CHECK(false);
    }
}

// The access operand (ScriptFile.h "The access operand"): a link index and a cell count, checked
// against the file's own table, the link's length and the file's StackDepth.
static void TestRefuseAccess() {
    Store S;
    ScrIo Io = MakeIo(S);

    S.Fields.push_back({0x00000101u, (uint16_t)DataType::Number, 4, true, {}});
    S.Fields.push_back({0x00000102u, (uint16_t)DataType::Vector, 12, true, {}});

    ScrLink One{};
    One.Block = 0;
    One.Field = 0x0101;
    One.Length = 4;
    ScrLink Three{};
    Three.Block = 0;
    Three.Field = 0x0102;
    Three.Length = 12;

    struct Case {
        const char *What;
        uint16_t OpWord;
        uint16_t Param;
        uint8_t Code;
        uint16_t Item;
    };
    const uint16_t ReadField = (uint16_t)((uint16_t)ScrOpReadField << 8);
    const uint16_t WriteField = (uint16_t)((uint16_t)ScrOpWriteField << 8);
    const Case Cases[] = {
        // A link the file does not declare.
        {"a read naming link 2 of 2", ReadField, ScrAccessOperand(2, 1), SCR_REFUSE_OPERAND, ScrAccessOperand(2, 1)},
        {"a count of 0", ReadField, ScrAccessOperand(0, 0), SCR_REFUSE_OPERAND, ScrAccessOperand(0, 0)},
        // A count past the link's own length.
        {"a count of 2 on a one-cell link", ReadField, ScrAccessOperand(0, 2), SCR_REFUSE_OPERAND, ScrAccessOperand(0, 2)},
        // The shapes that load: a 3-cell read fits StackDepth 6, and a write of the same link.
        {"a three-cell read", ReadField, ScrAccessOperand(1, 3), SCR_REFUSE_NONE, 0},
        {"a one-cell write", WriteField, ScrAccessOperand(0, 1), SCR_REFUSE_NONE, 0},
    };

    uint16_t FileId = 0x090;
    for (const Case &C : Cases) {
        Image I = Base();
        I.StackDepth = 6;
        I.Words = {C.OpWord, C.Param, 0x4600, 0};
        I.Links = {One, Three};
        S.Add(FileId, Build(I));
        ScrSlotTable One_ = Fresh();
        ScrResult R = ScrLoad(Io, One_, FileId, 0);
        if (R.Code != C.Code) std::printf("FAIL access case '%s': code %u, want %u\n", C.What, R.Code, C.Code);
        CHECK_EQ(R.Code, C.Code);
        CHECK_EQ(R.Item, C.Item);
        ScrUnload(Io, One_, 0);
        ++FileId;
    }

    // "count larger than the stack has room for", stated with the file's own StackDepth 2: a read
    // of two cells needs three, so the file cannot run what it asks for.
    Image Small = Base();
    Small.StackDepth = 2;
    Small.Words = {ReadField, ScrAccessOperand(0, 2), 0x4600, 0};
    Small.Links = {One};
    S.Add(0x0A1, Build(Small));
    ScrSlotTable One_ = Fresh();
    ScrResult R = ScrLoad(Io, One_, 0x0A1, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_OPERAND);
    CHECK_EQ(R.Item, ScrAccessOperand(0, 2));
    ScrUnload(Io, One_, 0);

    // A count EQUAL to StackDepth fits. The reference is the interpreter's own guard
    // (`StackTop + Cells > StackDepth`), which allows equality, and the owner's rule is "refuse at
    // compile when the field is BIGGER than SCRIPT_STACK_CELLS" - so a 32-cell field read at depth
    // 0 loads and runs.
    S.Fields.push_back({0x00000105u, (uint16_t)DataType::Vector, 128, true, {}});
    ScrLink Wide{};
    Wide.Block = 0;
    Wide.Field = 0x0105;
    Wide.Length = 128; // 32 cells
    Image Full = Base();
    Full.StackDepth = SCR_STACK_CELLS;
    Full.Words = {ReadField, ScrAccessOperand(0, SCR_STACK_CELLS), 0x4600, 0};
    Full.Links = {Wide};
    S.Add(0x0A2, Build(Full));
    ScrSlotTable FullT = Fresh();
    R = ScrLoad(Io, FullT, 0x0A2, 0);
    if (R.Code != SCR_REFUSE_NONE)
        std::printf("FAIL a count equal to StackDepth (%u): code %u\n", (unsigned)SCR_STACK_CELLS, R.Code);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    ScrUnload(Io, FullT, 0);

    // A WRITE binds a writable field: the read-only field's link is still READABLE, so a read of it
    // loads, and a write of it is code 12 with the LINK as the item (the alias is what is wrong, not
    // the count or the offset).
    S.Fields.push_back({0x00000104u, (uint16_t)DataType::Number, 4, false, {}});
    ScrLink Ro{};
    Ro.Block = 0;
    Ro.Field = 0x0104;
    Ro.Length = 4;
    Image RoRead = Base();
    RoRead.StackDepth = 2;
    RoRead.Words = {ReadField, ScrAccessOperand(0, 1), 0x4600, 0};
    RoRead.Links = {Ro};
    S.Add(0x0A3, Build(RoRead));
    ScrSlotTable RoT = Fresh();
    R = ScrLoad(Io, RoT, 0x0A3, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    ScrUnload(Io, RoT, 0);

    Image RoWrite = Base();
    RoWrite.StackDepth = 2;
    RoWrite.Words = {WriteField, ScrAccessOperand(0, 1), 0x4600, 0};
    RoWrite.Links = {Ro};
    S.Add(0x0A4, Build(RoWrite));
    ScrSlotTable RoW = Fresh();
    R = ScrLoad(Io, RoW, 0x0A4, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_BINDING);
    CHECK_EQ(R.Item, 0);
    ScrUnload(Io, RoW, 0);
}

// The fourth case the card asks for: a setup that differs in unrelated blocks loads and runs
// untouched. The same file, loaded against a registry with other blocks added, removed and changed,
// is the same load - the guard is the link's own block, field, offset and length.
static void TestUnrelatedRegistryLoads() {
    Store S;
    ScrIo Io = MakeIo(S);
    ScrSlotTable T = Fresh();

    S.Fields.push_back({0x00000101u, (uint16_t)DataType::Number, 4, true, {}});
    S.Fields.push_back({0x00020101u, (uint16_t)DataType::Text, 16, true, {}}); // never named by the file
    ScrLink Ok{};
    Ok.Block = 0;
    Ok.Field = 0x0101;
    Ok.Length = 4;
    Image I = Base();
    I.StackDepth = 4;
    I.Words = {0x8100, ScrAccessOperand(0, 1), 0x4600, 0}; // ReadField link 0, one cell
    I.Links = {Ok};
    S.Add(0x0A0, Build(I));
    ScrResult R = ScrLoad(Io, T, 0x0A0, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);

    // Another arrangement: the file's own block keeps its field (the address is the same shape), an
    // unrelated block is gone and another changed type. The load is the same.
    Store Other;
    Other.Fields.push_back({0x00000101u, (uint16_t)DataType::Number, 4, true, {}});
    Other.Fields.push_back({0x00020101u, (uint16_t)DataType::Index, 2, false, {}});
    ScrIo Io2 = MakeIo(Other);
    Other.Add(0x0A0, Build(I));
    ScrSlotTable T2 = Fresh();
    R = ScrLoad(Io2, T2, 0x0A0, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_NONE);
    if (R.Slot && R.Slot->Links) CHECK_EQ(R.Slot->Links[0].Block, 0);
    ScrUnload(Io2, T2, 0);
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
    CHECK_EQ(L.LinkCount, 0);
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

    // A library body carries no binding table, so it can reach no block: an access in one names a
    // record that does not exist and is refused with the operand, whatever record it names.
    Image LibAccess;
    LibAccess.Properties = SCR_PROP_ENCODING | SCR_PROP_FUNCTION_LIBRARY;
    LibAccess.CellCount = 4;
    LibAccess.LocalCellCount = 4;
    LibAccess.StackDepth = 3;
    LibAccess.Words = {0x8100, ScrAccessOperand(0, 1), 0x4600, 0}; // ReadField record 0, one cell
    S.Add(0x029, Build(LibAccess));
    Image M1 = Main;
    M1.Libraries = {0x029};
    S.Add(0x019, Build(M1));
    ScrSlotTable T2 = Fresh();
    R = ScrLoad(Io, T2, 0x019, 0);
    CHECK_EQ(R.Code, SCR_REFUSE_OPERAND);
    CHECK_EQ(R.Item, ScrAccessOperand(0, 1));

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
    S.Add(0x02A, Build(LibCalls));
    Image M6 = Main;
    M6.Libraries = {0x02A};
    S.Add(0x01A, Build(M6));
    R = ScrLoad(Io, T, 0x01A, 7);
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
    ScrLink B{};
    B.Block = 0;
    B.Field = 0x0101;
    B.Length = 4;
    WithBind.Links = {B};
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
    static_assert(sizeof(ScrLink) == SCR_LINK_DESC_SIZE, "a link description is 8 bytes");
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
        CHECK_EQ(P.DescriptionOffset, 76); // a link is 8 B
        CHECK_EQ(P.End, 83);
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
        CHECK_EQ(P.DescriptionOffset, 72); // a link is 8 B, not the copy model's 12
        CHECK_EQ(P.End, 79);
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
    TestRefuseLink();
    TestRefuseAccess();
    TestUnrelatedRegistryLoads();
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
