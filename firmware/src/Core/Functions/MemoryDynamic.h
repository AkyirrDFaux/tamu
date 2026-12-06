#pragma once

// The dynamic-block registry, cleanup and persistence
//
// Part of Memory.h, split for readability; included from there.

#include "Core/Functions/MemoryBlocks.h"
#include "Core/Functions/Bootloader.h" // Bootloader::Crc32* - the one CRC-32 the firmware shares
#include <cstring>
#include <cstdlib>

#ifdef USE_DYNAMIC_BLOCKS
// One registry instance per dynamic memory service (defined in their service files).
DynamicRegistry DynamicBlockRegistry;

// Creates a dynamic block at position `index` (see AddBlockAt). Returns the block or nullptr.
//
// A block carries NO name. The firmware addresses a block by type + instance (its global index),
// and the name is what the APP reads: it lives in the block's `.DN_XX` file, beside the table and
// the value space (see "The three files" below). The Create Dynamic command still carries a name
// on the wire - it is accepted for compatibility and dropped, exactly like a v1 file's table name
// when that file is migrated.
static DynamicBlockDescriptor *CreateDynamicBlock(uint16_t Index)
{
    if (!DynamicBlockRegistry.AddBlockAt(Index))
        return nullptr;
    return DynamicBlockRegistry.GetBlock(Index);
}

// ===========================================================================
// The three files of one dynamic block (Docs/Services/Register.md "Persistence")
// ===========================================================================
//
// File name: ".D<kind>_<hex2>", kind T (table) / V (values) / N (names), the block's global index
// 0..255 in hex, space padded to 8 chars. The dynamic memory is four banked block types
// (0x3F0-0x3F3) of 64 instances each, addressed by that one global index; the bank type is
// derived from it and never stored.
//
// THE TABLE HASH. Every one of the three files carries a CRC-32 (Bootloader::Crc32 - the
// reflected ISO-HDLC, init 0xFFFFFFFF, final XOR, the same value zlib.crc32 gives and the same
// function the bootloader digests an image with) over the table's ENTRY BYTES: Field&Key u16,
// MemoryOffset u16, ValueInfo u32, entry after entry in table order. That is the table's identity:
// two revisions that differ in an entry, in an offset or in a value descriptor hash differently.
// So the table states its own identity, a value space states which table it belongs to, and the
// names file states which table it names - and a set that does not agree is detected instead of
// being misread at shifted offsets.
//
//   .DT_<hex2> - the table (firmware):
//     version     u16   = 2
//     entryCount  u16
//     tableHash   u32   CRC-32 of the entry bytes below
//     entries     entryCount * 8 B: FieldKey u16 | MemoryOffset u16 | ValueInfo u32
//
//   .DV_<hex2> - the persistent value space (firmware):
//     version     u16   = 2
//     tableHash   u32   the table's hash
//     byteLen     u32   the number of value bytes that follow
//     bytes       byteLen B, indexed by the table's MemoryOffsets
//
//   .DN_<hex2> - the names (the APP's file: the firmware never reads it and never keeps it in RAM):
//     version     u16   = 2
//     tableHash   u32   the table's hash
//     names       (entryCount + 1) * 16 B, positional and NUL-padded, in table order:
//                 [0] the block's name, then [i + 1] the name of table entry i (a field's name, or
//                 a field-and-key's name where the entry is one). 16 B is BLOCK_NAME_LEN, the width
//                 a name has always had here, so the app's reader is a fixed-stride walk.
//   A `.DN_` whose tableHash is not the table's names another revision of the table: the app shows
//   `Field k Key n` labels instead of names and says why. That check is the app's - the firmware
//   never opens `.DN_`.
//
// VERSION 1 (migration). A v1 block has no hash and no version word:
//   .DT_: Name (16 B) | entryCount u16 | 2 reserved bytes | entries (8 B each)
//   .DV_: the raw persistent bytes, no header at all.
// Such a table IS version 1 - the first u16 of the file is the first two characters of its name,
// printable ASCII, never 2 - and it loads exactly as it always did. On the FIRST SAVE of that block
// the firmware writes v2; a load never rewrites anything in place. After that save the block has no
// name in its table any more (a v1 name is not carried into v2), so the app reads names from `.DN_`
// and falls back to its positional labels until a `.DN_` carrying the new table's hash is written.
#define DYNAMIC_FILE_VERSION    2
#define DYNAMIC_VERSION_V1      1
#define DYNAMIC_TABLE_HEADER    (2 + 2 + 4) // version | entryCount | tableHash
#define DYNAMIC_VALUES_HEADER   (2 + 4 + 4) // version | tableHash | byteLen
#define DYNAMIC_NAMES_HEADER    (2 + 4)     // version | tableHash
#define DYNAMIC_ENTRY_SIZE      (2 + 2 + 4) // FieldKey | MemoryOffset | ValueInfo
#define DYNAMIC_V1_TABLE_HEADER (BLOCK_NAME_LEN + 2 + 2)

static_assert(sizeof(ValueInfo) == 4, "a table entry is 8 bytes: FieldKey u16 + MemoryOffset u16 + ValueInfo u32");

#define MAX_DYNAMIC_BLOCKS 256

// ".D<kind>_<hex2>" space padded to 8 chars (kind = T, V or N).
static void HexIndexName(char Kind, uint16_t Idx, char Out[8])
{
    const char *Hex = "0123456789ABCDEF";
    Out[0] = '.';
    Out[1] = 'D';
    Out[2] = Kind;
    Out[3] = '_';
    Out[4] = Hex[(Idx >> 4) & 0xF];
    Out[5] = Hex[Idx & 0xF];
    Out[6] = Out[7] = ' ';
}
static void DynamicTableName(uint16_t Idx, char Out[8]) { HexIndexName('T', Idx, Out); }
static void DynamicValuesName(uint16_t Idx, char Out[8]) { HexIndexName('V', Idx, Out); }
static void DynamicNamesName(uint16_t Idx, char Out[8]) { HexIndexName('N', Idx, Out); }

// True when `name` is one of a dynamic block's .DT_/.DV_/.DN_ files (or their "~" staging forms),
// writing the global block index to `*idx`.
static bool ParseDynamicFileName(const char Name[8], uint16_t *Idx)
{
    if (Name[0] != '.' || Name[1] != 'D' ||
        (Name[2] != 'T' && Name[2] != 'V' && Name[2] != 'N') || Name[3] != '_')
        return false;
    const char *Hex = "0123456789ABCDEF";
    int Hi = -1, Lo = -1;
    for (int k = 0; k < 16; k++) {
        if (Name[4] == Hex[k]) Hi = k;
        if (Name[5] == Hex[k]) Lo = k;
    }
    if (Hi < 0 || Lo < 0) return false;
    *Idx = (uint16_t)((Hi << 4) | Lo);
    return true;
}

// The table's identity: CRC-32 over its entry bytes. Computed from the descriptor and from a file
// alike, because LoadDynamicBlockFiles copies those bytes verbatim.
static uint32_t DynamicTableHash(const DynamicBlockDescriptor &Block)
{
    uint32_t Crc = Bootloader::Crc32Start();
    for (uint16_t i = 0; i < Block.EntryCount; i++)
    {
        uint8_t Entry[DYNAMIC_ENTRY_SIZE];
        memcpy(Entry, &Block.Table[i].FieldKey, 2);
        memcpy(Entry + 2, &Block.Table[i].MemoryOffset, 2);
        memcpy(Entry + 4, &Block.Table[i].Info, sizeof(ValueInfo));
        Crc = Bootloader::Crc32Update(Crc, Entry, DYNAMIC_ENTRY_SIZE);
    }
    return Bootloader::Crc32Finish(Crc);
}

// Removes a block's DT/DV/DN files (tombstoned slots must not leave files behind), plus any
// staging names a half-finished atomic write left behind. DeleteFile is a no-op on an absent
// name, so no FileExists guard is needed.
static void DeleteDynamicBlockFiles(uint16_t Idx)
{
    char Tn[8], Vn[8], Nn[8], Ttn[8], Tvn[8], Ntn[8];
    DynamicTableName(Idx, Tn);
    DynamicValuesName(Idx, Vn);
    DynamicNamesName(Idx, Nn);
    BackupTempName(Tn, Ttn);
    BackupTempName(Vn, Tvn);
    BackupTempName(Nn, Ntn);
    Storage.DeleteFile(Tn);
    Storage.DeleteFile(Vn);
    Storage.DeleteFile(Nn);
    Storage.DeleteFile(Ttn);
    Storage.DeleteFile(Tvn);
    Storage.DeleteFile(Ntn);
}

// Slots whose DT file exists but could not be loaded. A failed read is not an orphan, so the
// cleanup must not delete files it could not read: the next Save All would make that loss
// permanent. Cleared per boot (this is boot-time state, not persisted).
static bool DynamicSlotUnreadable[MAX_DYNAMIC_BLOCKS];
static void ProtectDynamicSlot(uint16_t Idx)
{
    if (Idx < MAX_DYNAMIC_BLOCKS)
        DynamicSlotUnreadable[Idx] = true;
}

// Cleans orphaned DT/DV/DN files for tombstoned or beyond-registry slots. Called before
// every save. File cleanup never changes registry positions. Enumerates only the dynamic files
// that actually exist instead of probing all 256 slots (their name derives the index).
//
// The stale slots are collected first and deleted only once the walk has finished. ForEachFile
// reads the table lazily by index and every create/delete rewrites or moves that table, so
// deleting from inside the callback leaves the walk reading records that have shifted underneath
// it: it then both misses files and leaves the table in a state the save that follows records
// into, which loses the files it has just written.
static void CleanupDynamicFiles()
{
    uint16_t Stale[MAX_DYNAMIC_BLOCKS];
    uint16_t StaleCount = 0;
    Storage.ForEachFile([&](const char Name[8]) {
        uint16_t Idx;
        if (!ParseDynamicFileName(Name, &Idx)) return;
        bool Live = (Idx < DynamicBlockRegistry.BlockCount &&
                     DynamicBlockRegistry.Blocks[Idx].Present);
        if (Live) return;
        // Could not be read, which is not the same as not being there.
        if (DynamicSlotUnreadable[Idx]) return;
        for (uint16_t k = 0; k < StaleCount; k++)
            if (Stale[k] == Idx) return; // the block's other files name the same slot
        if (StaleCount < MAX_DYNAMIC_BLOCKS)
            Stale[StaleCount++] = Idx;
    });
    for (uint16_t k = 0; k < StaleCount; k++)
        DeleteDynamicBlockFiles(Stale[k]);
}

// Writes the block's DV (persistent value space) + DT (table) files atomically via the
// staging/rename helper. Volatile values are NOT persisted (docs: only the Persistent space is
// saved; the table keeps all entries). Both files carry the table's hash (see "The three files").
static bool SaveDynamicBlockFiles(const DynamicBlockDescriptor &Block, uint16_t Idx)
{
    char Tn[8], Vn[8];
    DynamicTableName(Idx, Tn);
    DynamicValuesName(Idx, Vn);
    uint8_t Buf[MEMORY_BACKUP_CAP];
    const uint16_t Version = DYNAMIC_FILE_VERSION;
    const uint32_t TableHash = DynamicTableHash(Block);

    // The value space FIRST: the table is the block's existence marker and the commit point. A
    // power cut between the two leaves a NEW DV beside the OLD DT - which the loader refuses by
    // hash (two different table revisions) instead of applying the values at shifted offsets.
    if (Block.PersistentLen)
    {
        if ((uint32_t)DYNAMIC_VALUES_HEADER + Block.PersistentLen > sizeof(Buf))
            return false;
        const uint32_t ByteLen = Block.PersistentLen;
        memcpy(Buf, &Version, 2);
        memcpy(Buf + 2, &TableHash, 4);
        memcpy(Buf + 6, &ByteLen, 4);
        memcpy(Buf + DYNAMIC_VALUES_HEADER, Block.PersistentData, Block.PersistentLen);
        if (!WriteBackupFile(Vn, Buf, (uint16_t)(DYNAMIC_VALUES_HEADER + Block.PersistentLen)))
            return false;
    }
    else if (Storage.FileExists(Vn) != 0xFFFFFFFF)
    {
        Storage.DeleteFile(Vn); // block has no persistent values; drop a stale DV
    }

    // Build the DT (table) and commit it last.
    if ((uint32_t)DYNAMIC_TABLE_HEADER + (uint32_t)Block.EntryCount * DYNAMIC_ENTRY_SIZE > sizeof(Buf))
        return false;
    memcpy(Buf, &Version, 2);
    memcpy(Buf + 2, &Block.EntryCount, 2);
    memcpy(Buf + 4, &TableHash, 4);
    uint16_t Cursor = DYNAMIC_TABLE_HEADER;
    for (uint16_t i = 0; i < Block.EntryCount; i++)
    {
        const DynamicEntry &Entry = Block.Table[i];
        memcpy(Buf + Cursor, &Entry.FieldKey, 2);
        memcpy(Buf + Cursor + 2, &Entry.MemoryOffset, 2);
        memcpy(Buf + Cursor + 4, &Entry.Info, sizeof(ValueInfo));
        Cursor += DYNAMIC_ENTRY_SIZE;
    }
    return WriteBackupFile(Tn, Buf, Cursor);
}

// Applies a `.DV_`'s bytes onto the block's persistent space, or refuses them.
//
// The values belong to THIS table only when the value space says so (its tableHash is the table's).
// A DV from another revision is NOT applied: a shifted offset would write one field's bytes into
// another. The persistent space is zeroed instead, the block stays usable, and the refusal is
// reported with both hashes. `TableVersion2` is the table's own version (v1 has no header and no
// hash, so its value space is raw bytes - a v2 value space in front of a v1 table is a torn
// migration and is refused the same way). A DV that is merely SHORT (a power cut inside its write,
// or a table that has since grown) keeps its overlap and zero-fills the tail, as it always did.
static void ApplyDynamicValues(const uint8_t *Vbuf, uint16_t Vlen, uint16_t PNeeded,
                               uint32_t TableHash, bool TableVersion2, uint16_t Idx,
                               uint8_t *Persistent)
{
    uint16_t Copy = 0;
    uint16_t Src = 0; // where the value bytes start in the file
    bool Refused = false;
    const char *Why = "";

    if (Vlen == 0)
    {
        Copy = 0; // nothing saved for this block: the persistent space keeps its zeros
    }
    else if (!TableVersion2)
    {
        uint16_t Version = 0;
        uint32_t ByteLen = 0;
        if (Vlen >= DYNAMIC_VALUES_HEADER)
        {
            memcpy(&Version, Vbuf, 2);
            memcpy(&ByteLen, Vbuf + 6, 4);
        }
        if (Version == DYNAMIC_FILE_VERSION &&
            (uint32_t)DYNAMIC_VALUES_HEADER + ByteLen == Vlen)
        {
            Refused = true;
            Why = "a v2 value space beside a v1 table";
        }
        else
        {
            Copy = (Vlen < PNeeded) ? Vlen : PNeeded; // v1: raw bytes
        }
    }
    else
    {
        uint16_t Version = 0;
        uint32_t Hash = 0, ByteLen = 0;
        if (Vlen >= DYNAMIC_VALUES_HEADER)
        {
            memcpy(&Version, Vbuf, 2);
            memcpy(&Hash, Vbuf + 2, 4);
            memcpy(&ByteLen, Vbuf + 6, 4);
        }
        if (Vlen < DYNAMIC_VALUES_HEADER || Version != DYNAMIC_FILE_VERSION)
        {
            Refused = true;
            Why = "not a v2 value space";
        }
        else if (Hash != TableHash)
        {
            Refused = true;
            Why = "another table's";
        }
        else
        {
            // The table owns these values. A short file (torn write, or a table that grew) keeps
            // the bytes it has; byteLen never claims more than the file carries.
            uint32_t Have = (uint32_t)Vlen - DYNAMIC_VALUES_HEADER;
            if (ByteLen > Have) ByteLen = Have;
            Copy = (ByteLen < PNeeded) ? (uint16_t)ByteLen : PNeeded;
            Src = DYNAMIC_VALUES_HEADER;
        }
    }

    if (Refused)
    {
        DeviceLog("STORAGE", "recall: slot %d DV refused (%s), values zeroed", (int)Idx, Why);
        Copy = 0;
    }
    if (Copy)
        memcpy(Persistent, Vbuf + Src, Copy);
}

// Loads one block from its DT+DV files into `b` (fresh). Returns false when no DT file
// exists (an empty/tombstone slot). The persistent space is restored; the volatile
// space is zero-filled (its values are not persisted). A v1 file pair loads as it always did.
static bool LoadDynamicBlockFiles(DynamicBlockDescriptor &Block, uint16_t Idx)
{
    char Tn[8], Vn[8];
    DynamicTableName(Idx, Tn);
    DynamicValuesName(Idx, Vn);
    uint8_t Tbuf[MEMORY_BACKUP_CAP], Vbuf[MEMORY_BACKUP_CAP];
    uint16_t Tlen = ReadBackupFile(Tn, Tbuf, sizeof(Tbuf));
    if (Tlen == 0)
        return false;
    uint16_t Vlen = ReadBackupFile(Vn, Vbuf, sizeof(Vbuf));

    // The table's version decides how BOTH files are read: a v1 table has no version word (its
    // first u16 is the first two characters of its name, printable ASCII, never 2) and its value
    // space is raw bytes; a v2 table states its version, its entry count and its hash.
    bool Version2 = false;
    uint16_t EntryCount = 0;
    uint16_t Cursor = 0;
    uint32_t StoredHash = 0;
    if (Tlen >= DYNAMIC_TABLE_HEADER)
    {
        uint16_t Version;
        uint16_t Count;
        memcpy(&Version, Tbuf, 2);
        memcpy(&Count, Tbuf + 2, 2);
        if (Version == DYNAMIC_FILE_VERSION &&
            (uint32_t)DYNAMIC_TABLE_HEADER + (uint32_t)Count * DYNAMIC_ENTRY_SIZE == Tlen)
        {
            Version2 = true;
            EntryCount = Count;
            Cursor = DYNAMIC_TABLE_HEADER;
            memcpy(&StoredHash, Tbuf + 4, 4);
        }
    }
    if (!Version2)
    {
        if (Tlen < DYNAMIC_V1_TABLE_HEADER) return false;
        memcpy(&EntryCount, Tbuf + BLOCK_NAME_LEN, 2);
        Cursor = DYNAMIC_V1_TABLE_HEADER; // the v1 name is dropped: names live in `.DN_`
        if ((uint32_t)Cursor + (uint32_t)EntryCount * DYNAMIC_ENTRY_SIZE > Tlen) return false;
    }
    if (EntryCount && !Block.EnsureTable(EntryCount)) return false;

    // The stored MemoryOffset is the file's source of truth (Docs "Dynamic Block Table");
    // each space's size follows from it.
    uint16_t PNeeded = 0, VNeeded = 0;
    for (uint16_t i = 0; i < EntryCount; i++)
    {
        DynamicEntry &Entry = Block.Table[i];
        memcpy(&Entry.FieldKey, Tbuf + Cursor, 2);
        memcpy(&Entry.MemoryOffset, Tbuf + Cursor + 2, 2);
        memcpy(&Entry.Info, Tbuf + Cursor + 4, sizeof(ValueInfo));
        uint16_t &Needed = ValueIsPersistent(Entry.Info) ? PNeeded : VNeeded;
        uint16_t End = (uint16_t)(Entry.MemoryOffset + Entry.Info.Size);
        if (End > Needed) Needed = End;
        Cursor += DYNAMIC_ENTRY_SIZE;
    }
    Block.EntryCount = EntryCount;

    // A v2 table vouches for its own entries. One that does not match its hash is a torn or
    // corrupt file: it is refused (the caller keeps the files, ProtectDynamicSlot), never applied.
    if (Version2)
    {
        const uint32_t Computed = DynamicTableHash(Block);
        if (Computed != StoredHash)
        {
            DeviceLog("STORAGE", "recall: slot %d DT hash mismatch (0x%08lx != 0x%08lx), kept",
                      (int)Idx, (unsigned long)Computed, (unsigned long)StoredHash);
            Block.Release();
            return false;
        }
    }

    if (VNeeded)
    {
        Block.VolatileData = (uint8_t *)malloc(VNeeded);
        if (!Block.VolatileData) return false;
        Block.VolatileAllocated = Block.VolatileLen = VNeeded;
        memset(Block.VolatileData, 0, VNeeded);
    }
    if (PNeeded)
    {
        Block.PersistentData = (uint8_t *)malloc(PNeeded);
        if (!Block.PersistentData) return false;
        Block.PersistentAllocated = Block.PersistentLen = PNeeded;
        memset(Block.PersistentData, 0, PNeeded);
        ApplyDynamicValues(Vbuf, Vlen, PNeeded, StoredHash, Version2, Idx, Block.PersistentData);
    }
    Block.Present = true;
    return true;
}
#endif
