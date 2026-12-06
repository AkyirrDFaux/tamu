// Host-side test for the dynamic block's three files (card t_4d44fe39).
//
// The names leave the block table: `.DT_` is the table alone, a `.DN_` carries the names for the
// APP (the firmware never reads it), and all three files carry the table's hash (CRC-32 over the
// entry bytes - Field&Key u16, MemoryOffset u16, ValueInfo u32), so a set that belongs to another
// revision of the table is DETECTED instead of being misread at shifted offsets.
//
// What this test drives is the real code: Core/Functions/MemoryDynamic.h's SaveDynamicBlockFiles /
// LoadDynamicBlockFiles over the real StorageBlockFS on a fake NOR flash, with the block model
// (Core/Functions/MemoryBlocks.h) unmodified. The device-layer symbols those headers only reference
// (DeviceStatus, TxFrame, DispatchPacket, TimeFromBoot, DeviceLog) are stubbed, DeviceLog printing
// the line it was handed - the refusal the card asks to quote is the firmware's own text.
//
// The scenes, in order:
//   A. a two-entry block is saved: the .DT_/.DV_ bytes are printed as written, the .DN_ bytes are
//      built to the documented layout (that file is the app's), and the SAME hash appears in all
//      three (the hash is also checked against an independent bitwise CRC-32 in this file, so the
//      two implementations cannot agree by copying);
//   B. that pair loads back into a fresh descriptor - the round trip;
//   C. a value space from an OLDER table revision (a real one: the block was saved, edited and
//      saved again, and the first save's .DV_ is put back) is REFUSED: the block loads and stays
//      usable, its persistent space is zeroed, and the line says why;
//   D. a v1 file pair (name in the table, raw .DV_, no hash) is NOT this format: it does not load,
//      it is refused by name, nothing is rewritten on the load, and the app rebuilds that table
//      when the setup is next written (shown: the rebuilt block's save writes the hashed form);
//   E. a block's removal takes all three files with it.
#include <cstdint>
#include <cstdio>
#include <cstdarg>
#include <cstring>

#include "Core/Types/Enums.h"
#include "Blocks/DeviceInfo.h"
#include "Core/Functions/Packet.h"

// ---- The device-layer symbols the memory/storage headers reference. ----
DeviceStatusStruct DeviceStatus;
PacketFrame TxFrame;
void DispatchPacket(const PacketFrame &) {}
uint32_t TimeFromBoot() { return 0; }

// Every line the firmware logs, in order: the card's refusal is quoted from here.
static const int MaxLogLines = 16;
static char LogLines[MaxLogLines][256];
static int LogCount = 0;
void DeviceLog(const char *Tag, const char *Fmt, ...)
{
    char Body[224];
    va_list Args;
    va_start(Args, Fmt);
    vsnprintf(Body, sizeof(Body), Fmt, Args);
    va_end(Args);
    if (LogCount < MaxLogLines)
        std::snprintf(LogLines[LogCount], sizeof(LogLines[0]), "%s: %s", Tag, Body);
    LogCount++;
    std::printf("  log: %s: %s\n", Tag, Body);
}

#include "Core/Functions/MemoryBackup.h" // the backup read/write trio + Storage
#include "Core/Functions/MemoryBlocks.h"
#include "Core/Functions/MemoryDynamic.h"

#include "fake_flash.h"

#include "check.h"

static const uint16_t Slot = 0x02; // the rig's .DT_02: a block index in the file name

static const ValueInfo EnumPersistent = { (uint16_t)DataType::Enum, 1, ValuePersistent };
static const ValueInfo ColourPersistent = { (uint16_t)DataType::Colour, 4, ValuePersistent };
static const ValueInfo Enum2Persistent = { (uint16_t)DataType::Enum, 2, ValuePersistent };

// An independent CRC-32 (reflected ISO-HDLC, poly 0xEDB88320, init/final XOR) - deliberately a
// second implementation, so "the firmware's hash is this table's identity" is not proved by the
// firmware's own arithmetic agreeing with itself.
static uint32_t RefCrc32(const uint8_t *Data, uint32_t Len)
{
    uint32_t Crc = 0xFFFFFFFFu;
    while (Len--)
    {
        Crc ^= *Data++;
        for (int Bit = 0; Bit < 8; Bit++)
            Crc = (Crc >> 1) ^ ((Crc & 1u) ? 0xEDB88320u : 0u);
    }
    return Crc ^ 0xFFFFFFFFu;
}

// The table's entry bytes as they are stored: FieldKey u16 | MemoryOffset u16 | ValueInfo u32.
static uint16_t EntryBytes(const DynamicBlockDescriptor &Block, uint8_t *Out)
{
    uint16_t Pos = 0;
    for (uint16_t i = 0; i < Block.EntryCount; i++)
    {
        memcpy(Out + Pos, &Block.Table[i].FieldKey, 2);
        memcpy(Out + Pos + 2, &Block.Table[i].MemoryOffset, 2);
        memcpy(Out + Pos + 4, &Block.Table[i].Info, sizeof(ValueInfo));
        Pos += DYNAMIC_ENTRY_SIZE;
    }
    return Pos;
}

// The APP's `.DN_` file, built here to the documented layout: tableHash u32, then
// (entryCount + 1) * 16 B positional names - [0] the block's, then one per table entry.
static uint16_t BuildNamesFile(uint8_t *Out, uint16_t EntryCount, uint32_t TableHash,
                               const char *const *Names)
{
    memcpy(Out, &TableHash, 4);
    uint16_t Pos = DYNAMIC_NAMES_HEADER;
    for (uint16_t i = 0; i <= EntryCount; i++)
    {
        memset(Out + Pos, 0, BLOCK_NAME_LEN);
        if (Names[i])
        {
            uint16_t Len = (uint16_t)strlen(Names[i]);
            if (Len > BLOCK_NAME_LEN) Len = BLOCK_NAME_LEN;
            memcpy(Out + Pos, Names[i], Len);
        }
        Pos += BLOCK_NAME_LEN;
    }
    return Pos;
}

static void ShowBytes(const char *What, const uint8_t *Data, uint16_t Len)
{
    std::printf("  %s (%u B):", What, (unsigned)Len);
    for (uint16_t i = 0; i < Len; i++)
        std::printf("%s%02X", (i % 8 == 0) ? "\n    " : " ", Data[i]);
    std::printf("\n");
}

static uint32_t TableHashOf(const DynamicBlockDescriptor &Block)
{
    uint8_t Entries[256];
    uint16_t Len = EntryBytes(Block, Entries);
    return RefCrc32(Entries, Len);
}

static uint16_t ReadFileNamed(uint16_t Idx, char Kind, uint8_t *Out, uint16_t Cap)
{
    char Name[8];
    HexIndexName(Kind, Idx, Name);
    return ReadBackupFile(Name, Out, Cap);
}

static bool WriteFileNamed(uint16_t Idx, char Kind, const uint8_t *Data, uint16_t Len)
{
    char Name[8];
    HexIndexName(Kind, Idx, Name);
    return WriteBackupFile(Name, Data, Len);
}

static bool ContainsBytes(const uint8_t *Data, uint16_t Len, const char *Needle, uint16_t NeedleLen)
{
    if (NeedleLen == 0 || Len < NeedleLen) return false;
    for (uint16_t i = 0; i + NeedleLen <= Len; i++)
        if (memcmp(Data + i, Needle, NeedleLen) == 0) return true;
    return false;
}

static bool FileExistsNamed(uint16_t Idx, char Kind)
{
    char Name[8];
    HexIndexName(Kind, Idx, Name);
    return Storage.FileExists(Name) != 0xFFFFFFFF;
}

// Builds the two-entry block this test works with, through the block's own API (not by filling the
// table by hand), so the offsets and the value spaces are the ones a live write produces.
static DynamicBlockDescriptor *BuildBlock(uint16_t Idx)
{
    DynamicBlockDescriptor *Block = CreateDynamicBlock(Idx);
    if (!Block) return nullptr;
    const uint8_t Enum = 7;
    const uint32_t Colour = 0x11223344u;
    if (!Block->SetEntry(1, 0, &Enum, 1, EnumPersistent)) return nullptr;
    if (!Block->SetEntry(2, 0, &Colour, 4, ColourPersistent)) return nullptr;
    return Block;
}

int main()
{
    Storage.Init();
    CHECK(Storage.FileTableOffset != 0);
    std::printf("  store: %u B flash, %u B blocks\n", (unsigned)STORAGE_FLASH_SIZE,
                (unsigned)STORAGE_BLOCK_SIZE);

    // ---------------- A. the three layouts, with a worked example ----------------
    std::printf("\n--- A. a two-entry block saved: DT, DV, and the app's DN ---\n");
    DynamicBlockDescriptor *Block = BuildBlock(Slot);
    CHECK(Block != nullptr);
    if (!Block) return 1;
    CHECK_EQ(Block->EntryCount, 2);
    const uint32_t Hash = TableHashOf(*Block);
    std::printf("  table hash (independent CRC-32 over %u entry bytes) = 0x%08lX\n",
                (unsigned)(Block->EntryCount * DYNAMIC_ENTRY_SIZE), (unsigned long)Hash);
    std::printf("  DV payload (persistent space, %u B): ", (unsigned)Block->PersistentLen);
    for (uint16_t i = 0; i < Block->PersistentLen; i++)
        std::printf("%02X ", Block->PersistentData[i]);
    std::printf("\n");
    CHECK(SaveDynamicBlockFiles(*Block, Slot));

    uint8_t DtBuf[MEMORY_BACKUP_CAP], DvBuf[MEMORY_BACKUP_CAP];
    uint16_t DtLen = ReadFileNamed(Slot, 'T', DtBuf, sizeof(DtBuf));
    uint16_t DvLen = ReadFileNamed(Slot, 'V', DvBuf, sizeof(DvBuf));
    ShowBytes(".DT_02", DtBuf, DtLen);
    ShowBytes(".DV_02", DvBuf, DvLen);

    // .DT_: entryCount 2 | tableHash | 2 entries of 8 B = 22 B.
    CHECK_EQ(DtLen, DYNAMIC_TABLE_HEADER + 2 * DYNAMIC_ENTRY_SIZE);
    uint16_t DtCount = 0;
    uint32_t DtHash = 0;
    memcpy(&DtCount, DtBuf, 2);
    memcpy(&DtHash, DtBuf + 2, 4);
    CHECK_EQ(DtCount, 2);
    CHECK_EQ(DtHash, Hash);
    CHECK_EQ(DtHash, (uint32_t)RefCrc32(DtBuf + DYNAMIC_TABLE_HEADER, 2 * DYNAMIC_ENTRY_SIZE));

    // .DV_: tableHash | bytes - the SAME hash as the table's, and the file's length is the length.
    CHECK_EQ(DvLen, DYNAMIC_VALUES_HEADER + Block->PersistentLen);
    uint32_t DvHash = 0;
    memcpy(&DvHash, DvBuf, 4);
    CHECK_EQ(DvHash, Hash); // the value space states which table it belongs to
    CHECK_EQ(memcmp(DvBuf + DYNAMIC_VALUES_HEADER, Block->PersistentData, Block->PersistentLen), 0);

    // .DN_: the app's file - same hash, positional names, 16 B each.
    const char *Names[3] = { "Env Sensor", "Temperature", "Colour" };
    uint8_t DnBuf[256];
    uint16_t DnLen = BuildNamesFile(DnBuf, 2, Hash, Names);
    ShowBytes(".DN_02 (the app's file, built to the documented layout)", DnBuf, DnLen);
    CHECK_EQ(DnLen, DYNAMIC_NAMES_HEADER + 3 * BLOCK_NAME_LEN);
    uint32_t DnHash = 0;
    memcpy(&DnHash, DnBuf, 4);
    CHECK_EQ(DnHash, Hash);                                        // the same hash in all three
    CHECK_EQ(memcmp(DnBuf + DYNAMIC_NAMES_HEADER, "Env Sensor", 10), 0); // [0] is the block's name
    CHECK_EQ(DnBuf[DYNAMIC_NAMES_HEADER + BLOCK_NAME_LEN - 1], 0);       // NUL padded
    // The escape hatch the card names: a names file for ANOTHER table revision is a different hash,
    // which is exactly what the app compares to fall back to `Field k Key n` labels.
    CHECK(BuildNamesFile(DnBuf, 2, Hash ^ 1u, Names) == DnLen);
    uint32_t OtherDnHash = 0;
    memcpy(&OtherDnHash, DnBuf, 4);
    CHECK(OtherDnHash != Hash);

    // ---------------- B. it loads back - the round trip ----------------
    std::printf("\n--- B. the pair loads back into a fresh descriptor ---\n");
    DynamicBlockDescriptor Loaded;
    CHECK(LoadDynamicBlockFiles(Loaded, Slot));
    CHECK_EQ(Loaded.EntryCount, 2);
    CHECK(Loaded.Present);
    CHECK_EQ(Loaded.GetKey(1, 0).Meta.Size, 1);
    CHECK_EQ(Loaded.GetKeyValue<uint8_t>(1, 0, DataType::Enum, 0xFF), 7);
    CHECK_EQ(Loaded.GetKeyValue<uint32_t>(2, 0, DataType::Colour, 0), 0x11223344u);
    Loaded.Release();

    // ---------------- C. a value space from an OLDER table is refused ----------------
    std::printf("\n--- C. a .DV_ from another table revision ---\n");
    uint8_t OlderDv[MEMORY_BACKUP_CAP];
    const uint16_t OlderDvLen = DvLen;
    memcpy(OlderDv, DvBuf, DvLen); // the first table's value space (hash of table A)
    // The table changes: entry 2/0 goes, entry 3/0 (a 2-byte Enum) arrives - a different identity.
    CHECK(Block->DeleteEntry(2, 0));
    const uint16_t Two = 0x1234;
    CHECK(Block->SetEntry(3, 0, &Two, 2, Enum2Persistent));
    CHECK(TableHashOf(*Block) != Hash);
    CHECK(SaveDynamicBlockFiles(*Block, Slot)); // DT(table B) + DV(table B)
    // Put the OLDER value space back beside the new table: the shifted-offset hazard the card names.
    CHECK(WriteFileNamed(Slot, 'V', OlderDv, OlderDvLen));
    LogCount = 0;
    DynamicBlockDescriptor Refused;
    CHECK(LoadDynamicBlockFiles(Refused, Slot)); // the block still loads...
    CHECK(Refused.Present);
    CHECK_EQ(Refused.EntryCount, 2); // ...with the CURRENT table
    CHECK_EQ(Refused.GetKeyValue<uint8_t>(1, 0, DataType::Enum, 0xFF), 0); // values zeroed
    CHECK_EQ(Refused.GetKeyValue<uint16_t>(3, 0, DataType::Enum, 0xFFFF), 0);
    CHECK(LogCount >= 1);
    CHECK(strstr(LogLines[0], "DV refused") != nullptr);
    CHECK(strstr(LogLines[0], "another table's") != nullptr);
    // ...and it is usable: a write lands, reads back, and saves again.
    const uint16_t Rewritten = 0x4321;
    CHECK(Refused.SetEntry(3, 0, &Rewritten, 2, Enum2Persistent));
    CHECK_EQ(Refused.GetKeyValue<uint16_t>(3, 0, DataType::Enum, 0), 0x4321);
    Refused.Release();

    // ---------------- D. a v1 pair (a name in the table, no hash) is not this format ----------
    std::printf("\n--- D. a v1 .DT_/.DV_ pair (name in the table, no hash) ---\n");
    {
        uint8_t V1Table[64];
        memset(V1Table, 0, sizeof(V1Table));
        memcpy(V1Table, "Legacy", 6); // Name, 16 B NUL-padded
        const uint16_t Count = 2;
        const uint16_t Reserved = 0;
        uint16_t Pos = BLOCK_NAME_LEN;
        memcpy(V1Table + Pos, &Count, 2); Pos += 2;
        memcpy(V1Table + Pos, &Reserved, 2); Pos += 2;
        const uint16_t Fk1 = MakeFieldKey(1, 0), Off1 = 0;
        const ValueInfo Info1 = EnumPersistent;
        const uint16_t Fk2 = MakeFieldKey(2, 0), Off2 = 4;
        const ValueInfo Info2 = ColourPersistent;
        memcpy(V1Table + Pos, &Fk1, 2); memcpy(V1Table + Pos + 2, &Off1, 2);
        memcpy(V1Table + Pos + 4, &Info1, 4); Pos += DYNAMIC_ENTRY_SIZE;
        memcpy(V1Table + Pos, &Fk2, 2); memcpy(V1Table + Pos + 2, &Off2, 2);
        memcpy(V1Table + Pos + 4, &Info2, 4); Pos += DYNAMIC_ENTRY_SIZE;
        ShowBytes("v1 .DT_02 (name | count | reserved | entries)", V1Table, Pos);

        const uint8_t V1Values[8] = { 0x09, 0x00, 0x00, 0x00, 0xAA, 0xBB, 0xCC, 0xDD };
        ShowBytes("v1 .DV_02 (raw bytes, no header)", V1Values, sizeof(V1Values));
        CHECK(WriteFileNamed(Slot, 'T', V1Table, Pos));
        CHECK(WriteFileNamed(Slot, 'V', V1Values, sizeof(V1Values)));

        // The first u16 of a v1 table is the first two characters of its name - 'L','e' - and its
        // length is name + count + entries: neither matches `entryCount | tableHash | entries`.
        uint16_t FirstWord = 0;
        memcpy(&FirstWord, V1Table, 2);
        std::printf("  v1 first u16 = 0x%04X ('%c%c'), and %u B is not 6 + n*8\n",
                    (unsigned)FirstWord, V1Table[0], V1Table[1], (unsigned)Pos);
        CHECK((uint32_t)DYNAMIC_TABLE_HEADER + (uint32_t)FirstWord * DYNAMIC_ENTRY_SIZE != Pos);

        // So it does not load, and it is refused by name rather than guessed at.
        LogCount = 0;
        DynamicBlockDescriptor Old;
        CHECK(!LoadDynamicBlockFiles(Old, Slot));
        CHECK(LogCount >= 1);
        CHECK(strstr(LogLines[0], "not a hashed table") != nullptr);
        // The load rewrote NOTHING: both files are byte-identical to what was written above.
        uint8_t Before[256];
        uint16_t BeforeLen = ReadFileNamed(Slot, 'T', Before, sizeof(Before));
        CHECK_EQ(BeforeLen, Pos);
        CHECK_EQ(memcmp(Before, V1Table, Pos), 0);
        BeforeLen = ReadFileNamed(Slot, 'V', Before, sizeof(Before));
        CHECK_EQ(BeforeLen, sizeof(V1Values));
        CHECK_EQ(memcmp(Before, V1Values, sizeof(V1Values)), 0);

        // The app rebuilds that table when the setup is next written: the rebuilt block's first
        // save replaces both files with the hash-carrying form (and the v1 name does not survive).
        DynamicBlockDescriptor Rebuilt;
        const uint8_t REnum = 7;
        const uint32_t RColour = 0x11223344u;
        CHECK(Rebuilt.SetEntry(1, 0, &REnum, 1, EnumPersistent));
        CHECK(Rebuilt.SetEntry(2, 0, &RColour, 4, ColourPersistent));
        CHECK(SaveDynamicBlockFiles(Rebuilt, Slot));
        uint8_t After[256];
        uint16_t AfterLen = ReadFileNamed(Slot, 'T', After, sizeof(After));
        ShowBytes("rebuild -> .DT_02 (hashed)", After, AfterLen);
        CHECK_EQ(AfterLen, DYNAMIC_TABLE_HEADER + 2 * DYNAMIC_ENTRY_SIZE);
        uint16_t Entries = 0;
        uint32_t Hash2 = 0;
        memcpy(&Entries, After, 2);
        memcpy(&Hash2, After + 2, 4);
        CHECK_EQ(Entries, 2);
        CHECK_EQ(Hash2, (uint32_t)RefCrc32(After + DYNAMIC_TABLE_HEADER, 2 * DYNAMIC_ENTRY_SIZE));
        CHECK(!ContainsBytes(After, AfterLen, "Legacy", 6)); // the name left the table
        uint16_t AfterDvLen = ReadFileNamed(Slot, 'V', After, sizeof(After));
        ShowBytes("rebuild -> .DV_02 (hashed)", After, AfterDvLen);
        CHECK_EQ(AfterDvLen, DYNAMIC_VALUES_HEADER + Rebuilt.PersistentLen);
        uint32_t SavedHash = 0;
        memcpy(&SavedHash, After, 4);
        CHECK_EQ(SavedHash, Hash2);
        CHECK_EQ(memcmp(After + DYNAMIC_VALUES_HEADER, Rebuilt.PersistentData, Rebuilt.PersistentLen), 0);
        Rebuilt.Release();
    }

    // ---------------- E. a removed block takes all three files with it ----------------
    std::printf("\n--- E. removing the block removes DT, DV and the app's DN ---\n");
    {
        uint8_t Dn[256];
        const char *LegacyNames[3] = { "Legacy", "", "" };
        uint16_t DnLen = BuildNamesFile(Dn, 2, Hash, LegacyNames);
        CHECK(WriteFileNamed(Slot, 'N', Dn, DnLen));
        CHECK(FileExistsNamed(Slot, 'T'));
        CHECK(FileExistsNamed(Slot, 'V'));
        CHECK(FileExistsNamed(Slot, 'N'));
        DeleteDynamicBlockFiles(Slot);
        CHECK(!FileExistsNamed(Slot, 'T'));
        CHECK(!FileExistsNamed(Slot, 'V'));
        CHECK(!FileExistsNamed(Slot, 'N'));
    }

    Block->Release();

    std::printf("\n%s: %d checks, %d failure(s)\n", failures ? "FAIL" : "PASS", checks, failures);
    return failures ? 1 : 0;
}
