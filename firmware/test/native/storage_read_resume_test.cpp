// Host-side test for the storage RANGE form (Docs/Services/Storage.md at 2c430a5, card
// t_05f6a3cc): a read names [Name][Offset][Length] and its reply carries NO name; a write OPENS
// the stream with [Name][Offset][Length] under FLAG_START and every packet after it is
// [frag info][content] with no name; and both commands' OLD shapes still work, because the form is
// decided by the packet and never by stored state.
//
// What this test drives is the real `StorageService::Handle` over the real `StorageBlockFS` on a
// fake NOR flash, in BOTH shapes the tree builds:
//   * the app target's resumable cursor (USE_APP_INTERFACE, driven by StreamTick as
//     AppInterface::Pump does), which carries the range form; and
//   * the bus-only node's single-dispatch stream (no USE_APP_INTERFACE), which ignores Offset/
//     Length and answers the whole file from fragment 0 with the name echo - what an older
//     firmware does, and what a requester that finds no StorageRange capability must expect.
// run.sh builds both from this one source. The geometry is 8192 B of 256 B pages - big enough to
// hold the card's 4639 B body, unlike the DAS's 512 B - so the fragment counts below are the ones
// a real `.TABLE`/script-body read produces (73 fragments of 64 content bytes).
//
// The scenes, in order:
//   1. the body is WRITTEN through the OLD write stream (name in every fragment, fragment 0 opens)
//      - including a fragment the sender re-sends because its ack was lost, which must be acked
//      AGAIN and not written twice. This is an older app's whole write path;
//   2. an out-of-order old-form fragment (one skipped) is refused;
//   3. the OLD 8-byte read: the whole file, fragments 0..72, a NAME ECHO in every fragment, bytes
//      exact - an older requester's whole read path;
//   4. THE NEW READ: a 16-byte request from byte 2560 answers fragments 40..72 only, numbered in
//      the file's own numbering with START on 40, and NO name echo (content at payload + 4). The
//      bytes from a first attempt that lost fragment 40 plus the resumed tail concatenate to the
//      file byte for byte: the hole is healed by 33 fragments where a whole re-read moves 73;
//   5. a BOUNDED range (byte 2560, length 128) answers exactly fragments 40 and 41;
//   6. a range at or past the end is refused, never streamed; a payload that is neither form (the
//      intermediate 12-byte name+offset) is refused by the wire-form gate;
//   7. THE NEW WRITE: a 512 B file is opened at byte 128 for 128 bytes and written with two
//      name-less fragments numbered 2 and 3 (the file's own numbering, as reads are numbered); a
//      read back proves bytes 128..255 changed and nothing else in the file did;
//   8. content past the declared Length is REFUSED with a log line naming the overrun, and the
//      same stream then takes the bytes that fit;
//   9. an OPEN while a stream is unfinished is refused, not merged - and a finished one is not
//      active, so the next write opens freely.
#include <cstdint>
#include <cstdio>
#include <cstdarg>
#include <cstring>

#include "Core/Types/Enums.h"
#include "Blocks/DeviceInfo.h"
#include "Core/Functions/Packet.h"

// ---- The device-layer symbols the storage service and its reply builders reference. ----
DeviceStatusStruct DeviceStatus;
PacketFrame TxFrame;

// Every reply the service emits, in order (a status reply and a streamed fragment both land here).
static const int MaxReplies = 512;
static PacketFrame Replies[MaxReplies];
static int ReplyCount = 0;

void DispatchPacket(const PacketFrame &Frame)
{
    if (ReplyCount < MaxReplies) Replies[ReplyCount] = Frame;
    ReplyCount++;
}

static uint32_t FakeNowMs = 0;
uint32_t TimeFromBoot() { return FakeNowMs; }

// Every line the firmware logs, in order: the refusals the card asks to be named are quoted here.
static const int MaxLogLines = 32;
static char LogLines[MaxLogLines][192];
static int LogCount = 0;
void DeviceLog(const char *Tag, const char *Fmt, ...)
{
    char Body[160];
    va_list Args;
    va_start(Args, Fmt);
    vsnprintf(Body, sizeof(Body), Fmt, Args);
    va_end(Args);
    if (LogCount < MaxLogLines)
        std::snprintf(LogLines[LogCount], sizeof(LogLines[0]), "%s: %s", Tag, Body);
    LogCount++;
    std::printf("  log: %s: %s\n", Tag, Body);
}
static const char *LastLog() { return LogCount ? LogLines[(LogCount - 1) % MaxLogLines] : ""; }

// Any line logged since the start (the ring keeps the last MaxLogLines): a refusal is often
// followed by another line from the same request, so the assertion must not depend on which one
// happened to be last.
static bool LogContains(const char *Needle)
{
    for (int i = 0; i < LogCount && i < MaxLogLines; i++)
        if (std::strstr(LogLines[i], Needle)) return true;
    return false;
}

#ifdef USE_APP_INTERFACE
// The app link's back-pressure hooks (Core/Functions/AppInterface.h). The ring is always empty and
// always has room here: this test is about the range the device streams, not about the ring.
inline bool AppTxRoomFor(uint16_t) { return true; }
inline bool AppTxIdle() { return true; }
inline uint32_t AppTxDropped() { return 0; }
#endif

#include "Core/Functions/MemoryBackup.h" // SendResponse / SendFragTo / SendStatusTo
#include "Core/Services/Storage.h"       // StorageService::Handle - the real read and write paths

#include "fake_flash.h" // the 8192 B / 256 B-page store run.sh builds this test with

#include "check.h"

static const uint16_t CoreAddr = 0x0001;
static const uint16_t NodeAddr = 0x0003;

// The card's body: 4639 content bytes, i.e. 73 fragments at the documented 64-byte cap. The
// pattern is position-dependent so a fragment placed at the wrong offset is visible in the bytes,
// not just in the count.
static const uint32_t BodySize = 4639;
static const uint16_t Cap = MAX_FRAG_WORD_BYTES;
static const uint16_t Frags = (uint16_t)((BodySize + Cap - 1) / Cap);
static uint8_t Body[BodySize];
static void FillBody()
{
    for (uint32_t i = 0; i < BodySize; i++)
        Body[i] = (uint8_t)((i * 31u + (i >> 7) * 7u + 0x5A) & 0xFF);
}

static void Name8(char Out[8], const char *Text)
{
    memset(Out, ' ', 8);
    for (int i = 0; i < 8 && Text[i]; i++) Out[i] = Text[i];
}

static void ResetReplies() { ReplyCount = 0; }

static PacketFrame Frame(uint16_t Cid, uint16_t Trid, uint8_t Flags)
{
    PacketFrame F;
    memset(&F, 0, sizeof(F));
    F.Flags = Flags;
    F.Priority = DEFAULT_PRIORITY;
    F.IdSrc = CoreAddr;
    F.IdTgt = NodeAddr;
    F.Cmd = MakeService(ServiceType::Storage, Cid);
    F.Trid = Trid;
    return F;
}

static PacketFrame CreateRequest(const char *Name, uint32_t Size, uint16_t Trid)
{
    PacketFrame F = Frame(1, Trid, FLAG_REQACK);
    Name8((char *)F.Payload, Name);
    StoreUnaligned<uint32_t>(F.Payload + 8, Size);
    F.PayloadLen = 12;
    return F;
}

// A Storage CID 5 request. `Form` 8 is the OLD whole-file read (the name alone); 16 is the range
// form [Name][Offset][Length], where a Length of 0 means "the rest of the file".
static PacketFrame ReadRequest(const char *Name, uint16_t Trid, uint16_t Form = 8,
                               uint32_t Offset = 0, uint32_t Length = 0)
{
    PacketFrame F = Frame(5, Trid, FLAG_REQACK);
    Name8((char *)F.Payload, Name);
    F.PayloadLen = 8;
    if (Form == 16) {
        StoreUnaligned<uint32_t>(F.Payload + 8, Offset);
        StoreUnaligned<uint32_t>(F.Payload + 12, Length);
        F.PayloadLen = 16;
    }
    return F;
}

// The OLD write fragment: [frag info 4][name 8][content]. Fragment 0 opens the stream at byte 0.
static PacketFrame OldWriteFrag(const char *Name, uint16_t Index, uint16_t Trid,
                                const uint8_t *Data, uint16_t Len)
{
    PacketFrame F = Frame(6, Trid, (uint8_t)(FLAG_REQACK | FLAG_FRAG));
    WriteFragInfo(F.Payload, Index, Frags);
    Name8((char *)F.Payload + 4, Name);
    if (Len) memcpy(F.Payload + 12, Data, Len);
    F.PayloadLen = (uint8_t)(12 + Len);
    return F;
}

// The NEW write's OPEN: [Name 8][Offset 4][Length 4], FLAG_START, no frag info and no content.
static PacketFrame OpenWrite(const char *Name, uint32_t Offset, uint32_t Length, uint16_t Trid)
{
    PacketFrame F = Frame(6, Trid, (uint8_t)(FLAG_REQACK | FLAG_START));
    Name8((char *)F.Payload, Name);
    StoreUnaligned<uint32_t>(F.Payload + 8, Offset);
    StoreUnaligned<uint32_t>(F.Payload + 12, Length);
    F.PayloadLen = 16;
    return F;
}

// The NEW write fragment: [frag info 4][content] - no name; the stream is the TRID. Only the app
// target has this shape (the bus-only node serves the older write), so only its build uses it.
#ifdef USE_APP_INTERFACE
static PacketFrame NewWriteFrag(uint16_t Index, uint16_t Total, uint16_t Trid,
                                const uint8_t *Data, uint16_t Len)
{
    PacketFrame F = Frame(6, Trid, (uint8_t)(FLAG_REQACK | FLAG_FRAG));
    WriteFragInfo(F.Payload, Index, Total);
    if (Len) memcpy(F.Payload + 4, Data, Len);
    F.PayloadLen = (uint8_t)(4 + Len);
    return F;
}
#endif

struct Fragment
{
    uint16_t Index;
    uint16_t Total;
    bool Start;
    bool Stop;
    uint16_t ContentLen;
    uint8_t Content[256];
};

static Fragment Decoded[512];

// The fragments in [Replies], decoded in arrival order; replies that are not fragments (status
// answers) are counted apart so a status answer cannot be mistaken for a stream. `Named` is the
// reply shape the request asked for: the older reply carries the 8-byte name echo after the frag
// info, the range reply does not, and reading a range reply as if it did would put its content 8
// bytes off into whatever follows.
static int DecodeFragments(bool Named, int *StatusReplies = nullptr)
{
    int n = 0, Status = 0;
    const uint16_t NameLen = Named ? 8 : 0;
    for (int i = 0; i < ReplyCount && i < MaxReplies; i++) {
        const PacketFrame &R = Replies[i];
        if ((R.Flags & FLAG_TYPE) && !(R.Flags & FLAG_FRAG)) {
            Status++;
            continue;
        }
        if (n >= 512) break;
        Fragment &F = Decoded[n++];
        F.Index = (uint16_t)(R.Payload[0] | (R.Payload[1] << 8));
        F.Total = (uint16_t)(R.Payload[2] | (R.Payload[3] << 8));
        F.Start = (R.Flags & FLAG_START) != 0;
        F.Stop = (R.Flags & FLAG_STOP) != 0;
        F.ContentLen = (uint16_t)(R.PayloadLen - 4 - NameLen);
        if (F.ContentLen > Cap) F.ContentLen = Cap;
        memcpy(F.Content, R.Payload + 4 + NameLen, F.ContentLen);
    }
    if (StatusReplies) *StatusReplies = Status;
    return n;
}

static void DriveStream()
{
#ifdef USE_APP_INTERFACE
    // AppInterface::Pump drives the cursor once per pass; here we drive it until it stops
    // producing. The last pass also drains the owed completion line.
    for (int Pass = 0; Pass < 64; Pass++) {
        const int Before = ReplyCount;
        StorageSvc.StreamTick();
        if (ReplyCount == Before) break;
    }
#else
    // A node streams from the dispatch itself: nothing to pump.
#endif
}

static void Submit(PacketFrame Request)
{
    ResetReplies();
    StorageSvc.Handle(Request);
    DriveStream();
}

// Reads a whole file with the OLD (8-byte) form and copies its content into Out, placed by
// fragment index. Returns the content byte count the reply carried.
static int ReadWholeOldForm(const char *Name, uint16_t Trid, uint8_t *Out, uint32_t OutSize)
{
    Submit(ReadRequest(Name, Trid));
    const int n = DecodeFragments(true, nullptr);
    uint32_t Got = 0;
    for (int f = 0; f < n; f++) {
        const uint32_t Off = (uint32_t)Decoded[f].Index * Cap;
        for (uint16_t b = 0; b < Decoded[f].ContentLen && Off + b < OutSize; b++)
            Out[Off + b] = Decoded[f].Content[b];
        Got += Decoded[f].ContentLen;
    }
    return (int)Got;
}

int main()
{
    std::printf("  body %u B = %u fragments of %u content bytes; store %u B of %u B pages\n",
                (unsigned)BodySize, (unsigned)Frags, (unsigned)Cap, (unsigned)STORAGE_FLASH_SIZE,
                (unsigned)STORAGE_BLOCK_SIZE);
    FillBody();
    Storage.Init();
    CHECK(Storage.FileTableOffset != 0);

    // ---- 1. The body, written through the OLD write stream, with one fragment re-sent. ----
    Submit(CreateRequest("BODY", BodySize, 0xF001));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_SUCCESS);

    for (uint16_t i = 0; i < Frags; i++) {
        const uint32_t Off = (uint32_t)i * Cap;
        const uint16_t Len = (uint16_t)((BodySize - Off > Cap) ? Cap : (BodySize - Off));
        Submit(OldWriteFrag("BODY", i, (uint16_t)(0xF100 + i), Body + Off, Len));
        CHECK_EQ(ReplyCount, 1);
        CHECK_EQ(Replies[0].PayloadLen, 2); // the sequence ack
        CHECK_EQ((uint16_t)(Replies[0].Payload[0] | (Replies[0].Payload[1] << 8)), i);
        if (i == 10) {
            // The ack for fragment 10 was "lost": the sender sends the SAME fragment again. It must
            // be acknowledged with the same sequence and write nothing (a second write would move
            // the offset on and put fragment 11 at byte 1216 instead of 1152).
            Submit(OldWriteFrag("BODY", i, 0xF2FF, Body + Off, Len));
            CHECK_EQ(ReplyCount, 1);
            const uint16_t Again =
                (uint16_t)(Replies[0].Payload[0] | (Replies[0].Payload[1] << 8));
            CHECK_EQ(Replies[0].PayloadLen, 2);
            CHECK_EQ(Again, i);
            std::printf("  old write: fragment 10 re-sent, acked again as %u - %s\n", (unsigned)Again,
                        LastLog());
        }
    }

    // ---- 2. An out-of-order OLD fragment (one skipped) is refused. ----
    Submit(CreateRequest("HOLE", 256, 0xF300));
    CHECK(Replies[0].Flags & FLAG_SUCCESS);
    Submit(OldWriteFrag("HOLE", 0, 0xF301, Body, Cap));
    CHECK_EQ(Replies[0].PayloadLen, 2);
    Submit(OldWriteFrag("HOLE", 2, 0xF302, Body + 2 * Cap, Cap)); // 1 was "lost"
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    std::printf("  old write: fragment 2 after a lost 1: FLAG_FAIL, log: %s\n", LastLog());
    // The stream is still open and takes the fragment that was missing: a refusal does not end it.
    for (uint16_t i = 1; i < 4; i++) {
        Submit(OldWriteFrag("HOLE", i, (uint16_t)(0xF310 + i), Body + (uint32_t)i * Cap, Cap));
        CHECK(!(Replies[0].Flags & FLAG_FAIL));
        CHECK_EQ((uint16_t)(Replies[0].Payload[0] | (Replies[0].Payload[1] << 8)), i);
    }

    // ---- 3. The OLD 8-byte read: the whole file, fragment 0..72, NAME ECHO in every fragment. ----
    {
        static uint8_t Got[BodySize];
        const int n = ReadWholeOldForm("BODY", 0x4000, Got, BodySize);
        CHECK_EQ(n, (int)BodySize);
        CHECK_EQ(ReplyCount, Frags);
        CHECK_EQ(Decoded[0].Index, 0);
        CHECK(Decoded[0].Start);
        CHECK_EQ(Decoded[Frags - 1].Index, (int)Frags - 1);
        CHECK(Decoded[Frags - 1].Stop);
        CHECK_EQ(Decoded[0].Total, Frags);
        CHECK_EQ(memcmp(Got, Body, BodySize), 0);
        std::printf("  old read (8 B payload): %u byte(s) in %u fragment(s) of 4+8+%u B (name echo), "
                    "first %u%s, last %u%s, %u bytes exact\n", (unsigned)n, (unsigned)Frags,
                    (unsigned)Cap, (unsigned)Decoded[0].Index,
                    Decoded[0].Start ? " (START)" : "", (unsigned)Decoded[Frags - 1].Index,
                    Decoded[Frags - 1].Stop ? " (STOP)" : "", (unsigned)BodySize);
    }

    // ---- 4/5. THE NEW READ: a range, without the name ----
    const uint16_t Lost = 40;
    const uint32_t LostByte = (uint32_t)Lost * Cap;
    int n = 0;
#ifdef USE_APP_INTERFACE
    static Fragment Whole[256];
    static Fragment Tail[256];
    int TailN = 0;
    // Fragment 40 is made to drop (the reader simply does not keep it) and the reader re-requests
    // from byte 2560 - the first byte it does not hold.
    Submit(ReadRequest("BODY", 0x4001, 16, 0, 0));
    {
        int Status = 0;
        n = DecodeFragments(false, &Status);
        for (int i = 0; i < n && i < 256; i++) Whole[i] = Decoded[i];
        CHECK_EQ(Status, 0);
        CHECK_EQ(n, Frags);
        CHECK_EQ(Whole[0].Index, 0);
        CHECK_EQ(Whole[0].ContentLen, Cap);
        CHECK_EQ(Whole[0].Total, Frags);
    }
    Submit(ReadRequest("BODY", 0x4002, 16, LostByte, 0));
    {
        int Status = 0;
        TailN = DecodeFragments(false, &Status);
        for (int i = 0; i < TailN && i < 256; i++) Tail[i] = Decoded[i];
        CHECK_EQ(Status, 0);
        CHECK_EQ(TailN, Frags - Lost);        // 33: the resumed tail and nothing before it
        CHECK_EQ(Tail[0].Index, Lost);        // NOT 0: the reply begins where the request named
        CHECK(Tail[0].Start);                 // the stream's first fragment, wherever it is
        CHECK_EQ(Tail[TailN - 1].Index, (int)Frags - 1);
        CHECK(Tail[TailN - 1].Stop);
        CHECK_EQ(Tail[0].Total, Frags);       // the file's own numbering
        // The range reply carries NO name: content begins at payload + 4, so fragment 40's first
        // byte is the content byte the tarried request asked for - not an echo of "BODY".
        CHECK_EQ(Tail[0].ContentLen, Cap);
        CHECK_EQ(memcmp(Tail[0].Content, Body + LostByte, Cap), 0);
        std::printf("  range read (16 B payload, byte %u): %d of %u fragment(s), first %u%s, last "
                    "%u%s, no name echo (content at payload+4)\n", (unsigned)LostByte, TailN,
                    (unsigned)Frags, (unsigned)Tail[0].Index, Tail[0].Start ? " (START)" : "",
                    (unsigned)Tail[TailN - 1].Index, Tail[TailN - 1].Stop ? " (STOP)" : "");
    }
    std::printf("  device log: %s\n", LastLog());
    CHECK(LogContains("range byte 2560"));
    CHECK(LogContains("fragment 40..72 of 73"));

    // The reader's assembled bytes: attempt 1 without fragment 40, then the resumed tail. The hole
    // is healed by 33 fragments, where a whole-file re-read moves 73.
    {
        static uint8_t Assembled[BodySize];
        memset(Assembled, 0, sizeof(Assembled));
        for (int f = 0; f < n; f++) {
            if (Whole[f].Index == Lost) continue;
            memcpy(Assembled + (uint32_t)Whole[f].Index * Cap, Whole[f].Content,
                   Whole[f].ContentLen);
        }
        for (int i = 0; i < TailN; i++)
            memcpy(Assembled + (uint32_t)Tail[i].Index * Cap, Tail[i].Content, Tail[i].ContentLen);
        CHECK_EQ(memcmp(Assembled, Body, BodySize), 0);
        uint32_t SentBytes = 0;
        for (int i = 0; i < TailN; i++) SentBytes += Tail[i].ContentLen;
        std::printf("  hole healed: %u byte(s) re-sent where a whole re-read sends %u\n",
                    (unsigned)SentBytes, (unsigned)BodySize);
    }

    // The completion line counts what THIS stream sent (33), not what the file holds (73).
    DeviceStatus.UptimeMs += 1000;
    StorageSvc.StreamTick();
    std::printf("  device log: %s\n", LastLog());
    CHECK(LogContains("33 frag(s) out"));

    // A BOUNDED range: byte 2560 for 128 bytes answers fragments 40 and 41 only.
    Submit(ReadRequest("BODY", 0x4003, 16, LostByte, 128));
    n = DecodeFragments(false);
    CHECK_EQ(n, 2);
    CHECK_EQ(Decoded[0].Index, Lost);
    CHECK(Decoded[0].Start);
    CHECK_EQ(Decoded[1].Index, Lost + 1);
    CHECK(Decoded[1].Stop);
    CHECK_EQ(memcmp(Decoded[0].Content, Body + LostByte, Cap), 0);
    CHECK_EQ(memcmp(Decoded[1].Content, Body + LostByte + Cap, Cap), 0);
    std::printf("  bounded range (byte %u, 128 B): %d fragment(s) %u..%u, content exact\n",
                (unsigned)LostByte, n, (unsigned)Decoded[0].Index, (unsigned)Decoded[1].Index);

    // A length that runs past the end is clamped to the file, and the log says so.
    Submit(ReadRequest("BODY", 0x4004, 16, LostByte, 0xFFFF));
    n = DecodeFragments(false);
    CHECK_EQ(n, Frags - Lost);
    CHECK(LogContains("runs past the end"));
    std::printf("  read length past the end: clamped, %d fragment(s) %u..%u - %s\n", n,
                (unsigned)Decoded[0].Index, (unsigned)Decoded[n - 1].Index, LastLog());

    // A range at or past the end is refused, never streamed.
    Submit(ReadRequest("BODY", 0x4005, 16, BodySize, 0));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    CHECK_EQ(Replies[0].PayloadLen, 0);
    std::printf("  range at the end (byte %u): FLAG_FAIL, log: %s\n", (unsigned)BodySize, LastLog());

    Submit(ReadRequest("BODY", 0x4006, 16, BodySize + 5000, 64));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
#else
    // A bus-only node has NO range form: Offset/Length are ignored and the reply is the whole file
    // from fragment 0 WITH the name echo - the fallback an older firmware gives, which a requester
    // without the StorageRange capability has to expect (it sees fragment 0 where it asked for 40).
    Submit(ReadRequest("BODY", 0x4001, 16, LostByte, 0));
    {
        int Status = 0;
        n = DecodeFragments(true, &Status);
        CHECK_EQ(Status, 0);
        CHECK_EQ(n, Frags);
        CHECK_EQ(Decoded[0].Index, 0);
        CHECK(Decoded[0].Start);
        CHECK_EQ(memcmp(Decoded[0].Content, Body, Cap), 0);
        std::printf("  range request on a bus-only node: ignored, %d fragment(s) from index %u with "
                    "the name echo (the requester's fallback)\n", n, (unsigned)Decoded[0].Index);
    }
#endif

    // ---- 6. A payload that is neither form (name + offset, no length) is refused. ----
#ifdef USE_APP_INTERFACE
    {
        PacketFrame F = Frame(5, 0x4007, FLAG_REQACK);
        Name8((char *)F.Payload, "BODY");
        StoreUnaligned<uint32_t>(F.Payload + 8, 2560);
        F.PayloadLen = 12;
        Submit(F);
        CHECK_EQ(ReplyCount, 1);
        CHECK(Replies[0].Flags & FLAG_FAIL);
        std::printf("  read with a 12 B payload (neither form): FLAG_FAIL, log: %s\n", LastLog());
    }
#else
    // A bus-only node has ONE read form, and it is the older one: a 16-byte request is read with
    // the bytes after the name ignored (scene 4 above). It carries no opened-write form either, so
    // its gate refuses an OPEN packet outright rather than reading a file name as fragment info -
    // and a name-less fragment is not a shape it has, so its "name" is refused as a name change.
    {
        Submit(OpenWrite("BODY", 0, 0, 0x4009));
        CHECK_EQ(ReplyCount, 1);
        CHECK(Replies[0].Flags & FLAG_FAIL);
        CHECK(LogContains("refused an unreadable request: cid=6"));
        std::printf("  open packet on a bus-only node: FLAG_FAIL - %s\n", LastLog());
    }
#endif

    // The absent name still answers FAIL with no payload (the app's `FileReadFault.absent`).
    Submit(ReadRequest("NOPE", 0x4008));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    CHECK_EQ(Replies[0].PayloadLen, 0);

    // ---- 7. THE NEW WRITE: open byte 128 for 128 bytes, then two name-less fragments. ----
#ifdef USE_APP_INTERFACE
    // The file is created EMPTY (erased flash reads 0xFF) and the bounded write is the only thing
    // written to it, so "it touched nothing outside its range" is a byte comparison: every byte of
    // the file outside 128..255 must still read 0xFF. (A NOR write can only clear bits, so writing
    // a pattern over an existing one would compare as an AND - a fact about the medium, not about
    // the range rule; this is why the file is left erased here.)
    static const uint32_t RangeSize = 512;
    Submit(CreateRequest("RANG", RangeSize, 0x5000));
    CHECK(Replies[0].Flags & FLAG_SUCCESS);
    {
        static uint8_t Fresh[RangeSize];
        CHECK_EQ(ReadWholeOldForm("RANG", 0x5200, Fresh, RangeSize), (int)RangeSize);
        uint32_t Erased = 0;
        for (uint32_t i = 0; i < RangeSize; i++) if (Fresh[i] == 0xFF) Erased++;
        CHECK_EQ(Erased, RangeSize);
    }

    // The patch bytes all differ from 0xFF, so every byte of the range is visible in the read back.
    static uint8_t Patch[128];
    for (uint32_t i = 0; i < sizeof(Patch); i++) Patch[i] = (uint8_t)(0x11 + i);

    Submit(OpenWrite("RANG", 128, sizeof(Patch), 0x5300));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_SUCCESS); // the open is acknowledged
    CHECK_EQ(Replies[0].PayloadLen, 0);
    std::printf("  open 'RANG' at byte 128 for %u B: %s\n", (unsigned)sizeof(Patch),
                (Replies[0].Flags & FLAG_SUCCESS) ? "SUCCESS" : "?");

    // Two fragments numbered 2 and 3 - the file's own numbering, as reads are numbered - and no
    // name in either: content begins at payload + 4.
    Submit(NewWriteFrag(2, Frags, 0x5301, Patch, Cap));
    CHECK_EQ(ReplyCount, 1);
    CHECK(!(Replies[0].Flags & FLAG_FAIL));
    CHECK_EQ(Replies[0].PayloadLen, 2);
    CHECK_EQ((uint16_t)(Replies[0].Payload[0] | (Replies[0].Payload[1] << 8)), 2);
    Submit(NewWriteFrag(3, Frags, 0x5302, Patch + Cap, Cap));
    CHECK_EQ(ReplyCount, 1);
    CHECK(!(Replies[0].Flags & FLAG_FAIL));
    CHECK_EQ((uint16_t)(Replies[0].Payload[0] | (Replies[0].Payload[1] << 8)), 3);
    {
        static uint8_t After[RangeSize];
        CHECK_EQ(ReadWholeOldForm("RANG", 0x5303, After, RangeSize), (int)RangeSize);
        uint32_t Inside = 0, Outside = 0;
        for (uint32_t i = 0; i < RangeSize; i++) {
            const bool InRange = (i >= 128 && i < 128 + sizeof(Patch));
            if (InRange) Inside += (After[i] == Patch[i - 128]);
            else Outside += (After[i] == 0xFF);
        }
        CHECK_EQ(Inside, sizeof(Patch));
        CHECK_EQ(Outside, RangeSize - sizeof(Patch));
        std::printf("  read back after the bounded write: %u of %u byte(s) inside 128..255 are the "
                    "patch, %u of %u byte(s) outside are untouched (0xFF)\n", (unsigned)Inside,
                    (unsigned)sizeof(Patch), (unsigned)Outside,
                    (unsigned)(RangeSize - sizeof(Patch)));
    }

    // ---- 8. Content past the declared Length is REFUSED, and the log names the overrun. ----
    Submit(OpenWrite("RANG", 384, 32, 0x5400));
    CHECK(Replies[0].Flags & FLAG_SUCCESS);
    Submit(NewWriteFrag(6, Frags, 0x5401, Patch, Cap)); // 64 B where only 32 B may be written
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    CHECK(LogContains("past its end at 416"));
    std::printf("  write past the declared length: FLAG_FAIL - %s\n", LastLog());
    // ... and the same stream then takes the bytes that do fit, at the same offset.
    Submit(NewWriteFrag(6, Frags, 0x5402, Patch, 32));
    CHECK_EQ(ReplyCount, 1);
    CHECK(!(Replies[0].Flags & FLAG_FAIL));
    {
        static uint8_t After[RangeSize];
        CHECK_EQ(ReadWholeOldForm("RANG", 0x5403, After, RangeSize), (int)RangeSize);
        CHECK_EQ(memcmp(After + 384, Patch, 32), 0);
        uint32_t Past = 0;
        for (uint32_t i = 416; i < RangeSize; i++) Past += (After[i] == 0xFF);
        CHECK_EQ(Past, RangeSize - 416);
    }

    // ---- 9. An OPEN while a stream is unfinished is refused, not merged. ----
    Submit(OpenWrite("RANG", 448, 64, 0x5500));
    CHECK(Replies[0].Flags & FLAG_SUCCESS);
    ResetReplies();
    StorageSvc.Handle(OpenWrite("HOLE", 0, 0, 0x5501));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    std::printf("  second open while 'RANG' is unfinished: FLAG_FAIL - %s\n", LastLog());
    // The first stream is untouched by the refusal: its fragment still lands at byte 448.
    Submit(NewWriteFrag(7, Frags, 0x5502, Patch, Cap));
    CHECK(!(Replies[0].Flags & FLAG_FAIL));
    {
        static uint8_t After[RangeSize];
        CHECK_EQ(ReadWholeOldForm("RANG", 0x5503, After, RangeSize), (int)RangeSize);
        CHECK_EQ(memcmp(After + 448, Patch, Cap), 0);
    }
    // ... and a stream that has written its declared range is no longer active: the next write
    // opens freely.
    Submit(OpenWrite("HOLE", 0, 0, 0x5504));
    CHECK(Replies[0].Flags & FLAG_SUCCESS);
    std::printf("  open after the previous stream finished: SUCCESS (a complete stream is not "
                "active)\n");
#else
    // A bus-only node serves the OLDER write only, and its bound is the file's own end (there is
    // no declared Length to bound at): a fragment reaching past it is refused, and the stream that
    // refused it still takes the bytes that fit - the same rule, the older shape.
    Submit(CreateRequest("TAIL", 32, 0x5000));
    CHECK(Replies[0].Flags & FLAG_SUCCESS);
    Submit(OldWriteFrag("TAIL", 0, 0x5001, Body, 32));
    CHECK_EQ(ReplyCount, 1);
    CHECK(!(Replies[0].Flags & FLAG_FAIL));
    Submit(OldWriteFrag("TAIL", 1, 0x5002, Body + 32, Cap)); // 64 B where 0 remain
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    CHECK(LogContains("write 'TAIL    ' fragment past the end at 32"));
    std::printf("  old write past the file's end: FLAG_FAIL - %s\n", LastLog());
#endif

    std::printf("  %d check(s), %d failure(s)\n", checks, failures);
    return failures ? 1 : 0;
}
