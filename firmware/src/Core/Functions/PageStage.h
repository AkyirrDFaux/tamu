#pragma once

// Page staging for a bootloader whose write request is SMALLER than the flash page it programs.
//
// The ESP32-C3 (core factory image) takes a 32-byte write chunk but its SPI NOR programs a 256-byte
// page in one operation, so the page used to be programmed eight times for one image page. This
// rule collects a page's chunks and hands the flash one program per page. The DAS (CH32V003) has
// the same shape one page down - two 32-byte chunks into a 64-byte page
// (Core/Functions/Bootloader.h, WriteChunk) - and the owner asked for it on the core "for
// consistency"; whether it also wins time is measured, not assumed, so the caller can build without
// it (TAMU_BENCH_PER_CHUNK_WRITE in Bootloader/CoreBootloader.cpp).
//
// The rule, all of it:
//   * a chunk for a NEW page abandons the page in the buffer: that page is programmed first (its
//     data is real and the tool has moved on), then the new page starts;
//   * a chunk past the buffer's end leaves a GAP, which is filled with 0xFF - the bytes an erase
//     leaves, and what programming 0xFF writes (nothing: programming only clears bits). The core's
//     client skips a chunk that wants 0xFF (app/lib/core/bootloader_client.dart, _rewritePage), so
//     without this rule a page containing a blank chunk could never complete;
//   * a page is programmed the moment it is COMPLETE (its last byte filled), and an abandoned page
//     is programmed as far as it was filled - never padded past what the tool sent, so a stale tail
//     past the image is untouched;
//   * a page is never programmed twice and never half-programmed: a page that is dropped (a reset,
//     an erase of its sector) reads back blank, which the client's read-back verify catches;
//   * a chunk re-sent inside a staged page is idempotent (it rewrites the same bytes), and a chunk
//     re-sent after its page was programmed is staged again and never re-programs that page unless
//     the whole page arrives a second time - which writes the same bytes again, as NOR allows.
//
// The flash is an adapter with one member:
//     static bool Write(uint32_t Offset, const uint8_t *Data, uint32_t Length);
// returning true when the bytes landed. PageSize must be a power of two and a whole number of
// ChunkSize chunks. Host-tested in test/native/page_stage_test.cpp.

#include <cstdint>
#include <cstring>

namespace PageStage
{
    template <typename Flash, uint32_t PageSize, uint32_t ChunkSize>
    class Writer
    {
        static_assert(PageSize % ChunkSize == 0, "a page is a whole number of chunks");
        static_assert((PageSize & (PageSize - 1u)) == 0, "the page size is a power of two");
        static_assert((ChunkSize & (ChunkSize - 1u)) == 0, "the chunk size is a power of two");

    public:
        // One write chunk. False means the flash refused a program - the page this chunk belongs
        // to, or the one it abandoned - so the caller answers with a page address and bit 0 set.
        bool Write(uint32_t Offset, const uint8_t *Payload)
        {
            const uint32_t Page = Offset & ~(PageSize - 1u);
            if (Page != Base && !Flush())
                return false; // the flash refused the page this chunk abandoned
            Base = Page;

            const uint32_t InPage = Offset & (PageSize - 1u);
            if (InPage > Len)
            {
                std::memset(Buf + Len, 0xFF, InPage - Len); // the chunks the tool did not send
                Len = InPage;
            }
            std::memcpy(Buf + InPage, Payload, ChunkSize);
            if (InPage + ChunkSize > Len)
                Len = InPage + ChunkSize;
            if (Len < PageSize)
                return true; // held: the page programs when it is complete
            return Flush();
        }

        // Programs what the buffer holds and empties it: a complete page whole, an abandoned one
        // only as far as it was filled. Called where a pass ends (the CRC, a read, a jump) so the
        // tool never reads a page back that is still only in RAM.
        bool Flush()
        {
            if (Len == 0)
                return true;
            const bool Ok = Flash::Write(Base, Buf, Len);
            Drop();
            return Ok;
        }

        // The page in the buffer is dropped, not programmed - it is about to be blanked (an erase
        // of its sector) or bypassed (a new write pass).
        void Drop()
        {
            Base = 0xFFFFFFFFu;
            Len = 0;
        }

        uint32_t Pending() const { return Len; }  // bytes of a page held, not yet programmed
        uint32_t PendingPage() const { return Base; }

    private:
        // A complete page is the erase unit a program may touch; an abandoned one is programmed as
        // far as it was filled, so a stale tail past the image is never written.
        uint8_t Buf[PageSize] = {};
        uint32_t Base = 0xFFFFFFFFu;
        uint32_t Len = 0;
    };
} // namespace PageStage
