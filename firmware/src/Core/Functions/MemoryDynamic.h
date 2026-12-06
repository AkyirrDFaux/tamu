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
// A block carries NO name and takes none: Create Dynamic's payload is the 2-byte global index and
// nothing else. The firmware addresses a block by type + instance, and the name is what the APP
// reads: it lives in the block's `.DN_XX` file, beside the table and the value space (see "The three
// files" below), and the app writes that entry itself when it creates or renames the block.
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
//     entryCount  u16
//     tableHash   u32   CRC-32 of the entry bytes below
//     entries     entryCount * 8 B: FieldKey u16 | MemoryOffset u16 | ValueInfo u32
//
//   .DV_<hex2> - the persistent value space (firmware):
//     tableHash   u32   the table's hash
//     bytes       the rest of the file, indexed by the table's MemoryOffsets - the file's own
//                 length is the length; a header alone carries no values
//
//   .DN_<hex2> - the names (the APP's file: the firmware never reads it and never keeps it in RAM):
//     tableHash   u32   the table's hash
//     names       (entryCount + 1) * 16 B, positional and NUL-padded, in table order:
//                 [0] the block's name, then [i + 1] the name of table entry i (a field's name, or
//                 a field-and-key's name where the entry is one). 16 B is BLOCK_NAME_LEN, the width
//                 a name has always had here, so the app's reader is a fixed-stride walk.
//   A `.DN_` whose tableHash is not the table's names another revision of the table: the app shows
//   `Field k Key n` labels instead of names and says why. That check is the app's - the firmware
//   never opens `.DN_`.
//
// THE HASH IS THE VERSION (owner, 2026-12-06: "The hash is a version" - and then "It doesn't
// matter that it's incompatible, only keep the hash, no length, no version"). There is no version
// word and no length word in any of the three: the hash says which revision of the table the file
// is, and a DV's own length says how many value bytes it carries. A file that does not begin with
// a table's hash is not this format at all: a v1 `.DT_` (which began with a 16-byte name and a
// count) does not load. It is left untouched on the flash - the slot is spared by the orphan
// cleanup - and the app rebuilds that table when the setup is next written.
#define DYNAMIC_TABLE_HEADER    (2 + 4)     // entryCount | tableHash
#define DYNAMIC_VALUES_HEADER   (4)         // tableHash; the rest of the file is values
#define DYNAMIC_NAMES_HEADER    (4)         // tableHash
#define DYNAMIC_ENTRY_SIZE      (2 + 2 + 4) // FieldKey | MemoryOffset | ValueInfo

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
    const uint32_t TableHash = DynamicTableHash(Block);

    // The value space FIRST: the table is the block's existence marker and the commit point. A
    // power cut between the two leaves a NEW DV beside the OLD DT - which the loader refuses by
    // hash (two different table revisions) instead of applying the values at shifted offsets.
    if (Block.PersistentLen)
    {
        if ((uint32_t)DYNAMIC_VALUES_HEADER + Block.PersistentLen > sizeof(Buf))
            return false;
        memcpy(Buf, &TableHash, 4);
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
    memcpy(Buf, &Block.EntryCount, 2);
    memcpy(Buf + 2, &TableHash, 4);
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
// reported with the reason. A DV that is merely SHORT (a power cut inside its write, or a table
// that has since grown) keeps its overlap and zero-fills the tail, as it always did: its own
// length is the length.
static void ApplyDynamicValues(const uint8_t *Vbuf, uint16_t Vlen, uint16_t PNeeded,
                               uint32_t TableHash, uint16_t Idx, uint8_t *Persistent)
{
    uint16_t Copy = 0;
    bool Refused = false;
    const char *Why = "";

    if (Vlen == 0)
    {
        Copy = 0; // nothing saved for this block: the persistent space keeps its zeros
    }
    else
    {
        uint32_t Hash = 0;
        if (Vlen >= DYNAMIC_VALUES_HEADER)
            memcpy(&Hash, Vbuf, 4);
        if (Vlen < DYNAMIC_VALUES_HEADER)
        {
            Refused = true;
            Why = "shorter than its hash";
        }
        else if (Hash != TableHash)
        {
            Refused = true;
            Why = "another table's";
        }
        else
        {
            // The table owns these values. A short file (torn write, or a table that grew) keeps
            // the bytes it has; the file's own length is the length.
            uint32_t Have = (uint32_t)Vlen - DYNAMIC_VALUES_HEADER;
            Copy = (Have < PNeeded) ? (uint16_t)Have : PNeeded;
        }
    }

    if (Refused)
    {
        DeviceLog("STORAGE", "recall: slot %d DV refused (%s), values zeroed", (int)Idx, Why);
        Copy = 0;
    }
    if (Copy)
        memcpy(Persistent, Vbuf + DYNAMIC_VALUES_HEADER, Copy);
}

// Loads one block from its DT+DV files into `b` (fresh). Returns false when no DT file
// exists (an empty/tombstone slot), and false for a DT that is not this format at all - a file
// whose shape is not `entryCount | tableHash | entries` is left untouched on the flash (the
// caller spares the slot) rather than guessed at. The persistent space is restored when its DV
// carries this table's hash; the volatile space is zero-filled (its values are not persisted).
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

    // The table states its own shape and identity: entryCount u16 | tableHash u32 | entries. The
    // shape must account for the whole file, or this is not a table of this format (a v1 table
    // began with a 16-byte name, so its first u16 is two printable name characters and its length
    // is name + count + entries - never this shape).
    uint16_t EntryCount = 0;
    uint32_t StoredHash = 0;
    if (Tlen < DYNAMIC_TABLE_HEADER)
    {
        DeviceLog("STORAGE", "recall: slot %d DT is not a hashed table (%u B), not loaded", (int)Idx, (unsigned)Tlen);
        return false;
    }
    memcpy(&EntryCount, Tbuf, 2);
    memcpy(&StoredHash, Tbuf + 2, 4);
    if ((uint32_t)DYNAMIC_TABLE_HEADER + (uint32_t)EntryCount * DYNAMIC_ENTRY_SIZE != Tlen)
    {
        DeviceLog("STORAGE", "recall: slot %d DT is not a hashed table (%u B), not loaded", (int)Idx, (unsigned)Tlen);
        return false;
    }
    if (EntryCount && !Block.EnsureTable(EntryCount)) return false;

    // The stored MemoryOffset is the file's source of truth (Docs "Dynamic Block Table");
    // each space's size follows from it.
    uint16_t Cursor = DYNAMIC_TABLE_HEADER;
    uint16_t PNeeded = 0, VNeeded = 0;
    for (uint16_t i = 0; i < EntryCount; i++)
    {
        DynamicEntry &Entry = Block.Table[i];
        memcpy(&Entry.FieldKey, Tbuf + Cursor, 2);
        memcpy(&Entry.MemoryOffset, Tbuf + Cursor + 2, 2);
        memcpy(&Entry.Info, Tbuf + Cursor + 4, sizeof(ValueInfo));
        // The type carries a container's shape, and Size must agree with it (ValueShapeOf). A row
        // that disagrees is this build reading another revision's table - refused by name here,
        // never served as cells at offsets the shape does not describe.
        const ValueShapeStatus Shape = ValueShapeOf(Entry.Info.Type, Entry.Info.Size);
        if (Shape != ValueShapeStatus::Scalar && Shape != ValueShapeStatus::Vector &&
            Shape != ValueShapeStatus::Matrix)
        {
            DeviceLog("STORAGE", "recall: slot %d entry %d type 0x%04lx %s, kept",
                      (int)Idx, (int)i, (unsigned long)Entry.Info.Type, ValueShapeStatusName(Shape));
            Block.Release();
            return false;
        }
        uint16_t &Needed = ValueIsPersistent(Entry.Info) ? PNeeded : VNeeded;
        uint16_t End = (uint16_t)(Entry.MemoryOffset + Entry.Info.Size);
        if (End > Needed) Needed = End;
        Cursor += DYNAMIC_ENTRY_SIZE;
    }
    Block.EntryCount = EntryCount;

    // A table vouches for its own entries. One that does not match its hash is a torn or
    // corrupt file: it is refused (the caller keeps the files, ProtectDynamicSlot), never applied.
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
        ApplyDynamicValues(Vbuf, Vlen, PNeeded, StoredHash, Idx, Block.PersistentData);
    }
    Block.Present = true;
    return true;
}
#endif
