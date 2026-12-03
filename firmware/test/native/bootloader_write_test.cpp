// Host test for the bootloader's chunk writer and page eraser (Core/Functions/Bootloader.h,
// protocol v2: the erase is its own command, and a page is programmed once from a staging buffer).
//
// The rule the node runs is thin, and v2 split one thing in two:
//
//   * WriteChunk only PROGRAMS. It no longer erases anything - a page is blanked by the ERASE
//     command (ErasePage) - so a lost write costs one re-sent page and can never leave a page
//     blank, which is the E85 shape the erase-in-write rule could not remove;
//   * a page is STAGED, not programmed per chunk: the two 32-byte chunks are copied into a
//     64-byte buffer as they arrive and the page is programmed ONCE, when its second chunk
//     arrives (the CH32V003's fast page program: one 2.4 ms pulse instead of 16 half-word
//     programs). A PAGE-START chunk is HELD - its ack names it so the tool can move on, but
//     nothing is programmed yet, and a page whose second chunk never arrives stays blank;
//   * a second-half chunk whose page-start is not the chunk just staged is REFUSED with the PAGE
//     named: there is nothing to program it with, and refusing is what keeps a lost page-start an
//     erased page instead of a half-written one;
//   * the one page check that remains runs on a PAGE-START chunk only (offset % PAGE_SIZE == 0):
//     the page's first word must read 0xFFFFFFFF, or the chunk is REFUSED with the PAGE named.
//     It catches a tool writing into a page it never erased - and it runs before anything is
//     staged, so it is also what proves the page blank before the fast program;
//   * the ack rule is the verification: the response names the chunk only when the whole page read
//     back as staged (the read-back is the adapter's page program's answer), names the PAGE (bit 0
//     set) when the page could not be written, and keeps the previous offset when nothing was
//     touched;
//   * the write is BOUNDED at the code space (the caller passes the region size AND the code space
//     inside it): a chunk past the code space is refused with its PAGE named, exactly as an erase
//     there is. The last 512 B of the app region is the app's own storage, and without this bound a
//     MID-PAGE chunk in the tail is programmed and acked as written (flash programming only clears
//     bits), while a PAGE-START chunk there only looks refused by accident - the storage's first
//     word happens not to be blank;
//   * ErasePage blanks the page its offset NAMES - the offset must be page-aligned, and a
//     misaligned one is refused with the flag (never rounded into the page below it) - and answers
//     with the page, with bit 0 set when the page is not blank afterwards (a failed erase, an
//     offset past the region, or a misaligned offset, which is answered with its own value).
//
// The model below is NOR, like the chip: programming only clears bits, so a page written onto a
// page that was not blank reads back different. The test drives the REAL rule - WriteChunk,
// WriteAck and ErasePage are the functions the node runs; only the register access behind the
// adapter is modelled here.

#include <cstdint>
#include <cstdio>
#include <cstring>

#include "Core/Functions/Bootloader.h"

#include "check.h"

namespace
{
    constexpr uint32_t kAppSize = 0x3800; // the DAS upload window (APP_LIMIT - APP_BASE)
    // The code space inside the window: what a write AND an erase may reach (storage above).
    constexpr uint32_t kCodeSize = 0x3600;

    // A NOR flash seen through the offsets the bootloader uses (0 == APP_BASE). Static state, like
    // fake_flash.h: the rule calls the adapter's members on the type.
    struct NorFlash
    {
        static uint8_t Bytes[kAppSize];
        static int Erases;
        static int Unlocks;
        static int Locks;
        static bool EraseTakesEffect;  // false models an erase the controller declines to perform
        static bool ProgramTakesEffect; // false models a page program that does not commit

        static void Reset()
        {
            memset(Bytes, 0xFF, sizeof(Bytes));
            Erases = Unlocks = Locks = 0;
            EraseTakesEffect = ProgramTakesEffect = true;
        }

        // The device's page erase reports the read-back of the page's first word, not its intent.
        static bool ErasePage(uint32_t Offset)
        {
            Erases++;
            const uint32_t Page = Offset & ~(Bootloader::PAGE_SIZE - 1u);
            if (EraseTakesEffect) memset(Bytes + Page, 0xFF, Bootloader::PAGE_SIZE);
            return FirstWord(Page) == 0xFFFFFFFFu;
        }

        // The node's fast page program: the whole 64-byte page is committed in one pulse, and the
        // adapter answers whether every word read back as staged - that read-back IS the write
        // ack's verification. Programming only clears bits, like NOR, so a page that is not blank
        // reads back different and the rule refuses it.
        static bool ProgramPage(uint32_t Offset, const uint32_t *Data)
        {
            const uint32_t Page = Offset & ~(Bootloader::PAGE_SIZE - 1u);
            bool Landed = true;
            for (uint32_t i = 0; i < Bootloader::PAGE_SIZE / 4; i++)
            {
                uint32_t Word;
                memcpy(&Word, Bytes + Page + i * 4u, sizeof(Word));
                if (ProgramTakesEffect) Word &= Data[i];
                memcpy(Bytes + Page + i * 4u, &Word, sizeof(Word));
                if (Word != Data[i]) Landed = false;
            }
            return Landed;
        }

        static uint32_t ReadWord(uint32_t Offset)
        {
            uint32_t Word;
            memcpy(&Word, Bytes + Offset, sizeof(Word));
            return Word;
        }

        static void Unlock() { Unlocks++; }
        static void Lock() { Locks++; }

        static uint32_t FirstWord(uint32_t Offset)
        {
            uint32_t Word;
            memcpy(&Word, Bytes + (Offset & ~(Bootloader::PAGE_SIZE - 1u)), sizeof(Word));
            return Word;
        }
        static void Fill(uint32_t Offset, const uint8_t *Src, uint32_t Len) { memcpy(Bytes + Offset, Src, Len); }
        static void FillByte(uint32_t Offset, uint8_t Value, uint32_t Len) { memset(Bytes + Offset, Value, Len); }
        static bool Holds(uint32_t Offset, const uint8_t *Src, uint32_t Len)
        {
            return memcmp(Bytes + Offset, Src, Len) == 0;
        }
        static bool AllErased(uint32_t Offset, uint32_t Len)
        {
            for (uint32_t i = 0; i < Len; i++)
                if (Bytes[Offset + i] != 0xFF) return false;
            return true;
        }
    };

    uint8_t NorFlash::Bytes[kAppSize];
    int NorFlash::Erases = 0;
    int NorFlash::Unlocks = 0;
    int NorFlash::Locks = 0;
    bool NorFlash::EraseTakesEffect = true;
    bool NorFlash::ProgramTakesEffect = true;

    uint32_t Last = 0xFFFFFFFFu;

    // The node's write handler, less the response frame: this IS the rule under test, and the value
    // it returns is exactly what the write response carries. Both bounds are the caller's: the app
    // region and the code space inside it (the DAS handler passes APP_SIZE and APP_CODE_SIZE).
    uint32_t HandleWrite(uint32_t Offset, const uint8_t *Payload)
    {
        const Bootloader::ChunkResult R =
            Bootloader::WriteChunk<NorFlash>(Offset, Payload, kAppSize, kCodeSize, Last);
        return Bootloader::WriteAck(R, Offset, Last);
    }

    // The node's erase handler, less the response frame: the page it blanked, bit 0 = not blank.
    uint32_t HandleErase(uint32_t Offset) { return Bootloader::ErasePage<NorFlash>(Offset, kCodeSize); }

    void Pattern(uint8_t *Out, uint32_t Offset, uint8_t Seed)
    {
        for (uint32_t i = 0; i < Bootloader::PAYLOAD_SIZE; i++)
            Out[i] = (uint8_t)(Seed + Offset + i * 7u);
    }

    // The page a response's offset names, for the "it answered with the PAGE" assertions.
    uint32_t AckPage(uint32_t Ack) { return Ack & ~1u; }

    // A whole 64-byte page of image bytes, from the two chunk patterns.
    void Page(uint8_t *Out, uint32_t PageOffset, uint8_t Seed)
    {
        Pattern(Out, PageOffset, Seed);
        Pattern(Out + Bootloader::PAYLOAD_SIZE, PageOffset + Bootloader::PAYLOAD_SIZE, Seed);
    }
} // namespace

int main()
{
    using namespace Bootloader;
    uint8_t Chunk[PAYLOAD_SIZE];

    // --- 1. The v2 upload shape: erase the page, write both chunks, no erase in the writes ---
    NorFlash::Reset();
    Last = 0xFFFFFFFFu;
    {
        CHECK_EQ(HandleErase(0), 0u);            // the page, unflagging
        CHECK(NorFlash::AllErased(0, PAGE_SIZE));
        CHECK_EQ(NorFlash::Erases, 1);

        Pattern(Chunk, 0, 0x10);
        CHECK_EQ(HandleWrite(0, Chunk), 0u);     // the page-start chunk: held, acked
        // THE FLUSH RULE: the page-start chunk is staged, not programmed. Until its page's second
        // chunk arrives the page still reads blank - so a session that stops here leaves an erased
        // page, not a half-written one.
        CHECK(NorFlash::AllErased(0, PAGE_SIZE));
        CHECK_EQ(NorFlash::Unlocks, 0);          // and the flash controller was not even touched

        Pattern(Chunk, PAYLOAD_SIZE, 0x10);
        CHECK_EQ(HandleWrite(PAYLOAD_SIZE, Chunk), PAYLOAD_SIZE);
        CHECK_EQ(NorFlash::Unlocks, 1);          // one page program, one unlock/lock pair
        CHECK_EQ(NorFlash::Locks, 1);

        // The write path erased nothing: the only erase is the command's.
        CHECK_EQ(NorFlash::Erases, 1);

        uint8_t Whole[64];
        Page(Whole, 0, 0x10);
        CHECK(NorFlash::Holds(0, Whole, sizeof(Whole)));
    }

    // --- 2. Two pages in order: one erase each, in front of its chunks -------------
    NorFlash::Reset();
    Last = 0xFFFFFFFFu;
    {
        for (uint32_t p = 0; p < 2; p++)
        {
            const uint32_t Base = p * PAGE_SIZE;
            CHECK_EQ(HandleErase(Base), Base);
            Pattern(Chunk, Base, 0x20);
            CHECK_EQ(HandleWrite(Base, Chunk), Base);
            Pattern(Chunk, Base + PAYLOAD_SIZE, 0x20);
            CHECK_EQ(HandleWrite(Base + PAYLOAD_SIZE, Chunk), Base + PAYLOAD_SIZE);
        }
        CHECK_EQ(NorFlash::Erases, 2);
        CHECK_EQ(NorFlash::Unlocks, 2); // one unlock per PAGE now, not per chunk
        CHECK_EQ(NorFlash::Locks, 2);

        uint8_t Whole[64];
        for (uint32_t p = 0; p < 2; p++)
        {
            Page(Whole, p * PAGE_SIZE, 0x20);
            CHECK(NorFlash::Holds(p * PAGE_SIZE, Whole, sizeof(Whole)));
        }
    }

    // --- 3. A lost second chunk leaves the page BLANK, and one re-send repairs it ---
    // The staging design is what makes this true: nothing is programmed until the page is complete,
    // so the page the upload abandoned still reads 0xFF and its page-start is accepted again.
    NorFlash::Reset();
    Last = 0xFFFFFFFFu;
    {
        CHECK_EQ(HandleErase(0), 0u);
        Pattern(Chunk, 0, 0x30);
        CHECK_EQ(HandleWrite(0, Chunk), 0u);
        // the second chunk is "lost" (never sent): the page must still be blank
        CHECK(NorFlash::AllErased(0, PAGE_SIZE));
        Pattern(Chunk, PAYLOAD_SIZE, 0x30);
        CHECK_EQ(HandleWrite(PAYLOAD_SIZE, Chunk), PAYLOAD_SIZE);
        CHECK_EQ(NorFlash::Erases, 1);
        uint8_t Whole[64];
        Page(Whole, 0, 0x30);
        CHECK(NorFlash::Holds(0, Whole, sizeof(Whole)));
    }
    // --- 4. A page-start chunk into a page that still holds data is REFUSED -------
    // The tool skipped the erase (lost ack, or an uploader that assumes the old behaviour). The
    // chunk must not program into dirty bits, and the answer names the page so the tool erases it.
    NorFlash::Reset();
    {
        uint8_t Old[64];
        for (uint32_t i = 0; i < 64; i++) Old[i] = (uint8_t)(0xA0 + i);
        NorFlash::Fill(0, Old, sizeof(Old));
        Last = 0x1234u;

        Pattern(Chunk, 0, 0x40);
        const uint32_t Ack = HandleWrite(0, Chunk);
        CHECK(Ack != 0u);                            // not an ack
        CHECK_EQ(Ack, 0x1u);                         // the PAGE (0) with the failure flag
        CHECK_EQ(AckPage(Ack), 0u);
        CHECK_EQ(Last, 0x1234u);                     // progress did not move
        CHECK(NorFlash::Holds(0, Old, PAYLOAD_SIZE)); // and the page is untouched
        CHECK_EQ(NorFlash::Erases, 0);               // the write did not erase it either

        // The tool's recovery: erase, then write the page again.
        CHECK_EQ(HandleErase(0), 0u);
        CHECK_EQ(HandleWrite(0, Chunk), 0u);
    }

    // --- 5. A second-half chunk with no staged page-start is REFUSED ----------------
    // There is nothing to program it with: the page program needs all 64 bytes. Refusing (with the
    // page named) is what keeps a lost page-start from turning into a half-written page, and nothing
    // is staged or programmed by the refusal.
    NorFlash::Reset();
    {
        NorFlash::FillByte(0, 0x00, PAYLOAD_SIZE); // the page's first half holds data
        Last = 0xFFFFFFFFu;

        Pattern(Chunk, PAYLOAD_SIZE, 0x50);
        CHECK_EQ(HandleWrite(PAYLOAD_SIZE, Chunk), 0x1u); // the PAGE, flagged
        CHECK(NorFlash::AllErased(PAYLOAD_SIZE, PAYLOAD_SIZE));
        CHECK_EQ(NorFlash::Unlocks, 0); // the flash controller was not touched

        // The page-start chunk still runs its own check: this page is not blank, so it is refused.
        Pattern(Chunk, 0, 0x50);
        CHECK_EQ(HandleWrite(0, Chunk), 0x1u);
    }

    // --- 6. A page program that does not commit is REFUSED -------------------------
    // The read-back is the ack's verification: the page program reports false when a word does not
    // read back as staged, and the ack names the page instead of the chunk. The tool then erases and
    // rewrites the page.
    NorFlash::Reset();
    {
        CHECK_EQ(HandleErase(0), 0u);
        Last = 0xFFFFFFFFu;
        NorFlash::ProgramTakesEffect = false; // the controller declines the program

        Pattern(Chunk, 0, 0x60);
        CHECK_EQ(HandleWrite(0, Chunk), 0u); // staged (its page-start check passed: blank page)
        Pattern(Chunk, PAYLOAD_SIZE, 0x60);
        const uint32_t Ack = HandleWrite(PAYLOAD_SIZE, Chunk);
        CHECK(Ack != PAYLOAD_SIZE);
        CHECK_EQ(Ack, 0x1u); // the page it could not write
        CHECK(!NorFlash::Holds(PAYLOAD_SIZE, Chunk, PAYLOAD_SIZE));
        CHECK_EQ(NorFlash::Erases, 1); // the write did not erase it either

        // The recovery: the page is blank (nothing landed), so erase + both chunks works.
        NorFlash::ProgramTakesEffect = true;
        CHECK_EQ(HandleErase(0), 0u);
        Pattern(Chunk, 0, 0x60);
        CHECK_EQ(HandleWrite(0, Chunk), 0u);
        Pattern(Chunk, PAYLOAD_SIZE, 0x60);
        CHECK_EQ(HandleWrite(PAYLOAD_SIZE, Chunk), PAYLOAD_SIZE);
        uint8_t Whole[64];
        Page(Whole, 0, 0x60);
        CHECK(NorFlash::Holds(0, Whole, sizeof(Whole)));
    }

    // --- 7. Retries: a completed page refuses both of its chunks again --------------
    // Neither a re-sent page-start (its page is no longer blank) nor a re-sent second chunk (the
    // chunk it must join is not the one just staged) is acked: the tool's recovery is erase + both
    // chunks, and the page survives the refusals untouched.
    NorFlash::Reset();
    Last = 0xFFFFFFFFu;
    {
        CHECK_EQ(HandleErase(0), 0u);
        Pattern(Chunk, 0, 0x70);
        CHECK_EQ(HandleWrite(0, Chunk), 0u);
        Pattern(Chunk, PAYLOAD_SIZE, 0x70);
        CHECK_EQ(HandleWrite(PAYLOAD_SIZE, Chunk), PAYLOAD_SIZE);
        CHECK_EQ(HandleWrite(PAYLOAD_SIZE, Chunk), 0x1u); // re-sent second chunk: the page
        CHECK_EQ(HandleWrite(0, Chunk), 0x1u);            // re-sent page start: the page

        uint8_t Whole[64];
        Page(Whole, 0, 0x70);
        CHECK(NorFlash::Holds(0, Whole, sizeof(Whole))); // and nothing was damaged by the refusals

        // The tool's recovery, and the page is exactly the image again.
        CHECK_EQ(HandleErase(0), 0u);
        Pattern(Chunk, 0, 0x70);
        CHECK_EQ(HandleWrite(0, Chunk), 0u);
        Pattern(Chunk, PAYLOAD_SIZE, 0x70);
        CHECK_EQ(HandleWrite(PAYLOAD_SIZE, Chunk), PAYLOAD_SIZE);
        CHECK(NorFlash::Holds(0, Whole, sizeof(Whole)));
    }

    // --- 8. Misaligned and out-of-range chunks touch nothing ----------------------
    NorFlash::Reset();
    {
        Last = 0x0040u;
        Pattern(Chunk, 0, 0x80);

        CHECK_EQ(HandleWrite(0x10u, Chunk), 0x0040u);          // not 32-byte aligned
        CHECK_EQ(HandleWrite(kAppSize - 16u, Chunk), 0x0040u);  // 16 bytes left: does not fit
        CHECK_EQ(HandleWrite(kAppSize, Chunk), 0x0040u);        // exactly at the end
        CHECK_EQ(HandleWrite(0xFFFFFFF8u, Chunk), 0x0040u);     // wraps if the bound is a sum
        CHECK(NorFlash::AllErased(0, sizeof(NorFlash::Bytes))); // no flash was touched

        // The last CODE page of the region: erase it, then its two chunks. (The page above it is
        // the storage page, which an erase refuses.)
        const uint32_t LastCodePage = kCodeSize - PAGE_SIZE;
        CHECK_EQ(HandleErase(LastCodePage), LastCodePage);
        Pattern(Chunk, LastCodePage, 0x80);
        CHECK_EQ(HandleWrite(LastCodePage, Chunk), LastCodePage);
        Pattern(Chunk, LastCodePage + PAYLOAD_SIZE, 0x80);
        CHECK_EQ(HandleWrite(LastCodePage + PAYLOAD_SIZE, Chunk), LastCodePage + PAYLOAD_SIZE);
    }

    // --- 9. ErasePage: the page, the alignment refusal, the bound, a failed erase ----
    NorFlash::Reset();
    {
        // A page's own base offset names it, and it is blanked.
        CHECK_EQ(HandleErase(PAGE_SIZE), PAGE_SIZE);
        CHECK(NorFlash::AllErased(PAGE_SIZE, PAGE_SIZE));
        CHECK_EQ(NorFlash::Erases, 1);

        // A misaligned offset is REFUSED with the flag and blanks nothing - never rounded down
        // into the page below it. An erase is the one destructive command, so a tool computing a
        // bad offset has to see the refusal instead of a page it never asked about.
        NorFlash::FillByte(PAGE_SIZE * 2u, 0x5A, PAGE_SIZE);
        CHECK_EQ(HandleErase(PAGE_SIZE * 2u + 5u), (PAGE_SIZE * 2u + 5u) | 1u);
        CHECK_EQ(NorFlash::Erases, 1);                                     // no erase ran
        CHECK_EQ(*(NorFlash::Bytes + PAGE_SIZE * 2u), 0x5A);                // untouched, not blanked
        CHECK_EQ(HandleErase(1u), 1u | 1u);                                // the smallest misalignment
        CHECK_EQ(HandleErase(PAGE_SIZE - 1u), (PAGE_SIZE - 1u) | 1u);
        CHECK_EQ(NorFlash::Erases, 1);

        // The last code page is inside the bound; the storage page above it is not, and is not
        // touched: a tool cannot wipe the app's own file table through an erase.
        const uint32_t LastCodePage = kCodeSize - PAGE_SIZE;
        CHECK_EQ(HandleErase(LastCodePage), LastCodePage);
        CHECK_EQ(HandleErase(kCodeSize), kCodeSize | 1u);            // the storage page: refused
        CHECK_EQ(HandleErase(kCodeSize + 0x40u), (kCodeSize + 0x40u) | 1u);
        CHECK(NorFlash::AllErased(kCodeSize, kAppSize - kCodeSize)); // nothing above was erased
        CHECK_EQ(NorFlash::Erases, 2);                               // only the two real erases ran

        // An erase the controller declines to perform is answered with the flag, so the tool does
        // not go on to write into a page that still holds data.
        NorFlash::EraseTakesEffect = false;
        NorFlash::FillByte(PAGE_SIZE * 3u, 0x00, PAGE_SIZE);
        CHECK_EQ(HandleErase(PAGE_SIZE * 3u), PAGE_SIZE * 3u | 1u);
        NorFlash::EraseTakesEffect = true;
    }

    // --- 10. The delta upload: one dirty page re-erased, the clean one kept ------
    // Two pages hold an image; page 1 differs. The tool erases page 1 and writes its two chunks;
    // page 0 must keep every byte and must not be erased.
    NorFlash::Reset();
    Last = 0xFFFFFFFFu;
    {
        for (uint32_t p = 0; p < 2; p++)
        {
            CHECK_EQ(HandleErase(p * PAGE_SIZE), p * PAGE_SIZE);
            Pattern(Chunk, p * PAGE_SIZE, 0x90);
            CHECK_EQ(HandleWrite(p * PAGE_SIZE, Chunk), p * PAGE_SIZE);
            Pattern(Chunk, p * PAGE_SIZE + PAYLOAD_SIZE, 0x90);
            CHECK_EQ(HandleWrite(p * PAGE_SIZE + PAYLOAD_SIZE, Chunk), p * PAGE_SIZE + PAYLOAD_SIZE);
        }
        uint8_t Clean[64];
        Page(Clean, 0, 0x90);
        CHECK(NorFlash::Holds(0, Clean, sizeof(Clean)));

        const int ErasesAfterFirstPass = NorFlash::Erases;
        // The delta: page 1 changes.
        CHECK_EQ(HandleErase(PAGE_SIZE), PAGE_SIZE);
        Pattern(Chunk, PAGE_SIZE, 0xA0);
        CHECK_EQ(HandleWrite(PAGE_SIZE, Chunk), PAGE_SIZE);
        Pattern(Chunk, PAGE_SIZE + PAYLOAD_SIZE, 0xA0);
        CHECK_EQ(HandleWrite(PAGE_SIZE + PAYLOAD_SIZE, Chunk), PAGE_SIZE + PAYLOAD_SIZE);

        CHECK_EQ(NorFlash::Erases, ErasesAfterFirstPass + 1); // exactly one more erase
        CHECK(NorFlash::Holds(0, Clean, sizeof(Clean)));      // page 0 untouched
        uint8_t Changed[64];
        Page(Changed, PAGE_SIZE, 0xA0);
        CHECK(NorFlash::Holds(PAGE_SIZE, Changed, sizeof(Changed)));
    }

    // --- 11. A page holding an older image is replaced by erase + write ----------
    // The re-flash case: the page holds an old image and the tool erases it first.
    NorFlash::Reset();
    {
        uint8_t Old[64];
        for (uint32_t i = 0; i < 64; i++) Old[i] = (uint8_t)(0x11 + i);
        NorFlash::Fill(0x80, Old, sizeof(Old));
        Last = 0xFFFFFFFFu;

        CHECK_EQ(HandleErase(0x80), 0x80u);
        CHECK(NorFlash::AllErased(0x80, PAGE_SIZE));
        Pattern(Chunk, 0x80, 0x20);
        CHECK_EQ(HandleWrite(0x80, Chunk), 0x80u);
        Pattern(Chunk, 0x80 + PAYLOAD_SIZE, 0x20);
        CHECK_EQ(HandleWrite(0x80 + PAYLOAD_SIZE, Chunk), 0x80 + PAYLOAD_SIZE);

        uint8_t New[64];
        Page(New, 0x80, 0x20);
        CHECK(NorFlash::Holds(0x80, New, sizeof(New)));
    }

    // --- 12. A chunk past the code space is refused with its page, as an erase there is ---------
    // The last 512 B of the app region is the app's own storage (its file table). The write is
    // bounded at the code space, so a chunk in the tail is refused with the PAGE named and bit 0
    // set - the same answer an erase past the code space gives - and the tail is untouched whether
    // it holds the storage or is still blank. The blank case is the defect this bound fixes: a
    // MID-PAGE chunk into a blank storage page used to be programmed and acked as written, and only
    // a PAGE-START one looked refused, incidentally, because the storage's first word is not blank.
    NorFlash::Reset();
    {
        // The tail's first page holds the app's storage, like the device's.
        uint8_t Storage[64];
        for (uint32_t i = 0; i < sizeof(Storage); i++) Storage[i] = (uint8_t)(0xB0u + i);
        NorFlash::Fill(kCodeSize, Storage, sizeof(Storage));
        Last = kCodeSize - PAGE_SIZE; // the last chunk of the code space landed

        // A MID-PAGE chunk inside the storage's first page (0x3620): refused with the page, and
        // nothing is programmed - the ack is the PAGE (0x3600) with the failure flag.
        Pattern(Chunk, kCodeSize + PAYLOAD_SIZE, 0xC0);
        const uint32_t MidAck = HandleWrite(kCodeSize + PAYLOAD_SIZE, Chunk);
        CHECK(MidAck != kCodeSize + PAYLOAD_SIZE);         // not an ack of the chunk
        CHECK_EQ(MidAck, kCodeSize | 1u);                  // the PAGE, flagged
        CHECK_EQ(AckPage(MidAck), kCodeSize);
        CHECK(NorFlash::Holds(kCodeSize, Storage, sizeof(Storage)));   // the page is unchanged
        CHECK(!NorFlash::Holds(kCodeSize + PAYLOAD_SIZE, Chunk, PAYLOAD_SIZE));
        CHECK_EQ(Last, kCodeSize - PAGE_SIZE);             // progress did not move
        CHECK_EQ(NorFlash::Erases, 0);                     // and no flash was touched at all

        // A PAGE-START chunk at the storage's first page (0x3600): refused the same way, unchanged.
        Pattern(Chunk, kCodeSize, 0xD0);
        CHECK_EQ(HandleWrite(kCodeSize, Chunk), kCodeSize | 1u);
        CHECK(NorFlash::Holds(kCodeSize, Storage, sizeof(Storage)));

        // The refusal does not depend on the tail's content: a BLANK storage page is refused too.
        // This is the case that used to be programmed and acked as written.
        const uint32_t BlankPage = kCodeSize + PAGE_SIZE;
        Pattern(Chunk, BlankPage + PAYLOAD_SIZE, 0xE0);
        CHECK_EQ(HandleWrite(BlankPage + PAYLOAD_SIZE, Chunk), BlankPage | 1u);
        CHECK(NorFlash::AllErased(BlankPage, PAGE_SIZE));  // nothing landed in it
        Pattern(Chunk, BlankPage, 0xE0);
        CHECK_EQ(HandleWrite(BlankPage, Chunk), BlankPage | 1u);
        CHECK(NorFlash::AllErased(BlankPage, PAGE_SIZE));

        // The bound is exactly the code space: the page below it still takes its two chunks, and
        // the chunk that ends AT the code space's end is inside it.
        const uint32_t LastCodePage = kCodeSize - PAGE_SIZE;
        CHECK_EQ(HandleErase(LastCodePage), LastCodePage);
        Pattern(Chunk, LastCodePage, 0xF0);
        CHECK_EQ(HandleWrite(LastCodePage, Chunk), LastCodePage);
        Pattern(Chunk, LastCodePage + PAYLOAD_SIZE, 0xF0);
        CHECK_EQ(HandleWrite(LastCodePage + PAYLOAD_SIZE, Chunk), LastCodePage + PAYLOAD_SIZE);
    }

    // --- 13. The flush rule across sessions: an abandoned page stays blank ---------
    // A session that staged a page-start and stopped (reset, lost link) leaves the page erased: the
    // next session's page-start is accepted because the page is still blank, so a half-buffered page
    // can never park the recovery path. The staging buffer also does not leak across the boundary:
    // BootloaderEntry clears LastWritten, so a stale buffer cannot be programmed into a new page.
    NorFlash::Reset();
    {
        CHECK_EQ(HandleErase(0), 0u);
        Last = 0xFFFFFFFFu;
        Pattern(Chunk, 0, 0xA0);
        CHECK_EQ(HandleWrite(0, Chunk), 0u);   // staged
        CHECK(NorFlash::AllErased(0, PAGE_SIZE)); // and that is all it did

        // New session (the entry clears the marker), same page.
        Last = 0xFFFFFFFFu;
        Pattern(Chunk, 0, 0xB0);
        CHECK_EQ(HandleWrite(0, Chunk), 0u);      // accepted: the page is blank
        Pattern(Chunk, PAYLOAD_SIZE, 0xB0);
        CHECK_EQ(HandleWrite(PAYLOAD_SIZE, Chunk), PAYLOAD_SIZE);
        uint8_t Whole[64];
        Page(Whole, 0, 0xB0);
        CHECK(NorFlash::Holds(0, Whole, sizeof(Whole)));
    }

    std::printf("== bootloader write-path tests (v2: erase command + staged page + flush rule): "
                "%d checks, %d failures ==\n",
                checks, failures);
    return failures == 0 ? 0 : 1;
}
