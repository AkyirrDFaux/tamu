// Host-side test for the Storage SIZE QUERY contract (card t_4597c319).
//
// The rig asked the node for a file's size (Storage CID 5 "Read File" - the size IS the reply's
// fragment count and content length; Docs/Services/Storage.md) and got
//     "cannot size the file (no reply (tag 0xF003))"
// i.e. nothing came back at all, so the caller could only time out. A protocol that cannot answer
// "no such file" makes every caller guess, and a request the service could not even read must be
// refused rather than dropped.
//
// This test drives the REAL `StorageService::Handle` (Core/Services/Storage.h) over the REAL
// `StorageBlockFS` on the fake 512 B NOR flash of the DAS, so what is asserted is the frame the
// node actually puts on the wire (the reply builder included), not a description of it.
//
// Pinned, in order:
//   A. a KNOWN file sizes: one read answers one fragment, echoing the request's CMD and TRID, with
//      [frag info 4][name 8][content]: the content length is the file's recorded size;
//   B. an UNKNOWN name answers a NAMED error with the SAME tag (CMD and TRID) as the success path:
//      FLAG_FAIL and NO payload - the shape the app reads as "the device holds no such file"
//      (app/lib/core/storage_client.dart), so the size query can say "absent" instead of nothing;
//   C. a request the node cannot even read (a payload shorter than a name) is REFUSED - it used to
//      be dropped in silence and the caller timed out. The refusal is the service's ONE failure
//      shape (FLAG_FAIL, no payload, the request's CMD and TRID), so a caller never learns a
//      second failure form. The same for the other unparsable Storage requests (Create, Delete,
//      and a write fragment too short to carry a name).
//
// RED state (before the fix): B already answers, C answers NOTHING - "0 replies" - which is the
// silence the card is about.
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "Core/Types/Enums.h"
#include "Blocks/DeviceInfo.h"
#include "Core/Functions/Packet.h"

// ---- The device-layer symbols the storage service and the reply builder reference. ----
DeviceStatusStruct DeviceStatus;
PacketFrame TxFrame;

// Every reply the service emits, in order (a status reply and a streamed fragment both land here).
static const int MaxReplies = 32;
static PacketFrame Replies[MaxReplies];
static int ReplyCount = 0;

void DispatchPacket(const PacketFrame &Frame)
{
    if (ReplyCount < MaxReplies) Replies[ReplyCount] = Frame;
    ReplyCount++;
}
uint32_t TimeFromBoot() { return 0; }
void DeviceLog(const char *, const char *, ...) {}

#include "Core/Functions/MemoryBackup.h" // SendResponse
#include "Core/Services/Storage.h"       // StorageService::Handle - the real path

#include "fake_flash.h" // the DAS's 512 B NOR store, in the DAS geometry run.sh builds

#include "check.h"

static const uint16_t CoreAddr = 0x0001;
static const uint16_t NodeAddr = 0x0003;

// The wire form of a name (B10: 8 bytes, NUL padded) - what the app's StorageClient sends.
static void Name8(char Out[8], const char *Text)
{
    memset(Out, 0, 8);
    for (int i = 0; i < 8 && Text[i]; i++) Out[i] = Text[i];
}

// A Storage request as the app sends one: one whole payload, REQACK set, addressed at this node.
static PacketFrame Request(uint8_t Cid, uint16_t Trid, const char *Name, uint32_t Size = 64)
{
    PacketFrame F;
    memset(&F, 0, sizeof(F));
    F.Flags = FLAG_REQACK;
    F.Priority = DEFAULT_PRIORITY;
    F.IdSrc = CoreAddr;
    F.IdTgt = NodeAddr;
    F.Cmd = MakeService(ServiceType::Storage, Cid);
    F.Trid = Trid;
    memset(F.Payload, 0, sizeof(F.Payload));
    Name8((char *)F.Payload, Name);
    F.PayloadLen = 8;
    if (Cid == 1 || Cid == 3) { // Create / Resize carry the size after the name
        StoreUnaligned<uint32_t>(F.Payload + 8, Size);
        F.PayloadLen = 12;
    }
    return F;
}

// The wire shape of a status reply: TYPE|START|STOP plus exactly one of SUCCESS/FAIL.
static const uint8_t StatusFlags = FLAG_TYPE | FLAG_START | FLAG_STOP;
static const uint8_t ReadFragmentFlags = StatusFlags | FLAG_FRAG;

static void Show(const char *What)
{
    std::printf("  %-34s -> %d repl%s", What, ReplyCount,
                ReplyCount == 1 ? "y" : "ies");
    for (int i = 0; i < ReplyCount && i < 2; i++) {
        const PacketFrame &R = Replies[i];
        std::printf("  flags=0x%02X %s trid=0x%04X cmd=0x%04X payload=%u B", R.Flags,
                    (R.Flags & FLAG_SUCCESS) ? "SUCCESS"
                                             : (R.Flags & FLAG_FAIL) ? "FAIL" : "-",
                    R.Trid, R.Cmd, (unsigned)R.PayloadLen);
    }
    std::printf("\n");
}

// Drives one request and returns the reply count, so a silent drop is measurable ("0 replies").
static int Send(const PacketFrame &F)
{
    ReplyCount = 0;
    StorageSvc.Handle(F);
    return ReplyCount;
}

int main()
{
    Storage.Init();
    DeviceStatus.ShortAddress = NodeAddr; // the replies carry this node as their source
    CHECK(Storage.FileTableOffset != 0);

    // ---- A. A KNOWN file sizes: one read, one fragment, its content length is the size. ----
    const uint16_t ReadTrid = 0x7F03; // the rig's failed query was TRID 0xF003
    CHECK_EQ(Send(Request(1, 0x7F01, "THR064", 64)), 1); // create
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_SUCCESS);

    // 64 B of content, written the way the app writes it: [frag info 4][name 8][content].
    {
        PacketFrame W;
        memset(&W, 0, sizeof(W));
        W.Flags = (uint8_t)(FLAG_REQACK | FLAG_FRAG);
        W.Priority = DEFAULT_PRIORITY;
        W.IdSrc = CoreAddr;
        W.IdTgt = NodeAddr;
        W.Cmd = MakeService(ServiceType::Storage, 6);
        W.Trid = 0x7F02;
        StoreUnaligned<uint16_t>(W.Payload, 0);     // fragment 0
        StoreUnaligned<uint16_t>(W.Payload + 2, 1); // of 1
        Name8((char *)W.Payload + 4, "THR064");     // every fragment carries the name (B12)
        for (int i = 0; i < 64; i++) W.Payload[12 + i] = (uint8_t)(i * 7 + 3);
        W.PayloadLen = 12 + 64;
        CHECK_EQ(Send(W), 1);
        CHECK(!(Replies[0].Flags & FLAG_FAIL));
    }

    const PacketFrame Known = Request(5, ReadTrid, "THR064");
    CHECK_EQ(Send(Known), 1);
    Show("A. size read THR064 (exists)");
    CHECK_EQ(ReplyCount, 1); // a 64 B file is one fragment
    const PacketFrame &Ok = Replies[0];
    CHECK_EQ(Ok.Flags, ReadFragmentFlags);
    CHECK_EQ(Ok.Trid, ReadTrid);  // the tag the caller matches on
    CHECK_EQ(Ok.Cmd, Known.Cmd);  // 0x0305, the Storage Read it answers
    CHECK_EQ(Ok.IdSrc, NodeAddr);
    CHECK_EQ(Ok.IdTgt, CoreAddr);
    CHECK_EQ(Ok.PayloadLen, 4 + 8 + 64);
    {
        char Echo[8];
        Name8(Echo, "THR064");
        CHECK(memcmp(Ok.Payload + 4, Echo, 8) == 0); // every fragment echoes the name (B12)
        bool Content = true;
        for (int i = 0; i < 64; i++)
            if (Ok.Payload[12 + i] != (uint8_t)(i * 7 + 3)) Content = false;
        CHECK(Content);
    }
    CHECK_EQ(Storage.FileExists("THR064"), 64); // the size the store recorded

    // ---- B. An UNKNOWN name: a NAMED error under the SAME tag, not silence. ----
    const PacketFrame Missing = Request(5, 0x7F04, "NOPE");
    CHECK_EQ(Send(Missing), 1);
    Show("B. size read NOPE (absent)");
    CHECK_EQ(ReplyCount, 1);
    const PacketFrame &Absent = Replies[0];
    CHECK_EQ(Absent.Flags, (uint8_t)(StatusFlags | FLAG_FAIL)); // 0x4E
    CHECK_EQ(Absent.Trid, Missing.Trid); // the same tag a successful read answers under
    CHECK_EQ(Absent.Cmd, Missing.Cmd);
    CHECK_EQ(Absent.IdSrc, NodeAddr);
    CHECK_EQ(Absent.IdTgt, CoreAddr);
    CHECK_EQ(Absent.PayloadLen, 0); // no payload: the app reads this as "no such file"
    CHECK(!(Absent.Flags & FLAG_FRAG)); // a status reply, never a fragment stream

    // A deleted file is the same answer - absence, not a corrupted store.
    CHECK_EQ(Send(Request(1, 0x7F06, "GONE", 64)), 1); // create it
    CHECK(Replies[0].Flags & FLAG_SUCCESS);
    CHECK_EQ(Send(Request(2, 0x7F07, "GONE")), 1);     // delete it
    CHECK(Replies[0].Flags & FLAG_SUCCESS);
    CHECK_EQ(Send(Request(5, 0x7F08, "GONE")), 1);
    Show("B. size read GONE (deleted)");
    CHECK(ReplyCount == 1);
    CHECK_EQ(Replies[0].Flags, (uint8_t)(StatusFlags | FLAG_FAIL));
    CHECK_EQ(Replies[0].PayloadLen, 0);

    // ---- C. A request the service cannot read is REFUSED, not dropped in silence. ----
    // The name is not the 8-byte wire form (6 bytes on the wire): the node never reached the file
    // table, answered nothing at all, and the caller sat out its timeout - the silence the card
    // reports. Every one of these must now answer under the same tag, in the ONE failure shape a
    // Storage request has (FLAG_FAIL, no payload), so nothing new has to be decoded.
    {
        struct Case { const char *What; PacketFrame Frame; };
        PacketFrame ShortRead = Request(5, 0x7F09, "THR064");
        ShortRead.PayloadLen = 6;
        PacketFrame ShortDelete = Request(2, 0x7F0A, "THR064");
        ShortDelete.PayloadLen = 4;
        PacketFrame ShortCreate = Request(1, 0x7F0B, "THR064", 64);
        ShortCreate.PayloadLen = 6;
        PacketFrame ShortWrite = Request(6, 0x7F0C, "THR064");
        ShortWrite.Flags = (uint8_t)(FLAG_REQACK | FLAG_FRAG);
        ShortWrite.PayloadLen = 5; // not even [frag info][name]
        const Case Cases[4] = {
            {"C. short read payload (6 B)", ShortRead},
            {"C. short delete payload (4 B)", ShortDelete},
            {"C. short create payload (6 B)", ShortCreate},
            {"C. short write fragment (5 B)", ShortWrite},
        };
        for (const Case &C : Cases) {
            CHECK_EQ(Send(C.Frame), 1);
            Show(C.What);
            CHECK_EQ(ReplyCount, 1); // before the fix: 0 - the caller timed out
            if (ReplyCount == 1) {
                const PacketFrame &R = Replies[0];
                CHECK_EQ(R.Flags, (uint8_t)(StatusFlags | FLAG_FAIL));
                CHECK_EQ(R.Trid, C.Frame.Trid); // same tag as any answer to this request
                CHECK_EQ(R.Cmd, C.Frame.Cmd);
                CHECK_EQ(R.PayloadLen, 0); // the one failure shape: no payload, never a fragment
            }
        }
    }

    // ---- D. A TRUNCATED multi-field request is REFUSED, not executed on stale bytes. ----
    // A single 8-byte threshold is enough for a name but not for the longer wire forms: Create
    // and Resize are [name 8][size 4] = 12 B and Rename is [old 8][new 8] = 16 B
    // (Docs/Services/Storage.md, commands 03.01/03.03/03.04). A frame declaring 8..11 B of
    // Create/Resize passes an 8-byte gate, and the handler then copies the size from bytes the
    // reused RX frame still holds; Rename reads its new name the same way. These are the exact
    // bands, with those out-of-band bytes present: nothing may be executed, and the whole store
    // must be byte-identical afterwards - a refusal that half executed would still have spent
    // table slots.
    {
        uint8_t Before[STORAGE_FLASH_SIZE];
        auto Refused = [&](const char *What, const PacketFrame &F) {
            memcpy(Before, Flash, sizeof(Before));
            CHECK_EQ(Send(F), 1);
            Show(What);
            CHECK_EQ(ReplyCount, 1);
            if (ReplyCount == 1) {
                const PacketFrame &R = Replies[0];
                CHECK_EQ(R.Flags, (uint8_t)(StatusFlags | FLAG_FAIL));
                CHECK_EQ(R.Trid, F.Trid); // same tag as any answer to this request
                CHECK_EQ(R.Cmd, F.Cmd);
                CHECK_EQ(R.PayloadLen, 0);
            }
            CHECK(memcmp(Before, Flash, sizeof(Before)) == 0); // not even a table record
        };

        // The stale bytes past the declared payload: the size at +8 for Create/Resize, the new
        // name at +8 for Rename. Request() fills them in and then the declared length is cut.
        PacketFrame Create8 = Request(1, 0x7F20, "SHORT", 64);
        Create8.PayloadLen = 8;
        Refused("D. create, 8 B declared", Create8);
        CHECK_EQ(Storage.FileExists("SHORT"), 0xFFFFFFFF);

        PacketFrame Create11 = Request(1, 0x7F21, "SHORT", 96);
        Create11.PayloadLen = 11;
        Refused("D. create, 11 B declared", Create11);
        CHECK_EQ(Storage.FileExists("SHORT"), 0xFFFFFFFF);

        // Resize of the known 64 B file: a truncated New Size must not resize it.
        PacketFrame Resize8 = Request(3, 0x7F22, "THR064", 32);
        Resize8.PayloadLen = 8;
        Refused("D. resize, 8 B declared", Resize8);
        CHECK_EQ(Storage.FileExists("THR064"), 64);

        PacketFrame Resize11 = Request(3, 0x7F23, "THR064", 16);
        Resize11.PayloadLen = 11;
        Refused("D. resize, 11 B declared", Resize11);
        CHECK_EQ(Storage.FileExists("THR064"), 64);

        // Rename: the new name sits at +8 (16 B form), so 8..15 B cannot carry it.
        PacketFrame Rename8 = Request(4, 0x7F24, "THR064");
        Name8((char *)Rename8.Payload + 8, "NEWNAME1");
        Rename8.PayloadLen = 8;
        Refused("D. rename, 8 B declared", Rename8);
        CHECK_EQ(Storage.FileExists("THR064"), 64);
        CHECK_EQ(Storage.FileExists("NEWNAME1"), 0xFFFFFFFF);

        PacketFrame Rename15 = Request(4, 0x7F25, "THR064");
        Name8((char *)Rename15.Payload + 8, "NEWNAME2");
        Rename15.PayloadLen = 15;
        Refused("D. rename, 15 B declared", Rename15);
        CHECK_EQ(Storage.FileExists("THR064"), 64);
        CHECK_EQ(Storage.FileExists("NEWNAME2"), 0xFFFFFFFF);

        // The same request at its real length is EXECUTED: the gate refuses short forms, not
        // the command. Renaming there and back also leaves the store as it was for the final
        // check below.
        PacketFrame RenameThere = Request(4, 0x7F26, "THR064");
        Name8((char *)RenameThere.Payload + 8, "THR064B");
        RenameThere.PayloadLen = 16;
        CHECK_EQ(Send(RenameThere), 1);
        CHECK(Replies[0].Flags & FLAG_SUCCESS);
        CHECK_EQ(Storage.FileExists("THR064B"), 64);
        PacketFrame RenameBack = Request(4, 0x7F27, "THR064B");
        Name8((char *)RenameBack.Payload + 8, "THR064");
        RenameBack.PayloadLen = 16;
        CHECK_EQ(Send(RenameBack), 1);
        CHECK(Replies[0].Flags & FLAG_SUCCESS);
        CHECK_EQ(Storage.FileExists("THR064"), 64);
    }

    // The success path is untouched: the same name still sizes after the refusals.
    CHECK_EQ(Send(Request(5, 0x7F10, "THR064")), 1);
    CHECK_EQ(Replies[0].Flags, ReadFragmentFlags);
    CHECK_EQ(Replies[0].Trid, 0x7F10);
    CHECK_EQ(Replies[0].PayloadLen, 4 + 8 + 64);
    Show("C. size read THR064 (still answers)");

    std::printf("%s: %d checks, %d failure(s)\n", failures ? "FAIL" : "PASS", checks, failures);
    return failures ? 1 : 0;
}
