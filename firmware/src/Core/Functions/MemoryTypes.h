#pragma once

#include <cstdint>
#include <cstring>
#include <cstddef>
#include "Core/Types/Enums.h"

#define BLOCK_NAME_LEN 16

// Copies a block name into a fixed BLOCK_NAME_LEN field (Docs/Services/Register.md "Dynamic
// Block Table": Name is 16 chars). A shorter name is null-padded (B10).
static inline void SetBlockName(char *Dst, const char *Src, uint16_t Len) {
    if (Len > BLOCK_NAME_LEN) Len = BLOCK_NAME_LEN;
    if (Len && Src) memcpy(Dst, Src, Len);
    if (Len < BLOCK_NAME_LEN) memset(Dst + Len, 0x00, (size_t)(BLOCK_NAME_LEN - Len));
}

// Combines a field index and a key into the 16-bit Field&Key sort key.
constexpr uint16_t MakeFieldKey(uint8_t Field, uint8_t Key) { return (uint16_t)(((uint16_t)Field << 8) | Key); }
constexpr uint8_t FieldOf(uint16_t FieldKey) { return (uint8_t)(FieldKey >> 8); }

// The descriptor (Docs/Services/Register.md "Map entry"): Type(16) | Size(8) | Flags(8).
// One type, internal and on the wire. The key is not part of it - it travels in the request's /
// reply's BlockInfo, or in a table entry's Field&Key.
struct ValueInfo
{
    uint16_t Type;
    uint8_t Size;  // value length in bytes
    uint8_t Flags;
};

// The passive flags, in the doc's table order.
enum ValueFlags : uint8_t
{
    ValueReadOnly   = 0x01,
    ValuePersistent = 0x02,
    ValueTrigger    = 0x04,
};

// The value's type code, whole. `Info.Type` is a uint16_t and nothing else lives in it: the code
// itself carries a container's shape (ValueTypeCode, Core/Types/Enums.h), so masking it to 10 bits
// would flatten a 0x1000 dictionary marker into 0x000 and a 0x0212 matrix into 0x012.
inline uint16_t ValueInfoType(const ValueInfo &Info) { return Info.Type; }
inline uint16_t ValueInfoType(uint16_t Type) { return Type; }
inline bool ValueIsReadOnly(const ValueInfo &Info)   { return (Info.Flags & ValueReadOnly) != 0; }
inline bool ValueIsPersistent(const ValueInfo &Info) { return (Info.Flags & ValuePersistent) != 0; }

// ===== The shape predicate ==================================================
//
// A shaped value's dimensions come from its TYPE (ValueTypeCode), and `Size` is the byte length
// that must agree with them: a vector of n Numbers is 4n bytes, a matrix of r x c is 4rc. The
// result names WHICH case it was, so a caller can refuse a disagreement by name instead of
// guessing at the bytes it was handed:
//
//   Scalar        not a shaped type (any 0x0000-0x00FF type, a dictionary marker) - no shape
//   Vector        0x0100 | n, Size == 4n
//   Matrix        0x0200 | shape, Size == 4rc
//   BadShape      a shaped family code that states no shape at all: the bare VECTOR base 0x0100,
//                 which names no count, or a matrix shape whose cells cannot be expressed in the
//                 8-bit Size at all (> 63 cells). The bare MATRIX base is not this - 0x0200 is a
//                 real 1x1, Matrix at Size 4 and SizeMismatch at every other Size.
//   SizeMismatch  the shape and Size disagree: 0x0212 with Size 20, 0x0104 with Size 12
//
// The last two are refusals: a caller that reads the value anyway would read cells that are not
// there (or miss cells that are). ValueShapeStatusName is the name a refusal is reported with.
enum class ValueShapeStatus : uint8_t
{
    Scalar       = 0,
    Vector       = 1,
    Matrix       = 2,
    BadShape     = 3,
    SizeMismatch = 4,
};

struct ValueShape
{
    uint8_t Elements = 0; // vector: n; matrix: rows * cols
    uint8_t Rows = 0;
    uint8_t Cols = 0;
};

inline const char *ValueShapeStatusName(ValueShapeStatus Status)
{
    switch (Status)
    {
        case ValueShapeStatus::Scalar:       return "scalar";
        case ValueShapeStatus::Vector:       return "vector";
        case ValueShapeStatus::Matrix:       return "matrix";
        case ValueShapeStatus::BadShape:     return "bad shape";
        case ValueShapeStatus::SizeMismatch: return "size mismatch";
    }
    return "?";
}

// Given a type code and a byte length, says what the value is and (for a container) its shape.
// `Out` is written only when the value IS a well-formed container.
inline ValueShapeStatus ValueShapeOf(uint16_t Type, uint8_t Size, ValueShape *Out = nullptr)
{
    if (ValueTypeCode::IsVector(Type))
    {
        const uint8_t Count = ValueTypeCode::Elements(Type);
        if (Count == 0) return ValueShapeStatus::BadShape;              // the bare base: no shape
        if ((uint16_t)Count * 4u != (uint16_t)Size) return ValueShapeStatus::SizeMismatch;
        if (Out) { Out->Elements = Count; Out->Rows = 1; Out->Cols = Count; }
        return ValueShapeStatus::Vector;
    }
    if (ValueTypeCode::IsMatrix(Type))
    {
        const uint8_t Rows = ValueTypeCode::Rows(Type);
        const uint8_t Cols = ValueTypeCode::Cols(Type);
        const uint16_t Cells = (uint16_t)Rows * (uint16_t)Cols;
        // Size is one byte, so a shape over 63 cells can never be stated: a 16x16 panel matrix is
        // 1024 B. That is BadShape, not a mismatch - no Size could ever satisfy it.
        if (Cells * 4u > 255u) return ValueShapeStatus::BadShape;
        if (Cells * 4u != (uint16_t)Size) return ValueShapeStatus::SizeMismatch;
        if (Out) { Out->Elements = (uint8_t)Cells; Out->Rows = Rows; Out->Cols = Cols; }
        return ValueShapeStatus::Matrix;
    }
    return ValueShapeStatus::Scalar;
}

// The same question about a whole descriptor, as a yes/no: a shaped type whose Size disagrees (or
// that names no shape) is NOT ok. A scalar row is always ok - it has no shape to disagree with.
inline bool ValueShapeConsistent(const ValueInfo &Info)
{
    const ValueShapeStatus Status = ValueShapeOf(Info.Type, Info.Size);
    return Status == ValueShapeStatus::Scalar || Status == ValueShapeStatus::Vector ||
           Status == ValueShapeStatus::Matrix;
}

// The NAME a descriptor is refused with, or nullptr when it is fine. Callers that can log say WHY a
// value did not land (the register's write path); the block itself refuses it either way.
inline const char *ValueShapeRefusal(const ValueInfo &Info)
{
    const ValueShapeStatus Status = ValueShapeOf(Info.Type, Info.Size);
    if (Status == ValueShapeStatus::BadShape || Status == ValueShapeStatus::SizeMismatch)
        return ValueShapeStatusName(Status);
    return nullptr;
}

// Whether a value of `Len` bytes may be applied to a target at all.
//
// A zero-length value is not a value. Storing one sets the entry's Size to 0, and a size-0 entry
// resolves to no data (GetKey/DynamicBlockDescriptor hands back DataPtr = nullptr), so every later
// update to that field is dropped as unresolvable and the target stays dead until a write that
// carries a size again comes along. Measured on the rig (bambi Dynamic.0 field 6): one register
// write carrying Size 0 took its meta from 04000100 to 04000000, and a real 1-byte value pushed
// afterwards on the subscription row renewed the row's lease while the field never changed. Every
// value write is therefore gated on this: refuse a 0-length value and leave the target as it was.
static inline bool ValueUpdateApplicable(uint8_t Len) { return Len != 0; }

// Dictionary marker rows. A render part (a Geometry or Texture dictionary) lives at a field whose
// key-0 row carries the dictionary's TYPE and NO value of its own (Blocks/Render.h
// GeometryKey::Dictionary / TextureKey::Dictionary); Docs/Data Formats.md adds the generic 0x0100
// UnknownKeyed. The renderer reads that row alone to classify the field (Blocks/Vysi1Render.h:
// ValueInfoType(GetKey(Field, 0).Meta.Type)), so a field appended to a live block by a host write is
// invisible until such a row can be CREATED - and the zero-length gate above refuses every empty
// write, which is why a setup restore could not append a renderable part.
static inline bool ValueIsDictionaryType(uint16_t Type) {
    switch (ValueInfoType(Type)) {
    case (uint16_t)DataType::UnknownKeyed:
    case (uint16_t)DataType::Geometry:
    case (uint16_t)DataType::Texture:
        return true;
    default:
        return false;
    }
}

// Whether an EMPTY write (no value bytes) may stand as a marker create: only for a dictionary type,
// and only where it does not take bytes away. A row that already holds value bytes is a value row
// whatever its declared type, and zeroing it is exactly the poisoning case ValueUpdateApplicable
// guards; a marker row (Size 0) may be re-sent, so a restore is idempotent.
static inline bool ValueMarkerCreatable(uint16_t Type, bool Exists, uint8_t StoredSize) {
    return ValueIsDictionaryType(Type) && !(Exists && StoredSize != 0);
}

// Whether a row's value can be read out at all - the read side of the line above.
//
// A row with no bytes is a register row that has nothing behind it: a dynamic entry can exist with
// no value (GetKey hands it back with DataPtr = nullptr and Meta.Size = 0), and a stored/recalled
// table can still carry that shape. Copying such a row out as a 0-length value of its own type is
// what makes a read of it fail somewhere else - the script's assignment then finds a Number too
// short to decode and reports a *type* problem, when the row is simply empty. Every copy-out that
// feeds a reader asks this first, so an empty row is a failed access (the register's own result
// code), never an empty value.
//
// Only a size of exactly 0 is refused: a short but non-empty row stays readable, so a genuine
// decode/type complaint about its contents is still reported as one.
static inline bool ValueReadable(const ValueInfo &Info) { return Info.Size != 0; }

// Staging width for a Text/Name/Filename value that arrives SHORTER than its field: it is null-padded
// to the field's width through this stack buffer before a trigger sees it, because a trigger is
// handed the field-shaped value (the BLE Settings passkey and Display name both depend on that).
//
// Sized per target: 64 on the cores (the longest Text field any block declares is the WiFi Settings
// password, 64 bytes), 32 on SCALAR_ONLY targets - the DAS runs on a 2 KB part whose stack is
// hand-fitted to the static-RAM gap, and its largest Text field is 16 bytes. A field wider than this
// is still written correctly when the value arrives at full width; only a SHORTENED write to such a
// field is refused rather than padded.
#ifdef SCALAR_ONLY
#define VALUE_PAD_MAX 32
#else
#define VALUE_PAD_MAX 64
#endif

struct FieldResult
{
    ValueInfo Descriptor = { (uint16_t)DataType::None, 0, 0 };
    void *Data = nullptr;
};

struct StaticBlockDescriptor;

typedef bool (*FieldTrigger)(const StaticBlockDescriptor &Block, uint16_t Index, const void *Data, uint16_t Length);

// 1. The Schema (All members are const)
//
// Docs/Services/Register.md "Static Block Type Table": a literal table of entries
// (Field&Key + MemoryOffset + ValueInfo) plus a literal trigger table (Field&Key + function
// pointer) that holds only the fields that actually have a trigger.
struct BlockEntry
{
    uint16_t FieldKey; // (field << 8) | key
    uint16_t Offset;   // byte offset within the value space the field's Persistent flag selects
    ValueInfo Info;
};

struct BlockTrigger
{
    uint16_t FieldKey;
    FieldTrigger Fn;
};

struct BlockSchema
{
    const BlockEntry *const Entries;
    const uint16_t EntryCount;
    const BlockTrigger *const Triggers; // nullptr when the block has no triggers
    const uint16_t TriggerCount;
    const BlockType Type;
};

struct StaticBlockDescriptor
{
    // Pointers into the board's two flat spaces (Docs/Services/Register.md "System + Static
    // memory blocks"): the persistent space (settings, mirrored 1:1 to .SV) and the volatile
    // space. An entry's offset is a byte offset from whichever pointer the field's
    // Persistent flag selects.
    void* const VolatileData;
    void* const PersistentData;
    const BlockSchema* const Schema;
    const char *const Name;
    // Computed-field getter (the System block): returns the field's value pointer, or nullptr
    // to fall back to the storage path (so the persistent Name/NetID keep their real storage).
    void* (*const VirtualGet)(uint16_t Field, uint8_t Key) = nullptr;

    const void* Base(const ValueInfo &Info) const {
        return ValueIsPersistent(Info) ? PersistentData : VolatileData;
    }

    const BlockEntry* FindEntry(uint16_t Field, uint8_t Key) const {
        // Static single-key fields are addressed with key 0xFF by the app; normalise it to the
        // entries' key 0. Multi-key blocks (e.g. the System block) match their exact key.
        const uint16_t Fk = MakeFieldKey(Field, Key == 0xFF ? 0 : Key);
        for (uint16_t i = 0; i < Schema->EntryCount; i++)
            if (Schema->Entries[i].FieldKey == Fk) return &Schema->Entries[i];
        return nullptr;
    }

    FieldTrigger FindTrigger(uint16_t Field, uint8_t Key) const {
        const uint16_t Fk = MakeFieldKey(Field, Key == 0xFF ? 0 : Key);
        for (uint16_t i = 0; i < Schema->TriggerCount; i++)
            if (Schema->Triggers[i].FieldKey == Fk) return Schema->Triggers[i].Fn;
        return nullptr;
    }

    // Unified entry retrieval by (field, key) (linear over the literal table).
    FieldResult Get(uint16_t Field, uint8_t Key) const {
        const BlockEntry *Entry = FindEntry(Field, Key);
        if (!Entry) return FieldResult{};
        FieldResult Output;
        Output.Descriptor = Entry->Info;
        if (VirtualGet) {
            void *Ptr = VirtualGet(Field, Key);
            if (Ptr) { Output.Data = Ptr; return Output; }
        }
        Output.Data = const_cast<uint8_t*>(static_cast<const uint8_t*>(Base(Entry->Info))) + Entry->Offset;
        return Output;
    }

    // Unified setter interface. `desc` is the request's ValueInfo (type + flags).
    bool Set(uint16_t Field, uint8_t Key, const void* Input, uint16_t Length, const ValueInfo &Desc) const {
        FieldResult Result = Get(Field, Key);

        if (!Result.Data)
            return false;

        if (ValueIsReadOnly(Result.Descriptor))
            return false;

        if (ValueInfoType(Result.Descriptor) != ValueInfoType(Desc))
            return false;

        uint8_t PadBuf[VALUE_PAD_MAX];
        const void *Data = Input;
        uint16_t DataLen = Length;
        uint16_t FieldType = ValueInfoType(Result.Descriptor);
        // String/Filename fields are null-padded up to their declared size when a shorter
        // value is written, and clamped to it when a longer one is (filenames are fixed
        // 8-char records; the System Name is a fixed 16).
        // Text/Name/Filename are fixed-size character fields (Docs/Services/Register.md).
        if (FieldType == (uint16_t)DataType::Text || FieldType == (uint16_t)DataType::Name ||
            FieldType == (uint16_t)DataType::Filename)
        {
            if (Length < Result.Descriptor.Size)
            {
                // A value larger than the local staging buffer cannot be null-padded without
                // reading past the caller's `Length`-byte source; reject it instead.
                if (Result.Descriptor.Size > sizeof(PadBuf))
                    return false;
                memset(PadBuf, 0x00, sizeof(PadBuf));
                memcpy(PadBuf, Input, Length);
                Data = PadBuf;
                DataLen = Result.Descriptor.Size;
            }
            else if (Length > Result.Descriptor.Size)
            {
                DataLen = Result.Descriptor.Size; // clamp; memcpy copies Size bytes anyway
            }
        }
        else if (Length != Result.Descriptor.Size)
        {
            return false;
        }

        const FieldTrigger Fn = FindTrigger(Field, Key);
        if (Fn != nullptr)
            return Fn(*this, Field, Data, DataLen);

        memcpy(Result.Data, Data, Result.Descriptor.Size);
        return true;
    }
};

extern const StaticBlockDescriptor StaticBlockRegistry[];
extern const size_t StaticBlockNum;
