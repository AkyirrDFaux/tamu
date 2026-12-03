// Host test for the core factory image's page staging (Core/Functions/PageStage.h).
//
// The rule exists because the ESP32-C3's write request is 32 B while its SPI NOR programs a 256-byte
// page: the page used to be programmed eight times. The card (t_c41c1aed) keeps the change only if
// it is at least equal in time, so what matters here is that the staging is BEHAVIOURALLY invisible
// on the wire and on the flash - every byte the tool sent lands, in the same place, and a page that
// was never completed is never programmed. The timing half is measured on the rig, not here.
//
// The model is NOR (programming only clears bits) and it counts the programs, which is the thing
// the change is for: 23,169 chunks of a 741,392-byte image used to be 23,169 programs, and must now
// be one per page.

#include <cstdint>
#include <cstdio>
#include <cstring>

#include "Core/Functions/PageStage.h"

#include "check.h"

namespace
{
    constexpr uint32_t kChunk = 32;   // the write request's payload (protocol, frozen)
    constexpr uint32_t kPage = 256;   // the ESP32-C3's SPI NOR page
    constexpr uint32_t kSize = 4096;  // a whole erase sector of room, like the core's ota_0

    // NOR flash as the rule sees it, with every program recorded.
    struct Flash
    {
        static uint8_t Bytes[kSize];
        static int Programs;
        static bool Refuse;
        static uint32_t LastOffset;
        static uint32_t LastLength;
        static bool SawFullPage;   // a 256-byte program was issued
        static bool SawPartial;    // an abandoned page was programmed short

        static void Reset()
        {
            memset(Bytes, 0xFF, sizeof(Bytes));
            Programs = 0;
            Refuse = false;
            LastOffset = 0xFFFFFFFFu;
            LastLength = 0;
            SawFullPage = false;
            SawPartial = false;
        }

        static bool Write(uint32_t Offset, const uint8_t *Data, uint32_t Length)
        {
            Programs++;
            LastOffset = Offset;
            LastLength = Length;
            if (Length == kPage)
                SawFullPage = true;
            else
                SawPartial = true;
            if (Refuse)
                return false;
            // Programming only clears bits, like the part.
            for (uint32_t i = 0; i < Length; i++)
                Bytes[Offset + i] &= Data[i];
            return true;
        }

        static bool AllErased(uint32_t Offset, uint32_t Length)
        {
            for (uint32_t i = 0; i < Length; i++)
                if (Bytes[Offset + i] != 0xFF)
                    return false;
            return true;
        }

        static bool Holds(uint32_t Offset, const uint8_t *Src, uint32_t Length)
        {
            return memcmp(Bytes + Offset, Src, Length) == 0;
        }
    };

    uint8_t Flash::Bytes[kSize];
    int Flash::Programs = 0;
    bool Flash::Refuse = false;
    uint32_t Flash::LastOffset = 0xFFFFFFFFu;
    uint32_t Flash::LastLength = 0;
    bool Flash::SawFullPage = false;
    bool Flash::SawPartial = false;

    using Stage = PageStage::Writer<Flash, kPage, kChunk>;

    // The rig's image size, and a NOR model with room for it: 741,392 B is the core app image the
    // card's numbers were taken on (23,169 chunks of 32 B).
    constexpr uint32_t kBigImage = 741392;

    struct BigFlash
    {
        static uint8_t Bytes[kBigImage];
        static int Programs;

        static void Reset()
        {
            memset(Bytes, 0xFF, sizeof(Bytes));
            Programs = 0;
        }

        static bool Write(uint32_t Offset, const uint8_t *Data, uint32_t Length)
        {
            Programs++;
            for (uint32_t i = 0; i < Length; i++)
                Bytes[Offset + i] &= Data[i];
            return true;
        }
    };

    uint8_t BigFlash::Bytes[kBigImage];
    int BigFlash::Programs = 0;

    void Fill(uint8_t *Out, uint32_t Length, uint8_t Seed)
    {
        for (uint32_t i = 0; i < Length; i++)
            Out[i] = (uint8_t)(Seed + i * 7u + (i >> 8));
    }

    // The image's chunk at `Offset`, from a whole-image pattern.
    const uint8_t *ChunkAt(const uint8_t *Image, uint32_t Offset) { return Image + Offset; }
} // namespace

int main()
{
    uint8_t Image[kSize];
    Fill(Image, sizeof(Image), 0x31);

    // --- 1. Eight chunks make ONE program, and the page holds exactly the image -----
    Flash::Reset();
    {
        Stage S;
        for (uint32_t Off = 0; Off < kPage; Off += kChunk)
        {
            const bool Ok = S.Write(Off, ChunkAt(Image, Off));
            CHECK(Ok);
            // Everything but the page's last chunk is HELD: nothing has been programmed yet.
            if (Off + kChunk < kPage)
            {
                CHECK_EQ(Flash::Programs, 0);
                CHECK_EQ(S.Pending(), Off + kChunk);
            }
        }
        CHECK_EQ(Flash::Programs, 1);          // one program for eight chunks
        CHECK_EQ(Flash::LastOffset, 0u);
        CHECK_EQ(Flash::LastLength, kPage);    // the whole page
        CHECK(Flash::SawFullPage);
        CHECK(Flash::Holds(0, Image, kPage));
        CHECK_EQ(S.Pending(), 0u);             // and the buffer is empty again
    }

    // --- 2. A SKIPPED chunk (the client's 0xFF shortcut) does not break the page ----
    // The core's client does not send a chunk that wants all 0xFF, because the erase already left it
    // blank. So chunk 3 of this page never arrives: the gap is filled with 0xFF, the page still
    // programs once, and the flash matches the page byte for byte.
    Flash::Reset();
    {
        uint8_t Page[kPage];
        memcpy(Page, Image, kPage);
        memset(Page + 3 * kChunk, 0xFF, kChunk); // the chunk the client skips
        Stage S;
        for (uint32_t Off = 0; Off < kPage; Off += kChunk)
        {
            if (Off == 3 * kChunk)
                continue; // not sent
            CHECK(S.Write(Off, ChunkAt(Page, Off)));
        }
        CHECK_EQ(Flash::Programs, 1);
        CHECK_EQ(Flash::LastLength, kPage);
        CHECK(Flash::Holds(0, Page, kPage));
    }

    // --- 3. Two pages in order: one program each, in front of its own bytes ---------
    Flash::Reset();
    {
        Stage S;
        for (uint32_t Page = 0; Page < 2; Page++)
            for (uint32_t Off = 0; Off < kPage; Off += kChunk)
                CHECK(S.Write(Page * kPage + Off, ChunkAt(Image, Page * kPage + Off)));
        CHECK_EQ(Flash::Programs, 2);
        CHECK(Flash::Holds(0, Image, 2 * kPage));
    }

    // --- 4. An abandoned page is PROGRAMMED, not dropped ---------------------------
    // A page whose last chunks were skipped is only complete when someone abandons it - the next
    // page's first chunk, or the flush at the end of the pass. Dropping it would lose real data
    // the tool has already been acked for.
    Flash::Reset();
    {
        uint8_t Page[kPage];
        memcpy(Page, Image, kPage);
        memset(Page + 5 * kChunk, 0xFF, kPage - 5 * kChunk); // the rest of this page is blank
        Stage S;
        // Page 0: only its first five chunks (the rest want 0xFF, so the client skips them).
        for (uint32_t Off = 0; Off < 5 * kChunk; Off += kChunk)
            CHECK(S.Write(Off, ChunkAt(Page, Off)));
        CHECK_EQ(Flash::Programs, 0);   // held
        CHECK_EQ(S.Pending(), 5 * kChunk);

        // The next page's first chunk abandons it: page 0 programs (as far as it was filled), then
        // page 1 starts.
        CHECK(S.Write(kPage, ChunkAt(Image, kPage)));
        CHECK_EQ(Flash::Programs, 1);
        CHECK_EQ(Flash::LastOffset, 0u);
        CHECK_EQ(Flash::LastLength, 5 * kChunk); // never padded past what the tool sent
        CHECK(Flash::SawPartial);
        CHECK(Flash::Holds(0, Page, 5 * kChunk));
        CHECK(Flash::AllErased(5 * kChunk, kPage - 5 * kChunk)); // the tail is untouched
    }

    // --- 5. The end of the pass flushes the tail page -------------------------------
    // The image's last page is a partial one: the CRC request (or a read, or the jump) flushes it,
    // or the last bytes of the image would never be programmed.
    Flash::Reset();
    {
        Stage S;
        const uint32_t Tail = kPage + 5 * kChunk; // one whole page plus five chunks
        for (uint32_t Off = 0; Off < Tail; Off += kChunk)
            CHECK(S.Write(Off, ChunkAt(Image, Off)));
        CHECK_EQ(Flash::Programs, 1);            // the first page, complete
        CHECK_EQ(S.Pending(), 5 * kChunk);       // the tail is held
        CHECK(S.Flush());
        CHECK_EQ(Flash::Programs, 2);
        CHECK_EQ(Flash::LastOffset, kPage);
        CHECK_EQ(Flash::LastLength, 5 * kChunk);
        CHECK(Flash::Holds(0, Image, Tail));
        CHECK_EQ(S.Pending(), 0u);
        CHECK(S.Flush());                        // a flush with nothing held writes nothing
        CHECK_EQ(Flash::Programs, 2);
    }

    // --- 6. Dropped means NOT programmed (an erase of that sector) ------------------
    Flash::Reset();
    {
        Stage S;
        for (uint32_t Off = 0; Off < 4 * kChunk; Off += kChunk)
            CHECK(S.Write(Off, ChunkAt(Image, Off)));
        CHECK_EQ(S.Pending(), 4 * kChunk);
        S.Drop();
        CHECK_EQ(Flash::Programs, 0);
        CHECK(Flash::AllErased(0, kSize));
        CHECK(S.Flush());                        // nothing left to flush
        CHECK_EQ(Flash::Programs, 0);
    }

    // --- 7. A refused program is reported, and nothing is left staged --------------
    // The caller answers with the page's address and bit 0 set; the tool then erases and rewrites
    // the page. A refusal must not leave the page half-staged, or the next chunk would program a
    // page whose first half is gone.
    Flash::Reset();
    Flash::Refuse = true;
    {
        Stage S;
        for (uint32_t Off = 0; Off < kPage - kChunk; Off += kChunk)
            CHECK(S.Write(Off, ChunkAt(Image, Off)));
        CHECK(!S.Write(kPage - kChunk, ChunkAt(Image, kPage - kChunk))); // the page program failed
        CHECK_EQ(S.Pending(), 0u);
        CHECK(Flash::AllErased(0, kSize)); // nothing landed

        // The recovery: the tool erases the page and sends it again.
        Flash::Refuse = false;
        for (uint32_t Off = 0; Off < kPage; Off += kChunk)
            CHECK(S.Write(Off, ChunkAt(Image, Off)));
        CHECK(Flash::Holds(0, Image, kPage));
    }

    // --- 8. A re-sent chunk is idempotent ------------------------------------------
    Flash::Reset();
    {
        Stage S;
        CHECK(S.Write(0, ChunkAt(Image, 0)));
        CHECK(S.Write(0, ChunkAt(Image, 0)));   // the ack was lost: sent again
        CHECK_EQ(S.Pending(), kChunk);
        for (uint32_t Off = kChunk; Off < kPage; Off += kChunk)
            CHECK(S.Write(Off, ChunkAt(Image, Off)));
        CHECK_EQ(Flash::Programs, 1);
        CHECK(Flash::Holds(0, Image, kPage));

        // A chunk re-sent AFTER its page was programmed does not re-program it.
        CHECK(S.Write(kChunk, ChunkAt(Image, kChunk)));
        CHECK_EQ(Flash::Programs, 1);
        CHECK(Flash::Holds(0, Image, kPage));
    }

    // --- 9. A whole image: one program per page, every byte in place ----------------
    // The rig's numbers, in miniature: a 741,392-byte image is 23,169 chunks. Written chunk by
    // chunk (with every blank chunk skipped, as the client does) it must be 2,897 programs - one
    // per 256-byte page - and the flash must equal the image exactly.
    {
        static uint8_t Big[kBigImage];
        Fill(Big, kBigImage, 0x5A);
        // Punch one blank chunk every 1024 B, like a real ESP image's padding: the client skips
        // each of them, and no page is left wholly blank (a wholly blank page is skipped whole by
        // the client and never reaches the bootloader at all).
        for (uint32_t i = 0; i < kBigImage; i++)
            if (i % 1024 < kChunk)
                Big[i] = 0xFF;

        BigFlash::Reset();
        PageStage::Writer<BigFlash, kPage, kChunk> S;
        uint32_t Chunks = 0;
        uint32_t Skipped = 0;
        for (uint32_t Off = 0; Off < kBigImage; Off += kChunk)
        {
            bool Blank = true;
            for (uint32_t i = 0; i < kChunk && Off + i < kBigImage; i++)
                if (Big[Off + i] != 0xFF)
                    Blank = false;
            if (Blank)
            {
                Skipped++; // the client's shortcut: the erase already left it blank
                continue;
            }
            Chunks++;
            CHECK(S.Write(Off, Big + Off));
        }
        CHECK(S.Flush()); // the closing CRC flushes the tail page

        // One program per page that carries data (a page the client skipped whole was erased and
        // stays blank, so it never reaches the bootloader): 2,896 of the image's 2,897 pages here,
        // because its last 16 bytes are part of the blank chunk the punch took out.
        uint32_t PagesWithData = 0;
        for (uint32_t Page = 0; Page < kBigImage; Page += kPage)
        {
            bool Any = false;
            for (uint32_t i = Page; i < Page + kPage && i < kBigImage; i++)
                if (Big[i] != 0xFF)
                    Any = true;
            if (Any)
                PagesWithData++;
        }
        CHECK_EQ(BigFlash::Programs, PagesWithData);
        CHECK(BigFlash::Programs < (int)Chunks);             // and far fewer than the chunks sent
        CHECK(memcmp(BigFlash::Bytes, Big, kBigImage) == 0); // byte for byte
        std::printf("whole image: %u B, %u chunks sent (%u skipped as blank), %d page programs "
                    "for %u pages with data\n",
                    kBigImage, Chunks, Skipped, BigFlash::Programs, PagesWithData);
    }

    std::printf("== page-staging tests (core write pass: one program per 256 B page): "
                "%d checks, %d failures ==\n",
                checks, failures);
    return failures == 0 ? 0 : 1;
}
