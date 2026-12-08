// Host-side test for the read's RANGE form and the write's re-sent fragment (card t_faedbd60).
//
// The defect the card names: Storage CID 5 asks a file BY NAME, so one fragment lost on the app
// link cost the whole file - a 4639 B body is 73 fragments, and the re-request went back into the
// same 24 KiB transmit ring that had just dropped one. The device's read cursor already keeps a
// byte offset and a fragment counter; the only thing missing was a way for the request to say
// "begin here".
//
// What this test drives is the real `StorageService::Handle` over the real `StorageBlockFS` on a
// fake NOR flash, in BOTH shapes the tree builds:
//   * the app target's resumable cursor (USE_APP_INTERFACE, driven by StreamTick as
//     AppInterface::Pump does), and
//   * the bus-only node's single-dispatch stream (no USE_APP_INTERFACE),
// which run.sh builds from this one source. The geometry is 8192 B of 256 B pages - big enough to
// hold the card's 4639 B body, unlike the DAS's 512 B - so the fragment counts below are the ones
// a real `.TABLE`/script-body read produces (73 fragments of 64 content bytes).
//
// The scenes, in order:
//   1. the body is WRITTEN through the write stream, in 64 B fragments - including a fragment the
//      sender re-sends because its ack was lost, which must be acked AGAIN and not written twice
//      (a second write would advance the offset and shift every later fragment);
//   2. an out-of-order fragment (one skipped) is refused - the chunk after a lost one is never
//      written over the hole;
//   3. a whole-file read (the 8-byte name-only request, the form every requester sends today)
//      returns 73 fragments, START on 0, STOP on 72, and the file's bytes;
//   4. THE CARD: fragment 40 is made to drop (the reader simply does not keep it), the reader
//      re-requests from byte 2560 - the first byte it does not hold - and the device answers with
//      fragments 40..72 only, numbered in the file's own numbering, with START on 40. The bytes
//      from the two attempts concatenate to the file, byte for byte: the hole is HEALED, not
//      re-read;
//   5. the log line a rig log would quote, printed with the resume's own numbers;
//   6. a range at or past the end is refused with FLAG_FAIL (never streamed), and an unaligned
//      offset is served from the fragment that contains it;
//   7. the fallback: an 8-byte request is still a whole-file read starting at fragment 0 - what an
//      older firmware does with the four extra bytes, and what the requester can see in the first
//      fragment's index.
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

// Every line the firmware logs, in order: the resume line the card asks for is quoted from here.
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

static PacketFrame CreateRequest(const char *Name, uint32_t Size, uint16_t Trid)
{
    PacketFrame F;
    memset(&F, 0, sizeof(F));
    F.Flags = FLAG_REQACK;
    F.Priority = DEFAULT_PRIORITY;
    F.IdSrc = CoreAddr;
    F.IdTgt = NodeAddr;
    F.Cmd = MakeService(ServiceType::Storage, 1);
    F.Trid = Trid;
    Name8((char *)F.Payload, Name);
    StoreUnaligned<uint32_t>(F.Payload + 8, Size);
    F.PayloadLen = 12;
    return F;
}

// A Storage CID 5 request. Without `From` it is the 8-byte name-only form (whole file, the form
// every requester sends today); with `From` the u32 start offset follows the name (12 B payload).
static PacketFrame ReadRequest(const char *Name, uint16_t Trid, bool HasFrom = false,
                               uint32_t From = 0)
{
    PacketFrame F;
    memset(&F, 0, sizeof(F));
    F.Flags = FLAG_REQACK;
    F.Priority = DEFAULT_PRIORITY;
    F.IdSrc = CoreAddr;
    F.IdTgt = NodeAddr;
    F.Cmd = MakeService(ServiceType::Storage, 5);
    F.Trid = Trid;
    Name8((char *)F.Payload, Name);
    F.PayloadLen = 8;
    if (HasFrom) {
        StoreUnaligned<uint32_t>(F.Payload + 8, From);
        F.PayloadLen = 12;
    }
    return F;
}

// One write-stream fragment: [frag info 4][name 8][content].
static PacketFrame WriteFrag(uint16_t Index, uint16_t Trid)
{
    const uint32_t Off = (uint32_t)Index * Cap;
    const uint16_t Len = (uint16_t)((BodySize - Off > Cap) ? Cap : (BodySize - Off));
    PacketFrame F;
    memset(&F, 0, sizeof(F));
    F.Flags = FLAG_REQACK | FLAG_FRAG;
    F.Priority = DEFAULT_PRIORITY;
    F.IdSrc = CoreAddr;
    F.IdTgt = NodeAddr;
    F.Cmd = MakeService(ServiceType::Storage, 6);
    F.Trid = Trid;
    WriteFragInfo(F.Payload, Index, Frags);
    Name8((char *)F.Payload + 4, "BODY");
    memcpy(F.Payload + 12, Body + Off, Len);
    F.PayloadLen = (uint8_t)(12 + Len);
    return F;
}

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
// answers) are counted apart so a status answer cannot be mistaken for a stream.
static int DecodeFragments(int *StatusReplies = nullptr)
{
    int n = 0, Status = 0;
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
        F.ContentLen = (uint16_t)(R.PayloadLen - 12); // 4 frag info + 8 name echo
        if (F.ContentLen > Cap) F.ContentLen = Cap;
        memcpy(F.Content, R.Payload + 12, F.ContentLen);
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

int main()
{
    std::printf("  body %u B = %u fragments of %u content bytes; store %u B of %u B pages\n",
                (unsigned)BodySize, (unsigned)Frags, (unsigned)Cap, (unsigned)STORAGE_FLASH_SIZE,
                (unsigned)STORAGE_BLOCK_SIZE);
    FillBody();
    Storage.Init();
    CHECK(Storage.FileTableOffset != 0);

    // ---- 1. The body, written through the write stream, with one fragment re-sent. ----
    Submit(CreateRequest("BODY", BodySize, 0xF001));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_SUCCESS);

    uint16_t Trid = 0xF100;
    for (uint16_t i = 0; i < Frags; i++) {
        Submit(WriteFrag(i, Trid));
        CHECK_EQ(ReplyCount, 1);
        CHECK_EQ(Replies[0].PayloadLen, 2); // the sequence ack
        CHECK_EQ((uint16_t)(Replies[0].Payload[0] | (Replies[0].Payload[1] << 8)), i);
        if (i == 10) {
            // The ack for fragment 10 was "lost": the sender sends the SAME fragment again. It must
            // be acknowledged with the same sequence and write nothing (a second write would move
            // the offset on and put fragment 11 at byte 1216 instead of 1152).
            Submit(WriteFrag(i, (uint16_t)(Trid + 1)));
            CHECK_EQ(ReplyCount, 1);
            const uint16_t Again =
                (uint16_t)(Replies[0].Payload[0] | (Replies[0].Payload[1] << 8));
            CHECK_EQ(Replies[0].PayloadLen, 2);
            CHECK_EQ(Again, i);
            std::printf("  fragment 10 re-sent: acked again as %u, log: %s\n", (unsigned)Again,
                        LastLog());
        }
    }

    // The bytes are the proof that the re-sent fragment was not written twice: any double advance
    // leaves a 64-byte hole of 0xFF and shifts the tail by one fragment.
    Submit(ReadRequest("BODY", 0x2000));
    {
        int Status = 0;
        const int n = DecodeFragments(&Status);
        CHECK_EQ(n, Frags);
        CHECK_EQ(Status, 0);
        uint32_t Bad = 0;
        for (int f = 0; f < n; f++) {
            const uint32_t Off = (uint32_t)Decoded[f].Index * Cap;
            for (uint16_t b = 0; b < Decoded[f].ContentLen; b++)
                if (Decoded[f].Content[b] != Body[Off + b]) Bad++;
        }
        CHECK_EQ(Bad, 0);
        std::printf("  written body read back: %d fragment(s), %u byte(s) differ from what was "
                    "written\n", n, (unsigned)Bad);
    }

    // ---- 2. An out-of-order write fragment (one skipped) is refused. ----
    Submit(WriteFrag(0, 0x3000)); // opens the stream at 0
    CHECK_EQ(Replies[0].PayloadLen, 2);
    Submit(WriteFrag(2, 0x3001)); // 1 was "lost": 2 must not be written over the hole
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    std::printf("  write fragment 2 after a lost 1: FLAG_FAIL, log: %s\n", LastLog());

    // ---- 3. The whole-file read: 73 fragments, START on 0, STOP on 72, the file's bytes. ----
    static Fragment Whole[256];
    Submit(ReadRequest("BODY", 0x4000));
    {
        int Status = 0;
        const int n = DecodeFragments(&Status);
        CHECK_EQ(n, Frags);
        CHECK_EQ(Status, 0);
        for (int i = 0; i < n; i++) Whole[i] = Decoded[i];
        CHECK_EQ(Whole[0].Index, 0);
        CHECK(Whole[0].Start);
        CHECK_EQ(Whole[n - 1].Index, (int)Frags - 1);
        CHECK(Whole[n - 1].Stop);
        CHECK_EQ(Whole[0].Total, Frags);
        std::printf("  whole read: %d fragment(s), first %u%s, last %u%s, total %u\n", n,
                    (unsigned)Whole[0].Index, Whole[0].Start ? " (START)" : "",
                    (unsigned)Whole[n - 1].Index, Whole[n - 1].Stop ? " (STOP)" : "",
                    (unsigned)Whole[0].Total);
    }

    // ---- 4. THE CARD: fragment 40 is lost, the read resumes from byte 2560. ----
    const uint16_t Lost = 40;
    const uint32_t LostByte = (uint32_t)Lost * Cap;
    int n = 0;
#ifdef USE_APP_INTERFACE
    static Fragment Tail[256];
    Submit(ReadRequest("BODY", 0x4001, true, LostByte));
    {
        int Status = 0;
        n = DecodeFragments(&Status);
        for (int i = 0; i < n; i++) Tail[i] = Decoded[i];
        CHECK_EQ(n, Frags - Lost);
        CHECK_EQ(Status, 0);
        CHECK_EQ(Tail[0].Index, Lost); // NOT 0: the reply begins where the request named
        CHECK(Tail[0].Start);          // the stream's first fragment, wherever it is in the file
        CHECK_EQ(Tail[n - 1].Index, (int)Frags - 1);
        CHECK(Tail[n - 1].Stop);
        CHECK_EQ(Tail[0].Total, Frags); // the file's own numbering: an index means the same bytes
    }

    // The reader's assembled bytes: attempt 1 without fragment 40, then the resumed tail. The hole
    // is healed by 33 fragments, where a whole-file re-read moves 73.
    {
        uint8_t Assembled[BodySize];
        memset(Assembled, 0, sizeof(Assembled));
        for (int f = 0; f < Frags; f++) {
            if (f == Lost) continue;
            for (int k = 0; k < Frags; k++)
                if (Whole[k].Index == f) {
                    memcpy(Assembled + (uint32_t)f * Cap, Whole[k].Content, Whole[k].ContentLen);
                    break;
                }
        }
        for (int i = 0; i < n; i++)
            memcpy(Assembled + (uint32_t)Tail[i].Index * Cap, Tail[i].Content, Tail[i].ContentLen);
        CHECK_EQ(memcmp(Assembled, Body, BodySize), 0);
        uint32_t SentBytes = 0;
        for (int i = 0; i < n; i++) SentBytes += Tail[i].ContentLen;
        std::printf("  resume from byte %u: %d of %u fragment(s), %u byte(s) re-sent where a "
                    "whole re-read sends %u\n", (unsigned)LostByte, n, (unsigned)Frags,
                    (unsigned)SentBytes, (unsigned)BodySize);
    }
    std::printf("  device log: %s\n", LastLog());
    CHECK(std::strstr(LastLog(), "resumes at byte 2560 (fragment 40/73)") != nullptr);

    // The completion line is owed once the reply has left the link; it must count what THIS stream
    // sent (33), not what the file holds (73).
    DeviceStatus.UptimeMs += 1000;
    StorageSvc.StreamTick();
    std::printf("  device log: %s\n", LastLog());
    CHECK(std::strstr(LastLog(), "33 frag(s) out") != nullptr);

    // ---- 5. A range at or past the end is refused, never streamed. ----
    Submit(ReadRequest("BODY", 0x4002, true, BodySize));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    CHECK_EQ(Replies[0].PayloadLen, 0);
    std::printf("  read from the end (byte %u): FLAG_FAIL, log: %s\n", (unsigned)BodySize,
                LastLog());

    Submit(ReadRequest("BODY", 0x4003, true, BodySize + 5000));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);

    // ---- 6. An unaligned offset is served from the fragment that contains it. ----
    Submit(ReadRequest("BODY", 0x4004, true, LostByte + 1));
    n = DecodeFragments();
    CHECK_EQ(n, Frags - Lost);
    CHECK_EQ(Decoded[0].Index, Lost);
    CHECK(Decoded[0].Start);
    std::printf("  unaligned request (byte %u): served from fragment %u, byte %u\n",
                (unsigned)(LostByte + 1), (unsigned)Decoded[0].Index,
                (unsigned)((uint32_t)Decoded[0].Index * Cap));
#else
    // A bus-only node has NO range form (Core/Services/Storage.h, the CID 5 node branch): the four
    // bytes after the name are ignored and the reply is the whole file from fragment 0. That is
    // the same answer an OLDER firmware gives, which is the fallback the requester must name once
    // - it can see it, because the first fragment's index is 0 where it asked for 40.
    Submit(ReadRequest("BODY", 0x4001, true, LostByte));
    n = DecodeFragments();
    CHECK_EQ(n, Frags);
    CHECK_EQ(Decoded[0].Index, 0);
    CHECK(Decoded[0].Start);
    std::printf("  range request on a bus-only node: ignored, %d fragment(s) from index %u "
                "(the requester's fallback)\n", n, (unsigned)Decoded[0].Index);

    // The same bytes of the body arrive, so a requester that ignores the fallback is not
    // corrupted - only given more than it asked for.
    {
        uint32_t Bad = 0;
        for (int f = 0; f < n; f++) {
            const uint32_t Off = (uint32_t)Decoded[f].Index * Cap;
            for (uint16_t b = 0; b < Decoded[f].ContentLen; b++)
                if (Decoded[f].Content[b] != Body[Off + b]) Bad++;
        }
        CHECK_EQ(Bad, 0);
    }
#endif

    // ---- 7. The 8-byte form is still a whole-file read (the fallback an older firmware gives). ----
    Submit(ReadRequest("BODY", 0x4005));
    n = DecodeFragments();
    CHECK_EQ(n, Frags);
    CHECK_EQ(Decoded[0].Index, 0);
    CHECK(Decoded[0].Start);
    std::printf("  name-only request (8 B payload): %d fragment(s) from index %u\n", n,
                (unsigned)Decoded[0].Index);

    // The absent name still answers FAIL with no payload (the app's `FileReadFault.absent`).
    Submit(ReadRequest("NOPE", 0x4006));
    CHECK_EQ(ReplyCount, 1);
    CHECK(Replies[0].Flags & FLAG_FAIL);
    CHECK_EQ(Replies[0].PayloadLen, 0);

    std::printf("  %d check(s), %d failure(s)\n", checks, failures);
    return failures ? 1 : 0;
}
