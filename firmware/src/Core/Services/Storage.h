#pragma once

#include "Core/Functions/Packet.h"
#include "Core/Functions/Storage.h"
#include "Core/Functions/BusRepeat.h" // a retransmitted file-table command must not execute twice

// App-link hooks the streamed read asks about (Core/Functions/AppInterface.h). Declared inline
// here because a service header is parsed before the link's own header; a target without an app
// link (the DAS) never references them, so they are only declared where the link is built.
#ifdef USE_APP_INTERFACE
inline bool AppTxRoomFor(uint16_t Bytes); // one whole fragment fits on a live link
inline bool AppTxIdle();                  // the ring owes the app nothing
inline uint32_t AppTxDropped();           // frames the ring refused since boot
#endif

// How many fragments one app-task pass may emit. A fragment is 88 B on the wire, and the BLE
// notify path carries one notification per AppBLETick, so the pass is capped rather than run to
// the ring's edge: eight fragments per pass keeps a whole-file reply flowing at the loop rate
// (~85 kB/s at the measured ~6 ms pass) without holding the pass open.
#define APP_STREAM_FRAGS_PER_PASS 8

// Storage service (Docs/Services/Storage.md): the file commands (format, create, delete,
// resize, rename, read/write streams). The filesystem itself is StorageBlockFS behind the
// `Storage` global; this class owns the service's own stream state.
class StorageService
{
public:
    bool Handle(const PacketFrame &Frame); // CID dispatch; true if consumed

#ifdef USE_APP_INTERFACE
    // Advances an open file read by up to APP_STREAM_FRAGS_PER_PASS fragments (called once per
    // app-task pass from AppInterface.Pump). A fragment is only produced when the link can take
    // it, so the remainder waits in the cursor instead of being dropped.
    void StreamTick();

    // Abandons an open read: the link went away, so its remaining fragments have no reader.
    void StreamAbort();
#endif

private:
    // The in-flight fragmented write: the name travels in every fragment and must not change
    // mid-stream; the sequence and offset resume across fragments.
    char WriteName[8] = {0};
    bool WriteActive = false;
    uint16_t WriteSeq = 0;
    uint32_t WriteOff = 0;

#ifdef USE_APP_INTERFACE
    // The in-flight fragmented READ (Docs 03.05): a resumable cursor.
    //
    // A whole-file reply used to be emitted from one handler call, back to back. When the reply
    // was bigger than the app link's TX ring, Send() refused the frames that did not fit and the
    // tail - including the STOP fragment - was dropped, so the app's reassembler never completed
    // a whole-`.TABLE` read. The read now keeps its position here and emits fragments a few per
    // app-task pass; the current fragment is built only when the ring has room for it, and
    // nothing is ever refused.
    //
    // ONE RETRY RULE, the read's half (card t_faedbd60). A read is a RANGE of the file: the
    // request names the first content byte it still needs (`StorageReadFrom`), and the reply keeps
    // the file's own fragment numbering, so fragment `i` always carries content bytes
    // `[i*Cap, (i+1)*Cap)` wherever the range began. A requester that lost a fragment therefore
    // re-asks for the range starting at the first byte it does not hold, and every byte it already
    // has stays valid; it never has to read the whole file again, and never lands in the ring that
    // just dropped a fragment. The three ways a transfer can fail are named once, in the app's
    // terms, because each needs a different answer: `queueTimeout` (nothing was ever sent - the
    // link, not the device), `fragmentHole` (the stream started and lost a fragment - ask again
    // from that fragment), `stopMissing` (the stream ended without its STOP - ask again from the
    // last fragment the requester holds). A device that does not carry this form (an older
    // firmware) ignores the 4 bytes after the name and streams from byte 0, which the requester
    // can see in the first fragment's index; that fallback is the requester's to name, once.
    //
    // One cursor, one file: a new Read request supersedes an open stream (the old cursor is
    // dropped - its remaining fragments are never sent - and the new reply starts at the range's
    // own first fragment under its own TRID, so the app cannot mix the two). A link disconnect
    // abandons the stream through StreamAbort(); a later request re-reads from wherever it names.
    //
    // The request frame itself is not kept (a PacketFrame is 128 B): only the fields a reply
    // echoes are, and SendFragTo() builds the frame from them.
    //
    // Only an app target compiles this: a bus-only node has no ring to overrun, so it streams from
    // the dispatch as before and must not spend RAM on a cursor it cannot use (the DAS sits at
    // statics + stack = its whole 2 kB). Both paths read their start offset through the same
    // StorageReadFrom(), so the range form has one meaning.
    struct ReadStream
    {
        bool Active = false;
        bool Ack = false;    // the request set REQACK (a failure answer may be sent)
        bool Report = false; // a completion line is owed once the reply has left the link
        uint8_t Pad = 0;
        char Name[8] = {0};
        uint32_t Start = 0;   // flash offset of content byte 0
        uint32_t Size = 0;    // content bytes
        uint16_t Cap = 0;     // content bytes per fragment
        uint16_t Frag = 0;    // next fragment index to emit
        uint16_t First = 0;   // fragment index this stream started at (0 = whole file)
        uint16_t Total = 1;   // fragment count
        uint16_t Tgt = 0;     // the requester's address (echoed into every reply)
        uint16_t Cmd = 0;     // its CMD
        uint16_t Trid = 0;    // its TRID
        uint32_t ReportAt = 0; // UptimeMs after which the completion line may go out
    } Read;

    bool BeginRead(const PacketFrame &Frame);
    bool EmitReadFragment(); // false: the pass must yield, or the stream ended
#endif
};

// One instance per binary, in Core/Services/ (the FS global `Storage` is a different object).
StorageService StorageSvc;

// The fragment count of a whole-file read, and the refusal when the wire cannot express it.
// One helper for both read paths - the app target's resumable stream (BeginRead) and the node's
// single-dispatch stream - because the count, the overflow refusal and the Failed answer must be
// the same on both or a file too large to stream fails differently on a core and on a node.
//
// Docs 03.05: "maximum 64 byte stream fragment"; the name travels in EVERY fragment (B12), so a
// fragment carries [frag info][name echo (8)][content]. Counted without the `+ Cap - 1` form: an
// untrusted FileSize near 0xFFFFFFFF overflows it, and a uint16 cast then wraps the total. The
// requester is handed a fragment count matching neither the file nor the stream, the offset runs
// past the end, and the length underflows into a large read of whatever is beyond the file. A size
// the wire's fragment count cannot express is a failed read, never a silently truncated one.
//
// Returns false when it has already answered FLAG_FAIL; on success `*Frags` is at least 1, so an
// empty file is one empty fragment rather than a zero-fragment reply.
inline bool StorageReadFrags(const PacketFrame &Frame, const char *Name, uint32_t TotalContent,
                             uint16_t ContentCap, uint16_t *Frags)
{
    uint32_t Count = TotalContent / ContentCap + ((TotalContent % ContentCap) ? 1u : 0u);
    if (Count > 0xFFFFu)
    {
        DeviceLog("STORAGE", "read '%.8s': %u bytes needs %u fragments", Name,
                  (unsigned)TotalContent, (unsigned)Count);
        SendResponse(Frame, nullptr, 0, FLAG_FAIL);
        return false;
    }
    *Frags = (uint16_t)(Count == 0 ? 1 : Count);
    return true;
}

// Where a read's RANGE begins: the request's 8-byte name, optionally followed by a u32 content
// offset (card t_faedbd60). The payload is still one whole request - the name plus four bytes
// inside the frame's existing payload budget (MAX_PAYLOAD_SIZE 116 B), never a second frame or a
// fragment - and a request that stops at the name is the older form and begins at byte 0, so a
// requester that does not carry the offset still works.
//
// The range begins at the FRAGMENT that contains the named byte, not at the byte itself: fragments
// are a fixed stride (`Cap`), the reply keeps the file's own numbering so a fragment index means
// the same bytes in every reply, and a requester places what it receives by that index. Starting
// mid-fragment would put a short fragment where index i is expected to carry a full stride.
//
// A range that begins at or after the end is refused, never streamed: there is no byte to name
// there, and the remainder underflows into a large read of whatever follows the file. A from-0
// request is always in range, so a zero-length file still answers its one empty fragment.
//
// Returns false when it has already answered FLAG_FAIL; `*First` is the fragment the reply starts
// at, and the resume is logged once here, for both read paths.
inline bool StorageReadFrom(const PacketFrame &Frame, const char *Name, uint32_t TotalContent,
                            uint16_t ContentCap, uint16_t Frags, uint16_t *First)
{
    uint32_t From = 0;
    if (PayloadBytes(Frame) >= 12)
        From = LoadUnaligned<uint32_t>(Frame.Payload + 8);
    if (From != 0 && From >= TotalContent)
    {
        DeviceLog("STORAGE", "read '%.8s' from byte %u is past the end (%u bytes)", Name,
                  (unsigned)From, (unsigned)TotalContent);
        SendResponse(Frame, nullptr, 0, FLAG_FAIL);
        return false;
    }
    *First = (uint16_t)(From / ContentCap);
    if (*First != 0)
        DeviceLog("STORAGE", "read '%.8s' resumes at byte %u (fragment %u/%u)", Name,
                  (unsigned)((uint32_t)*First * ContentCap), (unsigned)*First, (unsigned)Frags);
    return true;
}

// A Storage request the service cannot execute must ANSWER, not fall silent: the caller can only
// run out its own timeout against silence, and cannot tell a dead node from a refused request -
// the rig's size query reported "cannot size the file (no reply (tag 0xF003))" for exactly this
// (card t_4597c319). Every request Handle() cannot execute because its payload is shorter than
// its command's wire form goes through here, so the refusal has one shape: FLAG_FAIL, echoing
// the request's CMD and TRID exactly as a success reply does - the same shape as every other
// Storage failure (an absent name, a full table), so no caller learns a second failure form.
// Silence is still the answer when the request did not ask for one (no REQACK): that is the
// protocol's "respond only if requested", not an error.
inline void RefuseStorageRequest(const PacketFrame &Frame)
{
    DeviceLog("STORAGE", "refused an unreadable request: cid=%u payload=%u B",
              (unsigned)GetServiceCID(Frame.Cmd), (unsigned)PayloadBytes(Frame));
    SendResponse(Frame, nullptr, 0, FLAG_FAIL);
}

#ifdef USE_APP_INTERFACE
inline bool StorageService::BeginRead(const PacketFrame &Frame)
{
    const char *Name = reinterpret_cast<const char *>(Frame.Payload);
    uint32_t FileOffset, FileSize;
    if (!Storage.GetFileInfo(Name, &FileOffset, &FileSize))
    {
        DeviceLog("STORAGE", "read '%.8s' failed", Name);
        SendResponse(Frame, nullptr, 0, FLAG_FAIL);
        return false;
    }

    uint32_t TotalContent = FileSize;
    uint16_t ContentCap = MAX_FRAG_WORD_BYTES;
    uint16_t Frags;
    if (!StorageReadFrags(Frame, Name, TotalContent, ContentCap, &Frags))
        return false;

    // The range this reply covers starts where the request says it does (StorageReadFrom): a
    // re-request after a lost fragment names the first byte the requester does not hold.
    uint16_t First;
    if (!StorageReadFrom(Frame, Name, TotalContent, ContentCap, Frags, &First))
        return false;

    if (Read.Active)
        DeviceLog("STORAGE", "read '%.8s' supersedes an open stream ('%.8s' at %u/%u)", Name,
                  Read.Name, (unsigned)Read.Frag, (unsigned)Read.Total);

    Read.Active = true;
    Read.Ack = (Frame.Flags & FLAG_REQACK) != 0;
    Read.Report = false;
    memcpy(Read.Name, Name, 8);
    Read.Start = FileOffset;
    Read.Size = TotalContent;
    Read.Cap = ContentCap;
    Read.First = First;
    Read.Frag = First;
    Read.Total = Frags;
    Read.Tgt = Frame.IdSrc;
    Read.Cmd = Frame.Cmd;
    Read.Trid = Frame.Trid;
    return true;
}

inline bool StorageService::EmitReadFragment()
{
    if (!Read.Active)
    {
#ifdef USE_APP_INTERFACE
        // The completion line is owed once, after the reply has actually left the link AND the
        // app has had time to read it: this line goes into the same USB byte stream the app is
        // reading (Core/Functions/Log.h), and a log line written while the tail of a reply is
        // still in the driver's FIFO corrupts it. The ring being empty is not enough - the ring's
        // bytes have been handed to the driver, not necessarily to the host. Measured on the rig:
        // a line written the moment the last fragment left the ring spliced itself into fragment
        // ~252 of a 256-fragment `.TABLE` read.
        if (Read.Report && AppTxIdle() &&
            (int32_t)(DeviceStatus.UptimeMs - Read.ReportAt) >= 0)
        {
            // The count is the fragments THIS STREAM emitted (Total - First), which is the whole
            // file for a from-0 read and only the resumed tail for a re-request - the line then
            // says what went out, not what the file holds. The text is unchanged from before the
            // range form, so a rig log's `256 frag(s) out` still means the same thing.
            DeviceLog("STORAGE", "read '%.8s' %u frag(s) out, tx dropped %u", Read.Name,
                      (unsigned)(Read.Total - Read.First), (unsigned)AppTxDropped());
            Read.Report = false;
        }
#endif
        return false;
    }

#ifdef USE_APP_INTERFACE
    // Room for the WHOLE fragment (header + frag info + name echo + content) before it is built:
    // Send() then cannot refuse it, which is what makes "no fragment is dropped" true rather
    // than best-effort. A full ring - a stalled app, a notify the stack would not take - simply
    // ends this pass, and the cursor resumes on the next one.
    if (!AppTxRoomFor((uint16_t)(12 + 4 + 8 + Read.Cap)))
        return false;
#endif

    uint32_t ContentOff = (uint32_t)Read.Frag * Read.Cap;
    uint16_t ContentLen = (Read.Size - ContentOff > Read.Cap) ? Read.Cap
                                                             : (uint16_t)(Read.Size - ContentOff);
    // This frame is reused for every fragment, so an unchecked short read would answer with
    // whatever the previous fragment left in the payload - a wrong result with no error signal.
    // A failed read is a failure.
    if (ContentLen &&
        StorageFlash.Read(Read.Start + ContentOff, TxFrame.Payload + 12, ContentLen) != ContentLen)
    {
        DeviceLog("STORAGE", "read '%.8s' failed at offset %u", Read.Name, (unsigned)ContentOff);
        Read.Active = false;
        if (Read.Ack)
            SendStatusTo(Read.Tgt, Read.Cmd, Read.Trid, FLAG_FAIL);
        return false;
    }
    memcpy(TxFrame.Payload + 4, Read.Name, 8);
    SendFragTo(Read.Tgt, Read.Cmd, Read.Trid, Read.Frag, Read.Total, (uint16_t)(8 + ContentLen),
               PRIORITY_STREAM, Read.First);
    Read.Frag = (uint16_t)(Read.Frag + 1);
    if (Read.Frag >= Read.Total)
    {
        Read.Active = false;
        Read.Report = true;
        // The completion line waits until the tail of the reply is out of the driver too; the
        // measured USB FIFO drain is milliseconds, 300 ms is a wide margin that costs nothing
        // (nothing else reads it).
        Read.ReportAt = DeviceStatus.UptimeMs + 300;
    }
    return true;
}

inline void StorageService::StreamTick()
{
    if (!Read.Active)
    {
        (void)EmitReadFragment(); // drains the owed completion line
        return;
    }
    for (uint8_t i = 0; i < APP_STREAM_FRAGS_PER_PASS; i++)
        if (!EmitReadFragment())
            break;
}

inline void StorageService::StreamAbort()
{
    if (!Read.Active)
        return;
    DeviceLog("STORAGE", "read '%.8s' abandoned at fragment %u/%u: the link went away", Read.Name,
              (unsigned)Read.Frag, (unsigned)Read.Total);
    Read.Active = false;
    Read.Report = false;
    Read.Frag = 0;
    Read.First = 0;
}

// App-link entry points (declared in Core/Functions/AppInterface.h): the pump drives the cursor
// and a dismissed app session abandons the stream.
inline void StorageStreamTick() { StorageSvc.StreamTick(); }
inline void StorageStreamAbort() { StorageSvc.StreamAbort(); }
#endif // USE_APP_INTERFACE

inline bool StorageService::Handle(const PacketFrame &Frame)
{
    uint8_t Cid = GetServiceCID(Frame.Cmd);
    bool IsResponse = (Frame.Flags & FLAG_TYPE);

    if (IsResponse) return true;

    // A retransmission of the last file-table command this node executed is ANSWERED from the
    // record, not executed again (Core/Functions/BusRepeat.h): the sender re-sends when its own
    // echo fails, and a failed echo does not mean the frame never arrived. Format/Create/Delete/
    // Resize/Rename all append or invalidate file-table records (StorageBlockFS.h), and an
    // invalidated record is never reused, so a second execution permanently spends table slots.
    // Read (CID 5) and the write stream (CID 6) are not guarded: a read repeats harmlessly and a
    // write fragment is refused by its own sequence check, with a 2-byte ack the status reply
    // could not reproduce.
    //
    // The replay counter is core-only: AppBusRepeatsAnswered is declared in AppInterface.h's
    // TYPE_CORE block (the BUSGATE line that prints it is core-only too). A USE_APP_INTERFACE-only
    // guard broke the one app-link build that is not the core - the Valu app image has the link and
    // these services but not the counter, so the increment did not compile there (t_33904a3b).
    // TYPE_CORE is a build flag, so the guard does not depend on include order either.
    if (BusRepeatGuarded(Frame.Cmd) && BusRepeatHit(Frame, (uint16_t)TimeFromBoot()))
    {
        SendResponse(Frame, nullptr, 0, BusRepeatStatus());
#if defined(USE_APP_INTERFACE) && defined(TYPE_CORE)
        AppBusRepeatsAnswered = AppBusRepeatsAnswered + 1;
#endif
        return true;
    }

    // The wire form a Storage request needs (Docs 03.0x): the payload must hold every field the
    // command reads. Rename carries two names (16 B), Create/Resize a name plus a 4-byte size
    // (12 B), a write fragment [frag info 4][name 8] (12 B, content may be 0), and Read/Delete
    // one name (8 B); Format (0) carries no payload. A request shorter than its own form cannot
    // be executed, and it used to be dropped here without an answer, so the caller could only
    // run out its own timeout (the rig's size query reported exactly that, "cannot size the
    // file (no reply (tag 0xF003))", card t_4597c319). One 8-byte threshold for every command is
    // not enough either: a truncated Create/Resize/Rename then passes the gate and the handler
    // reads size/new-name bytes from beyond the declared payload - whatever the reused RX frame
    // still holds - and executes the request. Refused once, before the switch, in the service's
    // one failure shape; a write that is not a fragment cannot open a stream either.
    uint8_t Need = 8;                                // Read (5), Delete (2), and an unknown CID
    if (Cid == 1 || Cid == 3 || Cid == 6) Need = 12; // Create, Resize, a write fragment
    else if (Cid == 4) Need = 16;                    // Rename: old name + new name
    if (Cid != 0 /* Format carries no payload */ &&
        (PayloadBytes(Frame) < Need || (Cid == 6 && !(Frame.Flags & FLAG_FRAG)))) {
        RefuseStorageRequest(Frame);
        return true;
    }

    switch (Cid) {
        case 0: { // Format per docs 03.00
            bool Ok = Storage.Format();
            SendResponse(Frame, nullptr, 0, (uint8_t)(Ok ? FLAG_SUCCESS : FLAG_FAIL));
            break;
        }

        case 1: { // Create per docs 03.01
            const char *Name = reinterpret_cast<const char *>(Frame.Payload);
            uint32_t Size; memcpy(&Size, Frame.Payload + 8, sizeof(Size));
            // Docs 03.01: Size (>0). A zero-size file is pointless and rejected (B11).
            if (Size == 0) {
                DeviceLog("STORAGE", "create '%.8s' rejected: zero size", Name);
                SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                break;
            }
            bool Ok = Storage.CreateFile(Name, Size);
            if (!Ok) DeviceLog("STORAGE", "create '%.8s' size %u failed", Name, (unsigned)Size);
            SendResponse(Frame, nullptr, 0, (uint8_t)(Ok ? FLAG_SUCCESS : FLAG_FAIL));
            break;
        }

        case 2: { // Delete per docs 03.02
            const char *Name = reinterpret_cast<const char *>(Frame.Payload);
            bool Ok = Storage.DeleteFile(Name);
            SendResponse(Frame, nullptr, 0, (uint8_t)(Ok ? FLAG_SUCCESS : FLAG_FAIL));
            break;
        }

        case 3: { // Resize per docs 03.03
            const char *Name = reinterpret_cast<const char *>(Frame.Payload);
            uint32_t NewSize; memcpy(&NewSize, Frame.Payload + 8, sizeof(NewSize));
            // Docs 03.03: New Size (>0). A zero-size file is pointless and rejected (B11).
            if (NewSize == 0) {
                DeviceLog("STORAGE", "resize '%.8s' rejected: zero size", Name);
                SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                break;
            }
            bool Ok = Storage.ResizeFile(Name, NewSize);
            if (!Ok) DeviceLog("STORAGE", "resize '%.8s' -> %u failed", Name, (unsigned)NewSize);
            SendResponse(Frame, nullptr, 0, (uint8_t)(Ok ? FLAG_SUCCESS : FLAG_FAIL));
            break;
        }

        case 4: { // Rename per docs 03.04
            const char *OldName = reinterpret_cast<const char *>(Frame.Payload);
            const char *NewName = reinterpret_cast<const char *>(Frame.Payload + 8);
            bool Ok = Storage.RenameFile(OldName, NewName);
            if (!Ok) DeviceLog("STORAGE", "rename '%.8s' -> '%.8s' failed", OldName, NewName);
            SendResponse(Frame, nullptr, 0, (uint8_t)(Ok ? FLAG_SUCCESS : FLAG_FAIL));
            break;
        }

        case 5: { // Read per docs 03.05
#ifdef USE_APP_INTERFACE
            // Resumable: the cursor is started here and driven from AppInterface.Pump()
            // (StorageStreamTick), which emits a few fragments per pass and yields. Emitting the
            // first pass here as well only shortens a short read's latency - a whole file still
            // never runs inside one dispatch.
            if (BeginRead(Frame))
                StreamTick();
#else
            // No app link on this target: there is no ring to overrun, so the reply is streamed
            // onto the bus from this same dispatch, exactly as before - and it starts at byte 0.
            //
            // A bus-only node has NO range form (card t_faedbd60): the app-link read is the one
            // that can drop a fragment into a 24 KiB ring, and the node's whole store is 320 B of
            // data, so a whole-file re-read costs it a handful of fragments. The four bytes a
            // range request carries after the name are ignored here, which is exactly what an
            // older firmware does - the requester sees fragment 0 first and names the fallback
            // once. The code space to honor them does not exist: the DAS image ends 32 B past
            // .fixed_data at 0x3E00 with the read half in (measured, this build).
            const char *Name = reinterpret_cast<const char *>(Frame.Payload);
            uint32_t FileOffset, FileSize;
            if (Storage.GetFileInfo(Name, &FileOffset, &FileSize)) {
                uint32_t TotalContent = FileSize;
                uint16_t ContentCap = MAX_FRAG_WORD_BYTES;
                uint16_t TotalFrags;
                if (!StorageReadFrags(Frame, Name, TotalContent, ContentCap, &TotalFrags))
                    break;
                for (uint16_t Frag = 0; Frag < TotalFrags; Frag++) {
                    memcpy(TxFrame.Payload + 4, Name, 8);
                    uint32_t ContentOff = (uint32_t)Frag * ContentCap;
                    uint16_t ContentLen = (TotalContent - ContentOff > ContentCap)
                                               ? ContentCap
                                               : (uint16_t)(TotalContent - ContentOff);
                    // This frame is reused for every fragment, so an unchecked short read would
                    // answer with whatever the previous fragment left in the payload - a wrong
                    // result with no error signal. A failed read is a failure.
                    if (ContentLen &&
                        StorageFlash.Read(FileOffset + ContentOff, TxFrame.Payload + 12, ContentLen) != ContentLen) {
                        DeviceLog("STORAGE", "read '%.8s' failed at offset %u", Name, (unsigned)ContentOff);
                        SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                        return true;
                    }
                    SendFragFragment(Frame, Frag, TotalFrags, (uint16_t)(8 + ContentLen));
                }
            } else {
                // The name is not in the file table: answered with FLAG_FAIL and NO payload, which
                // is how the app tells "the device holds no such file" from a failed read
                // (app/lib/core/storage_client.dart, FileReadFault.absent).
                DeviceLog("STORAGE", "read '%.8s' failed", Name);
                SendResponse(Frame, nullptr, 0, FLAG_FAIL);
            }
#endif
            break;
        }

        case 6: { // Write per docs 03.06
            // [frag info 4][name (8)] is guaranteed by this command's 12 B minimum in the payload
            // gate above; the content that follows may be empty.
            PacketFragInfo Frag = PacketGetFrag(Frame);
            uint16_t Plen = PayloadBytes(Frame);
            const uint8_t *Name = Frame.Payload + 4;
            const uint8_t *Contents = Frame.Payload + 12;
            uint16_t ContentLen = Plen - 12;
            if (Frag.Current == 0) {
                WriteActive = true;
                memcpy(WriteName, Name, 8);
                WriteSeq = 0xFFFF;
                WriteOff = 0;
            } else {
                if (!WriteActive) {
                    // A fragment of a stream that was never opened. Answering with the sequence
                    // below would let the app advance over bytes no file ever received.
                    DeviceLog("STORAGE", "write fragment with no stream open");
                    SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                    break;
                }
                // The name is carried in every fragment and must not change mid-stream.
                if (memcmp(WriteName, Name, 8) != 0) {
                    DeviceLog("STORAGE", "write stream name changed mid-stream");
                    SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                    break;
                }
            }
            uint32_t FileOffset, FileSize;
            // A fragment over the documented stream limit is refused, not clipped: the ack carries
            // the sequence and the app advances by what it sent, so a clipped write leaves this
            // offset behind and every later fragment lands short of where it belongs.
            if (ContentLen > 64) {
                DeviceLog("STORAGE", "write '%.8s' fragment %u over the stream limit", Name, (unsigned)ContentLen);
                SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                break;
            }
            if (!Storage.GetFileInfo((const char *)Name, &FileOffset, &FileSize)) {
                DeviceLog("STORAGE", "write stream target '%.8s' missing", Name);
                SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                break;
            }
            // A fragment the sender RE-SENT because its ack was lost: the sequence it carries is
            // the one already written at this offset, so answer that same sequence again and write
            // nothing. Writing it twice would advance WriteOff by a second chunk and put every
            // later fragment 64 bytes past where it belongs (the corrupt-file shape B13 names).
            // The name and the stream limit were checked above, before this branch.
            if (WriteActive && WriteSeq != 0xFFFF && Frag.Current == WriteSeq) {
                DeviceLog("STORAGE", "write '%.8s' fragment %u re-sent (already at %u)", Name,
                          (unsigned)Frag.Current, (unsigned)WriteOff);
                if (Frame.Flags & FLAG_REQACK) {
                    uint8_t Ack[2] = {(uint8_t)(WriteSeq & 0xFF), (uint8_t)(WriteSeq >> 8)};
                    SendResponse(Frame, Ack, 2);
                }
                break;
            }
            // Every rejection above and below must be visible to the sender: the ack carries the
            // sequence and the app advances its offset on a reply, so a fragment that is dropped
            // silently but still acknowledged writes every LATER fragment at the wrong offset - a
            // lost or out-of-order fragment turns into a corrupt file (B13).
            if (Frag.Current != (uint16_t)(WriteSeq + 1)) {
                DeviceLog("STORAGE", "write '%.8s' fragment %u out of order (want %u)", Name,
                          (unsigned)Frag.Current, (unsigned)(uint16_t)(WriteSeq + 1));
                SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                break;
            }
            // A fragment reaching past the end of the file is a size disagreement, not a short
            // write: refuse it rather than clipping, because a clipped write advances this offset by
            // less than the app's and every later fragment lands short of where it belongs.
            if (ContentLen > (WriteOff < FileSize ? FileSize - WriteOff : 0)) {
                DeviceLog("STORAGE", "write '%.8s' fragment past the end at %u", Name, (unsigned)WriteOff);
                SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                break;
            }
            if (ContentLen > 0) {
                if (!StorageFlash.Write(FileOffset + WriteOff, Contents, ContentLen)) {
                    DeviceLog("STORAGE", "write file '%.8s' flash write failed", Name);
                    SendResponse(Frame, nullptr, 0, FLAG_FAIL);
                    break;
                }
                WriteOff += ContentLen;
            }
            WriteSeq = Frag.Current;
            if (Frame.Flags & FLAG_REQACK) {
                uint8_t Ack[2] = {(uint8_t)(WriteSeq & 0xFF), (uint8_t)(WriteSeq >> 8)};
                SendResponse(Frame, Ack, 2);
            }
            break;
        }

        default:
            break;
    }
    return true;
}
