#pragma once

// Bootloader packet codec (Docs/Services/Bootloader.md), protocol v2.
//
// The bootloader replaces the main binary; it deliberately ignores the standard packet
// format and speaks this raw, byte-packed frame on USB (cores) or RSBus (nodes):
//
//   [0]      0xCA start marker
//   [1]      control: padding(3)=0 | parity(1, even) | command(4)
//   [2..5]   offset, u32 little-endian, relative to the main binary space start
//   [6..37]  32-byte payload  (write, read-response)
//   [38]     0xBC end marker  (write, read-response)
//
// Header-only frames (offset slot only): start | control | offset | end = 7 bytes.
// Commands: bit 0 is the direction (0 = request, 1 = response) and bits 1-3 the operation:
//           0b000x identify, 0b001x read, 0b010x erase, 0b011x write, 0b100x digest/CRC,
//           0b1010 jump to the app, 0b1011 its response. 0b1100..0b1111 are undefined and rejected.
//
// v2 is the 4-bit command field: three bits were all used (eight commands) and the erase needed a
// ninth. The values are RENUMBERED - bits 1-3 are the operation, bit 0 the direction - so an opcode
// reads as what it does instead of as an arbitrary number, and the parity bit moved from bit 3 to
// bit 4 to make room, so a v2 frame is never a v1 frame. The identify response is 39 bytes in BOTH
// (v2 carries the page size in the last four bytes of v1's 32-byte name field, behind a name that
// is at most 28 bytes and NUL-padded), so the version is not visible in a frame length - the
// control byte is what tells the two apart.
//
// The CRC request carries the LENGTH of the range it asks about, in the header's own slot:
// start | control | length (u32) | end = 7 bytes like every other header-only frame. The CRC is
// CRC32 of [0, Length) of the app region, and its response is start | control | crc32 | end =
// 7 bytes (no echo).
//
// The length is the IMAGE's length, not the app space's (owner ruling, 2026-12-03: "let's define
// CRC over image length, and pass it in the CRC request command, so we can skip unnecessary
// erases"). The tail past the image is therefore neither covered by the CRC nor blanked by the
// upload: a shrunk image can leave stale bytes past its end, nothing reads them, and the CRC no
// longer vouches for them - the owner's trade, taken to delete 461 tail-sector erases (17.60 s) of
// a core install.
//
// A length the device cannot answer is REFUSED, never clamped (a clamped length would be a CRC
// that proves the wrong bytes): the response carries the requested length with bit 0 set, the same
// failure flag an erase ack and a write ack use. Two lengths are refused - 0 (an empty range, which
// would otherwise answer the CRC of nothing) and a length past the app space. The value names which
// request was refused, so a sender can tell them apart. A real CRC that happened to equal the
// requested length | 1 would be read as a refusal; nothing is accepted on that path, so the
// ambiguity fails safe (2^-32 for any given image).
// CRC32 is the reflected 0xEDB88320 polynomial, init 0xFFFFFFFF, final XOR 0xFFFFFFFF (the
// CRC-32/ISO-HDLC that zlib.crc32 computes).
//
// The identify response carries the app-space size in the offset slot (u32 LE), then the flash
// PAGE SIZE (u32, the erase unit of the erase command), then the device name as a 28-byte
// null-padded field: start | control | size | page | name | end = 39 bytes. The page size is a full
// 4-byte field because the erase units differ by device (a 64 B page on the CH32V003, a 4 KB
// sector on the CH32V203 and the ESP32-C3). Constants first, name last
// (Docs/Services/Bootloader.md, commit 7a45e00).
//
// The erase request names one page (any offset inside it) in the offset slot and is header-only;
// its response carries the page it blanked, with bit 0 set when that page is not blank. Keeping
// the erase in its own command is what lets a write be pure programming, and what lets a tool
// blank only the pages it is about to rewrite.
//
// Parity is even over the "rest of the packet" after the control byte's padding/parity: the
// command (4 bits), the offset (32 bits) and the payload (32 bytes, when present). The start
// marker, the 3 padding bits and the end marker are excluded.

#include <cstdint>
#include <cstring>

namespace Bootloader
{
    constexpr uint8_t START = 0xCA;
    constexpr uint8_t END   = 0xBC;

    constexpr uint8_t CMD_IDENTIFY_REQ  = 0x0; // 0b0000 - identify, request
    constexpr uint8_t CMD_IDENTIFY_RESP = 0x1; // 0b0001 - identify, response
    constexpr uint8_t CMD_READ_REQ      = 0x2; // 0b0010 - read, request
    constexpr uint8_t CMD_READ_RESP     = 0x3; // 0b0011 - read, response
    constexpr uint8_t CMD_ERASE_REQ     = 0x4; // 0b0100 - erase one page (the offset names it)
    constexpr uint8_t CMD_ERASE_RESP    = 0x5; // 0b0101 - the page it blanked, bit 0 = failure
    constexpr uint8_t CMD_WRITE         = 0x6; // 0b0110 - write one 32-byte chunk
    constexpr uint8_t CMD_WRITE_RESP    = 0x7; // 0b0111 - the last written offset
    // CRC32 of [0, Length) of the app region - the request names Length in the header's slot
    // (no offset: the range always starts at 0): 0b1000/0b1001 in Docs/Services/Bootloader.md, and
    // the opcode the app's client sends (app/lib/core/bootloader.dart: cmdCrcRequest = 0x8).
    // "digest" is the pre-v2 name for the same command, so the two names alias one opcode pair -
    // the DAS dispatches on CMD_DIGEST_REQ and the core on CMD_CRC_REQ, and they must not be able
    // to disagree about the byte again. 0b1100-0b1111 stay unassigned and have no frame size, so
    // Decode can never accept one (bootloader_test.cpp).
    constexpr uint8_t CMD_CRC_REQ       = 0x8; // 0b1000 - CRC32 of [0, Length)
    constexpr uint8_t CMD_CRC_RESP      = 0x9; // 0b1001 - the CRC32 of [0, Length)
    constexpr uint8_t CMD_DIGEST_REQ    = CMD_CRC_REQ;  // pre-v2 name, same opcode
    constexpr uint8_t CMD_DIGEST_RESP   = CMD_CRC_RESP; // pre-v2 name, same opcode
    // 0b1010 - jump to the app: the offset is ignored. The node ANSWERS (0b1011) and then jumps
    // immediately - the response is a complete send (frame out, TC, direction pin back to RX)
    // before the jump, exactly like the DAS app's CID 4 handler, so a missing answer is a lost
    // node (the core's passthrough reports its usual 0x03 deadline), not an expected silence.
    constexpr uint8_t CMD_JUMP_REQ      = 0xA;
    constexpr uint8_t CMD_JUMP_RESP     = 0xB; // 0b1011 - the ack the node sends just before it jumps

    // The published entry point's address (contract): the DAS app calls this address to hand the
    // node back to the bootloader without a reset. The DAS bootloader's `.bootentry` section is
    // pinned here by --section-start (platformio.ini) and holds a 4-byte jump to BootloaderEntry;
    // the app's jump stub (Devices/DAS_v0.1/Main.h) calls it. scripts/bootloader_entry_check.py
    // fails the build when the stub is not exactly here or the image has grown into it. 0x7FC is
    // the last word of the DAS's 2 KB bootloader region - no other device uses this address.
    constexpr uint32_t BL_ENTRY_ADDR = 0x7FC;

    // Decode sentinel: 0 is a valid command (identify-request), so "invalid" is 0xFF.
    constexpr uint8_t INVALID = 0xFF;

    constexpr uint8_t PAYLOAD_SIZE   = 32;
    constexpr uint8_t HEADER_SIZE    = 6;  // start + control + offset
    constexpr uint8_t READ_REQ_SIZE  = HEADER_SIZE + 1;                    // header + end
    constexpr uint8_t DATA_SIZE      = HEADER_SIZE + PAYLOAD_SIZE + 1;     // header + payload + end
    // CRC: the request names the length of the range it asks about in the header's own slot
    // (start | control | length | end = 7 bytes, the shape every header-only frame has); the
    // response carries the CRC32 of [0, Length) (start | control | crc32 | end).
    constexpr uint8_t DIGEST_REQ_SIZE  = HEADER_SIZE + 1;            // start | control | length | end
    constexpr uint8_t DIGEST_RESP_SIZE = 2 + 4 + 1;                  // start | control | crc | end
    // Erase: header-only both ways - the request names the page in the offset slot (any offset
    // inside it), the ack carries the page it blanked. One page per request, see ErasePage.
    constexpr uint8_t ERASE_REQ_SIZE   = HEADER_SIZE + 1;
    constexpr uint8_t ERASE_RESP_SIZE  = HEADER_SIZE + 1;
    constexpr uint8_t NAME_SIZE      = 28; // identify-response name (null-padded)
    // Identify response: app size (u32) in the offset slot, the flash page size (u32), then the
    // name. The page size is what the erase command's page is measured in, so the tool asks the
    // device instead of assuming 64: the erase units differ (a 64 B page on the CH32V003, a 4 KB
    // sector on the CH32V203 and the ESP32-C3), so a byte would not hold them. The constants come
    // first and the name last (Docs/Services/Bootloader.md, 7a45e00).
    constexpr uint8_t IDENTIFY_PAGE_AT   = HEADER_SIZE;                  // 6
    constexpr uint8_t IDENTIFY_NAME_AT   = HEADER_SIZE + 4;              // 10
    constexpr uint8_t IDENTIFY_RESP_SIZE = IDENTIFY_NAME_AT + NAME_SIZE + 1; // 39, the same as v1
    constexpr uint8_t MAX_FRAME_SIZE     = IDENTIFY_RESP_SIZE;

    // Even parity over the command (4 bits), the offset and the payload (bytes 2..len-2).
    //
    // Parity of a XOR is the XOR of the parities, so the whole body collapses to one byte with
    // a single XOR per byte and one fold at the end - instead of the shift-and-xor ladder run
    // per byte. The command's four bits join the same sum (cmd is masked to 4 bits, so its
    // higher bits cannot contribute).
    constexpr uint8_t Parity(const uint8_t *Frame, uint16_t Len)
    {
        uint8_t Acc = (uint8_t)(Frame[1] & 0x0Fu);
        for (uint16_t i = 2; i + 1 < Len; i++)
            Acc ^= Frame[i];
        Acc ^= (uint8_t)(Acc >> 4);
        Acc ^= (uint8_t)(Acc >> 2);
        Acc ^= (uint8_t)(Acc >> 1);
        return (uint8_t)(Acc & 1u);
    }

    // Fills byte 1: command(4) | parity(1) | padding(3)=0. `Frame` must already hold the full body.
    inline void WriteControl(uint8_t *Frame, uint8_t Cmd, uint16_t Len)
    {
        Frame[1] = (uint8_t)(Cmd & 0x0Fu);
        Frame[1] |= (uint8_t)(Parity(Frame, Len) << 4);
    }

    // The two frame layouts every encoder below is built from: [start][control][offset][payload][end]
    // and its header-only form (no payload). Kept here so the four encoders cannot drift apart in
    // the bytes they share - each is now only its command plus one of these bodies.
    inline void EncodeDataBody(uint32_t Offset, const uint8_t *Payload, uint8_t *Out)
    {
        Out[0] = START;
        memcpy(Out + 2, &Offset, 4);
        memcpy(Out + 6, Payload, PAYLOAD_SIZE);
        Out[DATA_SIZE - 1] = END;
    }

    inline void EncodeHeaderBody(uint32_t Offset, uint8_t *Out)
    {
        Out[0] = START;
        memcpy(Out + 2, &Offset, 4);
        Out[READ_REQ_SIZE - 1] = END;
    }

    inline void EncodeWrite(uint32_t Offset, const uint8_t *Payload, uint8_t *Out)
    {
        EncodeDataBody(Offset, Payload, Out);
        WriteControl(Out, CMD_WRITE, DATA_SIZE);
    }

    // A header-only frame: [start][control][offset][end]. The offset slot is the whole payload, so
    // ONE builder serves every request and ack of that shape - identify and read requests, write
    // and erase acks - instead of one copy of the same six bytes per command.
    inline void EncodeHeaderFrame(uint8_t Cmd, uint32_t Offset, uint8_t *Out)
    {
        EncodeHeaderBody(Offset, Out);
        WriteControl(Out, Cmd, READ_REQ_SIZE);
    }

    // Acknowledges a write: header-only, carrying the offset of the last successfully written chunk.
    inline void EncodeWriteResponse(uint32_t Offset, uint8_t *Out)
    {
        EncodeHeaderFrame(CMD_WRITE_RESP, Offset, Out);
    }

    // Acknowledges an erase: header-only, carrying the page (bit 0 set when it is not blank).
    inline void EncodeEraseResponse(uint32_t Offset, uint8_t *Out)
    {
        EncodeHeaderFrame(CMD_ERASE_RESP, Offset, Out);
    }

    inline void EncodeReadRequest(uint32_t Offset, uint8_t *Out)
    {
        EncodeHeaderBody(Offset, Out);
        WriteControl(Out, CMD_READ_REQ, READ_REQ_SIZE);
    }

    inline void EncodeReadResponse(uint32_t Offset, const uint8_t *Payload, uint8_t *Out)
    {
        EncodeDataBody(Offset, Payload, Out);
        WriteControl(Out, CMD_READ_RESP, DATA_SIZE);
    }

    // A read-response frame whose payload slot the caller has already filled. The node copies
    // the 32 bytes straight from flash into `Out + 6`, so it needs the frame shell and the
    // control byte but not the staging copy `EncodeReadResponse` makes.
    inline void EncodeReadFrame(uint32_t Offset, uint8_t *Out)
    {
        Out[0] = START;
        memcpy(Out + 2, &Offset, 4);
        Out[DATA_SIZE - 1] = END;
        WriteControl(Out, CMD_READ_RESP, DATA_SIZE);
    }

    // Identify request: header-only, offset slot zero.
    inline void EncodeIdentifyRequest(uint8_t *Out)
    {
        EncodeHeaderBody(0, Out);
        WriteControl(Out, CMD_IDENTIFY_REQ, READ_REQ_SIZE);
    }

    // Identify response: app-space size (u32) in the offset slot, the flash page size (u32), then
    // the name (28 B, NUL-padded) - constants first, name last.
    inline void EncodeIdentifyResponse(uint32_t AppSize, uint32_t PageSize, const char *Name,
                                       uint8_t *Out)
    {
        Out[0] = START;
        memcpy(Out + 2, &AppSize, 4);
        memcpy(Out + IDENTIFY_PAGE_AT, &PageSize, 4);
        memset(Out + IDENTIFY_NAME_AT, 0, NAME_SIZE);
        uint8_t i = 0;
        while (i < NAME_SIZE && Name[i] != '\0')
        {
            Out[IDENTIFY_NAME_AT + i] = (uint8_t)Name[i];
            i++;
        }
        Out[IDENTIFY_RESP_SIZE - 1] = END;
        WriteControl(Out, CMD_IDENTIFY_RESP, IDENTIFY_RESP_SIZE);
    }

    // The identify response's geometry field, and the name that follows it.
    inline uint32_t IdentifyPageSize(const uint8_t *Frame)
    {
        return (uint32_t)Frame[IDENTIFY_PAGE_AT] |
               ((uint32_t)Frame[IDENTIFY_PAGE_AT + 1] << 8) |
               ((uint32_t)Frame[IDENTIFY_PAGE_AT + 2] << 16) |
               ((uint32_t)Frame[IDENTIFY_PAGE_AT + 3] << 24);
    }
    inline const uint8_t *IdentifyName(const uint8_t *Frame) { return Frame + IDENTIFY_NAME_AT; }

    inline uint32_t Offset(const uint8_t *Frame)
    {
        uint32_t Offset;
        memcpy(&Offset, Frame + 2, 4);
        return Offset;
    }

    inline const uint8_t *Payload(const uint8_t *Frame) { return Frame + 6; }

    // -----------------------------------------------------------------------
    // Writing one chunk (cards t_5195d4bc, t_cb8bd722 and the v2 erase split)
    // -----------------------------------------------------------------------
    //
    // A write only programs. It used to own the erase: the chunk whose offset started a 64-byte
    // page erased it, and a chunk inside a page was refused unless the page's first half was
    // known to be there. That rule existed because the erase was a side effect of a write, and
    // it is what made a lost page-start write leave a page blank for ever (E85). With ERASE as
    // its own command the tool blanks the pages it is about to write first, so:
    //   * a lost write costs one re-sent write, never a blank page (E85's shape is gone);
    //   * a delta upload blanks exactly the pages that differ;
    //   * a write no longer needs to know what the page holds - except for the one check below.
    //
    // The checks a write still makes: it is bounded by the CODE space the caller passes (a chunk in
    // the storage tail is refused with its page - see WriteChunk below), and a PAGE-START chunk
    // (offset % PAGE_SIZE == 0) reads the page's first word before it programs anything, refusing
    // with the PAGE named when that word is not 0xFFFFFFFF. It catches a tool writing into a page it
    // never erased (a lost erase ack, a tool that assumes the old erase-in-write behaviour), which
    // would otherwise program into dirty bits and read back different. A chunk INSIDE a page is
    // never checked: by then its page's first word is the one this very upload just programmed. The
    // check is unconditional - it costs 28 B of the 2 KB region and the owner allowed it because it
    // fit (2026-11-13).
    //
    // The ack rule IS the verification: the SECOND chunk of a page names `Offset` only when all 64
    // bytes of the page read back as staged (one page program, one read-back), and a page the
    // program could not commit is refused as the PAGE. A refusal that touched nothing keeps the
    // previous offset, which is how the tool tells a refusal from an ack (Docs: "Success only if
    // the offset matches the request"). A re-sent chunk is not idempotent: a repeated PAGE-START
    // chunk finds its page programmed, and a repeated second chunk finds no staged first half, so
    // both are refused with the page named and the recovery is erase + both chunks.
    //
    // `Flash` is the device's flash adapter: Unlock/Lock around a program, ProgramPage to program a
    // whole PAGE_SIZE page and report whether it read back as sent, ErasePage and ReadWord. It is a
    // template parameter so the host test drives THIS function against a NOR model (program only
    // clears bits) instead of a copy of the rule.
    //
    // THE PAGE IS STAGED, NOT PROGRAMMED PER CHUNK (owner, 2026-12-03: "Let's enforce a (maximum)
    // page size buffer if it increases the speed, and the end of page writes it. Since any repairs
    // will erase the whole page, it has to be overwritten anyway."). The two 32-byte chunks of a
    // page are copied into a PAGE_SIZE staging buffer as they arrive and the page is programmed
    // ONCE, when its second chunk arrives - one fast page program on the DAS instead of 16
    // half-word programs. The write command, its payload and its refusals do not change; what
    // changes is when the flash is touched:
    //   * a PAGE-START chunk is HELD, and its ack names it (the tool must be able to move on); the
    //     program happens on the second chunk, and THAT ack is the verification - it names the chunk
    //     only when all 64 bytes read back as sent;
    //   * a chunk in the second half of a page whose first half is not staged is REFUSED with the
    //     page named: there is nothing to program it with, and refusing is what keeps a lost
    //     page-start an erased page instead of a half-written one;
    //   * a page whose second chunk never arrives was never programmed, so it still reads blank and
    //     the page-start rule catches the next writer. Nothing is ever written back partially, and
    //     a repair is always a whole page (erase, then both chunks), so a half-buffered page is
    //     never repaired in place;
    //   * the page-start check below still runs before anything is staged, so the page must be
    //     blank before the fast program - and a page that changed underneath the staging is caught
    //     by the read-back, which refuses it instead of acknowledging it.
    constexpr uint32_t PAGE_SIZE = 64; // the CH32V003 CR_PAGE_ER erase page

    // What one write request did, which is what its response has to say:
    enum class ChunkResult : uint8_t
    {
        Refused,   // misaligned or past the app region: nothing was touched, the ack keeps the old offset
        Written,   // the chunk is in flash: the ack names this chunk
        PageFailed // the page could not be written (dirty, or past the code space): the ack names the PAGE
    };

    // `AppSize` is the whole app region the caller may write into, `CodeSize` the CODE space inside
    // it. On the DAS the two differ: the last 512 B of the region is the app's own storage (its file
    // table, .TABLE/.SV), which belongs to the app and not to an upload. A chunk past the region
    // touches nothing and keeps the previous offset; a chunk inside the region but past the code
    // space is refused with its PAGE named, exactly as an erase past it is. Without that bound a
    // MID-PAGE chunk in the tail is programmed and acked as written, because flash programming only
    // clears bits - and a PAGE-START chunk there only looks refused by accident, since the storage's
    // first word happens not to be blank.
    template <class Flash>
    inline ChunkResult WriteChunk(uint32_t Offset, const uint8_t *Payload, uint32_t AppSize,
                                  uint32_t CodeSize, uint32_t &LastWritten)
    {
        if ((Offset & (PAYLOAD_SIZE - 1u)) != 0) return ChunkResult::Refused; // 32-byte aligned
        // Bounds are checked on the offset, not the computed address: `AppSize - Offset` under an
        // `Offset <= AppSize` guard cannot wrap.
        if (Offset > AppSize || AppSize - Offset < PAYLOAD_SIZE) return ChunkResult::Refused;
        // The code space ends where the storage begins. Both bounds are whole multiples of the page
        // size, so an aligned chunk below `CodeSize` always has a full payload left: one compare is
        // the whole test.
        if (Offset >= CodeSize) return ChunkResult::PageFailed;

        // The erase is the ERASE command's job, not this one, so a write only ever programs. A
        // PAGE-START chunk also proves the erase happened: its page's first word must read
        // 0xFFFFFFFF, or the tool is writing into a page it never erased (a lost erase ack, an
        // old tool), and the page is named instead. A chunk INSIDE a page is not content-checked -
        // by then the page's first word is the one this upload staged - but it must belong to the
        // staged page: a second-half chunk with no first half staged has nothing to be programmed
        // with and is refused with the page named.
        //
        // The check runs before the staging below, so it is also what proves the page BLANK before
        // the fast program that follows the second chunk.
        if ((Offset & (PAGE_SIZE - 1u)) == 0 && Flash::ReadWord(Offset) != 0xFFFFFFFFu)
            return ChunkResult::PageFailed;

        // Stage the chunk in the page buffer (aligned, so the word reads in the page program are
        // plain loads). The slot is 0 for a page-start chunk, 32 for the page's second half.
        static uint32_t Page[PAGE_SIZE / 4];
        uint8_t *Slot = (uint8_t *)Page + (Offset & (PAGE_SIZE - 1u));
        for (uint8_t i = 0; i < PAYLOAD_SIZE; i++)
            Slot[i] = Payload[i];

        // The previous chunk is what says whether a second-half chunk has a first half to join: a
        // PAGE-START chunk moves the marker to its page's base, a completed page leaves it on the
        // page's second half, so `Previous + PAYLOAD_SIZE` names a page's second half only when the
        // first half really is the one in the buffer.
        const uint32_t Previous = LastWritten;
        LastWritten = Offset;
        if ((Offset & PAYLOAD_SIZE) == 0) return ChunkResult::Written; // held for its page's second chunk
        if (Offset != Previous + PAYLOAD_SIZE) return ChunkResult::PageFailed; // no staged first half

        // The page is complete: program it ONCE and read it back. The read-back is the ack's
        // verification, exactly as the per-word loop was: it names this chunk only when every byte
        // of the page reads back as staged.
        Flash::Unlock();
        const bool Landed = Flash::ProgramPage(Offset - PAYLOAD_SIZE, Page);
        Flash::Lock();
        return Landed ? ChunkResult::Written : ChunkResult::PageFailed;
    }

    // The offset a write response carries for one outcome - the whole answer the tool has to read:
    // the chunk when it landed, the PAGE (with bit 0 set as the failure flag) when the page could not
    // be written, and the previous offset when nothing was touched. Bit 0 is the flag because every
    // real offset is 32-byte aligned; without it a failed PAGE-START chunk would answer with its own
    // offset and be read as a success.
    inline uint32_t WriteAck(ChunkResult Result, uint32_t Offset, uint32_t LastWritten)
    {
        return Result == ChunkResult::PageFailed ? ((Offset & ~(PAGE_SIZE - 1u)) | 1u) : LastWritten;
    }

    // -----------------------------------------------------------------------
    // Erasing a page (the ERASE command)
    // -----------------------------------------------------------------------
    //
    // The erase is its own command, which is what lets a write be pure programming: the tool
    // blanks the pages it is about to rewrite, then sends the 32-byte chunks. Three things
    // follow. A lost write can no longer leave a page erased - the erase happened on purpose,
    // before the chunks, so a lost write is re-sent as a write. A delta upload can blank exactly
    // the pages that differ instead of the whole region. And the erase no longer has to be
    // decided from the OFFSET inside a write, so WriteChunk holds no page rule at all.
    //
    // ONE page per request, not a range: the loop over a range costs 104 B of this 2 KB image
    // (measured), while a tool that sends one request per page pays only bus time, of which the
    // side that has 2 KB of flash has none. The offset must be PAGE-ALIGNED: an erase is the one
    // destructive command, so a misaligned offset is REFUSED with the flag and never rounded into
    // the page below it - the refusal is what catches a tool computing a bad offset, and rounding
    // would blank a page the tool never asked about.
    //
    // The answer is the page, with bit 0 set when it is NOT blank (the same flag WriteAck uses:
    // a real page offset is 64-byte aligned, so bit 0 is never set in a plain ack). A page past
    // the region the caller allows is answered the same way and is not touched, so an ack always
    // means "this page is blank now" - which is what the writes that follow rely on. A misaligned
    // offset is answered with the offending OFFSET and the same flag, since it names no page.
    template <class Flash>
    inline uint32_t ErasePage(uint32_t Offset, uint32_t AppSize)
    {
        if ((Offset & (PAGE_SIZE - 1u)) != 0) return Offset | 1u;
        // Aligned past the line above, so `Offset` IS the page and no masking is needed.
        if (Offset >= AppSize || !Flash::ErasePage(Offset)) return Offset | 1u;
        return Offset;
    }

    // -----------------------------------------------------------------------
    // CRC over a length (the CRC command)
    // -----------------------------------------------------------------------
    //
    // The request names the length of the range it asks about and nothing else: the range always
    // starts at the app region's base, so there is no offset, and one u32 is the whole frame body.
    // The device answers CRC32 of [0, Length), or refuses.
    //
    // THE REFUSAL RULE (one copy, host-tested - bootloader_test.cpp). A length is answerable only
    // when `1 <= Length <= AppSize`; both ends are refused rather than clamped, because a clamped
    // length is a CRC that proves bytes nobody asked about (Length 0 would answer the CRC of
    // nothing, and a length past the region would read past the part). The refusal answer is the
    // requested length with bit 0 set - the same flag an erase ack and a write ack use - so the
    // value names which length was refused: 0x00000001 for an empty range, 0x3801 for 14336 B on
    // the DAS, and so on.
    //
    // `Length - 1 < AppSize` is the whole test in one subtraction and one compare (unsigned):
    // Length 0 wraps to 0xFFFFFFFF, which is never below a real app size. Neither part needs an
    // aligned length: both loop over bytes, so the image's own length - 13812 B on the DAS, 741 KB
    // on the core - is asked for exactly.
    constexpr bool CrcLengthOk(uint32_t Length, uint32_t AppSize)
    {
        return (uint32_t)(Length - 1u) < AppSize;
    }

    // The CRC a refusal answers: the requested length, bit 0 set (the protocol's failure flag).
    constexpr uint32_t CrcRefusalValue(uint32_t Length) { return Length | 1u; }

    // Does this CRC response carry a refusal for `Length` rather than a value? A real CRC that
    // happened to equal `Length | 1` reads as a refusal - the caller then aborts, never accepts.
    constexpr bool CrcRefused(uint32_t Answer, uint32_t Length)
    {
        return Answer == CrcRefusalValue(Length);
    }

    // The range length a CRC request names (in the header's own slot).
    inline uint32_t CrcLength(const uint8_t *Frame) { return Offset(Frame); }

    // -----------------------------------------------------------------------
    // CRC32
    // -----------------------------------------------------------------------
    //
    // One step of the reflected CRC-32/ISO-HDLC (poly 0xEDB88320), fed byte by byte. Exposed as
    // a step so a device can run one loop over the device's own transport without a second copy -
    // and without a 1 KB table, which the 2 KB bootloader does not have.
    constexpr uint32_t Crc32Step(uint32_t Crc, uint8_t Byte)
    {
        Crc ^= Byte;
        for (uint8_t Bit = 0; Bit < 8; Bit++)
            Crc = (Crc >> 1) ^ ((Crc & 1u) ? 0xEDB88320u : 0u);
        return Crc;
    }

    // The standard variant's two constants in one place: start the running value at 0xFFFFFFFF and
    // XOR the finish with 0xFFFFFFFF. `Crc32` is these two around the step loop, and a device that
    // digests a range in chunks - the core's `HandleCrc` reads 256 B at a time - uses the SAME pair
    // around `Crc32Update`. That is what makes the core, the DAS and the host agree by construction
    // rather than by a copied literal (E99: the core used init 0 / no final XOR).
    constexpr uint32_t Crc32Start() { return 0xFFFFFFFFu; }
    constexpr uint32_t Crc32Finish(uint32_t Crc) { return Crc ^ 0xFFFFFFFFu; }

    // CRC32 of a whole buffer: init 0xFFFFFFFF, final XOR 0xFFFFFFFF (zlib.crc32's value).
    inline uint32_t Crc32(const uint8_t *Data, uint32_t Len)
    {
        uint32_t Crc = Crc32Start();
        while (Len--) Crc = Crc32Step(Crc, *Data++);
        return Crc32Finish(Crc);
    }

    // Incremental CRC32 update: same step function, no init/final xor - the caller brackets the
    // whole range with Crc32Start() / Crc32Finish().
    inline uint32_t Crc32Update(uint32_t Crc, const uint8_t *Data, uint32_t Len)
    {
        while (Len--) Crc = Crc32Step(Crc, *Data++);
        return Crc;
    }

    // CRC request: header-only, the length of the range in the header's own slot.
    inline void EncodeDigestRequest(uint32_t Length, uint8_t *Out)
    {
        EncodeHeaderFrame(CMD_DIGEST_REQ, Length, Out);
    }

    // CRC request, under its post-v2 name: the same 7-byte frame as EncodeDigestRequest, because
    // the two names are one command (see CMD_CRC_REQ).
    inline void EncodeCrcRequest(uint32_t Length, uint8_t *Out)
    {
        EncodeHeaderFrame(CMD_CRC_REQ, Length, Out);
    }

    // Erase request: header-only, naming the 64-byte page with its own base offset.
    inline void EncodeEraseRequest(uint32_t Offset, uint8_t *Out)
    {
        EncodeHeaderFrame(CMD_ERASE_REQ, Offset, Out);
    }

    // Jump request: header-only, the offset slot is ignored and zeroed.
    inline void EncodeJumpRequest(uint8_t *Out)
    {
        EncodeHeaderFrame(CMD_JUMP_REQ, 0, Out);
    }

    // Jump response: header-only, same 7-byte shape and the offset ignored, sent by the node
    // immediately BEFORE it jumps to the app. The send has to complete first (its own TC flag and
    // the RS485 direction pin back to RX) or the jump would cut the ack off mid-frame.
    inline void EncodeJumpResponse(uint8_t *Out)
    {
        EncodeHeaderFrame(CMD_JUMP_RESP, 0, Out);
    }

    // CRC response: same 7-byte shape as digest response, carrying the CRC32 of [0, Length) - or,
    // when the request's length was refused, that length with bit 0 set (see CrcRefusalValue).
    inline void EncodeCrcResponse(uint32_t Crc, uint8_t *Out)
    {
        Out[0] = START;
        memcpy(Out + 2, &Crc, 4);
        Out[DIGEST_RESP_SIZE - 1] = END;
        WriteControl(Out, CMD_CRC_RESP, DIGEST_RESP_SIZE);
    }

    // The control byte of a header-only frame carrying `Cmd` with the offset slot zeroed. Compile
    // time so a node can send such an ack as a constant frame instead of encoding it: the DAS
    // bootloader's 2 KB region makes every run-time encoder cost budget it does not have.
    constexpr uint8_t HeaderControlZeroOffset(uint8_t Cmd)
    {
        uint8_t Body[READ_REQ_SIZE] = {START, Cmd, 0, 0, 0, 0, END};
        return (uint8_t)(Cmd | (Parity(Body, READ_REQ_SIZE) << 4));
    }

    // Digest response: the CRC32 of the whole app space (u32) between the control byte and the end.
    inline void EncodeDigestResponse(uint32_t Crc, uint8_t *Out)
    {
        Out[0] = START;
        memcpy(Out + 2, &Crc, 4);
        Out[DIGEST_RESP_SIZE - 1] = END;
        WriteControl(Out, CMD_DIGEST_RESP, DIGEST_RESP_SIZE);
    }

    // The u32 CRC of a digest response.
    inline uint32_t DigestCrc(const uint8_t *Frame)
    {
        return (uint32_t)Frame[2] | ((uint32_t)Frame[3] << 8) | ((uint32_t)Frame[4] << 16) |
               ((uint32_t)Frame[5] << 24);
    }

    // The frame length for a command, or 0 when the command is unknown. One byte per command
    // in flash measures smaller than the compare chain on this target. The array is indexed by
    // the 4-bit command value (CMD_* constants), so each comment names the constant for clarity.
    constexpr uint8_t FRAME_SIZE_OF[16] = {
        READ_REQ_SIZE,      // CMD_IDENTIFY_REQ  (0b0000) - identify request
        IDENTIFY_RESP_SIZE, // CMD_IDENTIFY_RESP (0b0001) - identify response
        READ_REQ_SIZE,      // CMD_READ_REQ      (0b0010) - read request
        DATA_SIZE,          // CMD_READ_RESP     (0b0011) - read response
        ERASE_REQ_SIZE,     // CMD_ERASE_REQ     (0b0100) - erase request
        ERASE_RESP_SIZE,    // CMD_ERASE_RESP    (0b0101) - erase response
        DATA_SIZE,          // CMD_WRITE         (0b0110) - write (32-byte chunk)
        READ_REQ_SIZE,      // CMD_WRITE_RESP    (0b0111) - write response
        DIGEST_REQ_SIZE,    // CMD_CRC_REQ       (0b1000) - CRC of [0, Length) request
        DIGEST_RESP_SIZE,   // CMD_CRC_RESP      (0b1001) - CRC of [0, Length) response
        READ_REQ_SIZE,      // CMD_JUMP_REQ      (0b1010) - jump to app request
        READ_REQ_SIZE,      // CMD_JUMP_RESP     (0b1011) - jump response (ack before jump)
        0,                  // 0b1100 - unassigned (Docs: 0b1100-0b1111 are unassigned)
        0,                  // 0b1101 - unassigned
        0,                  // 0b1110 - unassigned
        0                   // 0b1111 - unassigned
    };

    inline uint16_t FrameSize(uint8_t Cmd)
    {
        return Cmd < 16 ? FRAME_SIZE_OF[Cmd] : 0;
    }

    // Validates a complete frame; returns the command, or INVALID when the frame is bad.
    inline uint8_t Decode(const uint8_t *Frame, uint16_t Len)
    {
        if (Len < DIGEST_REQ_SIZE || Frame[0] != START) // 7 bytes: the shortest frame there is
            return INVALID;
        if ((Frame[1] & 0xE0u) != 0) // padding (bits 5-7) must be zero
            return INVALID;
        uint8_t Cmd = (uint8_t)(Frame[1] & 0x0Fu);
        uint16_t Expect = FrameSize(Cmd);
        if (Expect == 0 || Len != Expect || Frame[Len - 1] != END)
            return INVALID;
        uint8_t Got = (uint8_t)((Frame[1] >> 4) & 1u);
        return (Got == Parity(Frame, Len)) ? Cmd : INVALID;
    }

    // What one byte read back during a raw send actually is (card t_d9feed1d).
    //
    // A raw request is verified by its echo on the half-duplex line, but a node in bootloader
    // answers ONE SILENCE WINDOW after our last byte - BL_SILENCE_BYTES = 32 byte times, ~704 us
    // at 460800 - and that reply begins inside the echo window of the last chunk. A chunk-wide
    // read compared against what was sent therefore compares the START of the node's reply
    // against our own bytes: it mismatches, the reply's head is thrown away with the chunk, and
    // the request is reported as a collision - which is why read/write never completed while
    // identify (a longer answer) did.
    //
    // Classifying each byte instead keeps the reply: a byte that is not our echo but IS the
    // start marker means the node has already accepted the whole frame and is answering, which
    // is the expected case here, not an error. Only a byte that is neither is a real collision.
    enum class EchoByte : uint8_t
    {
        Echo,     // our own byte came back: keep verifying
        Reply,    // START: the node is answering - hand it, and everything after it, to the sink
        Collision // neither: another station is driving the line
    };

    constexpr EchoByte ClassifyEchoByte(uint8_t Sent, uint8_t Got)
    {
        if (Got == Sent)
            return EchoByte::Echo;
        return Got == START ? EchoByte::Reply : EchoByte::Collision;
    }

    // -----------------------------------------------------------------------
    // Is this frame the ANSWER to the request the core has outstanding? (card t_c9a37bb8)
    // -----------------------------------------------------------------------
    //
    // The core's passthrough lets a byte sink assemble the FIRST valid frame it meets on the bus.
    // That is not the same thing as the node's answer: the line is half duplex and the core hears
    // its OWN raw request echo, which for the header-only requests (identify, read, erase) is a
    // valid 7-byte frame - 0xCA, control, four offset bytes, 0xBC. Accepting one as the answer to a
    // READ forwarded `PtRx + 6` to the app: the END marker as payload byte 0, followed by whatever
    // the reply buffer still held from the previous response. Measured on the rig 2026-11-14:
    // 30 of 4480 whole-space chunk reads were wrong, every one of them `BC || the previous
    // response's payload[1:]`, at one chunk per ~2-6 pages and at moving offsets - a read that
    // disagreed with itself, and therefore a CRC and a read-back that could never confirm an upload.
    //
    // The two predicates below make the answer checkable without giving the core any geometry of
    // its own: the response command the CID expects, and (for a read) the offset it must echo. The
    // core sends the request and knows both, so a frame that fails either is NOT the answer and has
    // to be discarded rather than forwarded.
    inline uint8_t PassthroughResponse(uint8_t Cid)
    {
        switch (Cid)
        {
            case 0x20: return CMD_IDENTIFY_RESP;
            case 0x21: return CMD_READ_RESP;
            case 0x22: return CMD_ERASE_RESP;
            case 0x23: return CMD_WRITE_RESP;
            case 0x24: return CMD_CRC_RESP;
            // 0x25 is the jump (0b1010). The node ACKS it (0b1011) and then leaves the bootloader,
            // so the core awaits that ack like every other command: a missing one is the ordinary
            // 0x03 deadline, and the node is not mistaken for lost when it did answer.
            case 0x25: return CMD_JUMP_RESP;
            default:   return INVALID;
        }
    }

    // A read response answers THIS read only when it echoes the offset that was asked for: a
    // response that arrives late (another offset's answer) is a valid frame of the right command
    // and would otherwise be forwarded as this chunk's bytes.
    inline bool ReadAnswersOffset(const uint8_t *Frame, uint32_t Asked)
    {
        return Offset(Frame) == Asked;
    }
}
