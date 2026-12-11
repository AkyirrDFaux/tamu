// Host-side test for a panel's heap sizing (t_e7962e46): the display's arrays are ONE heap block
// sized by the LAYOUT - its pixels, its cells and the canvas those cells need - so a panel costs
// what it is and not what the largest panel could be, and the firmware's only limit is ONE pixel
// ceiling.
//
// The real Blocks/Vysi1Draw.h is compiled unmodified (the same device-layer stubs as
// vysi_display_test.cpp), and `malloc` is redirected to a test allocator so the "no heap" path is
// exercised as well as the normal one.
//
// What is pinned here:
//   - a panel with no map owns no arrays at all, and Render() on it touches nothing;
//   - a 16x16 snake panel installs for its pixel/cell/canvas price, and the cell table IS the map
//     (cell i drives the LED it carries) - nothing else stores the wiring;
//   - a frame allocates nothing, and an empty display still writes its black frame;
//   - the 4096-pixel ceiling installs and one index over it is refused with the previous count and
//     map still live;
//   - two panels are independent: a 256-pixel panel on Display1 does not enlarge Display2;
//   - a heap refusal leaves the previous layout live (no half-built panel);
//   - the block is ONE allocation whose canvas ends inside it;
//   - the frame-time model the ceiling is quoted in (30 us per pixel, blocking) is linear.
//
// This proves the ALLOCATION and the count arithmetic on the host. The file -> panel path on the
// board (Storage read, boot log line "layout 1 'LAY_16': ok, 256 px, 256 cell(s), 2816 B") is not
// exercised here: it needs storage and a device.

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "Core/Types/Enums.h"
#include "Core/Types/Number.h"
#include "Core/Types/Vector.h"

// The device-layer symbols the block headers reference. None of them is reached from the render path.
#include "Blocks/DeviceInfo.h"
#include "Core/Functions/Packet.h"
DeviceStatusStruct DeviceStatus;
void DispatchPacket(const PacketFrame &) {}
// The reply builder (Core/Functions/MemoryBackup.h SendResponse) records a guarded request's
// outcome for the bus repeat guard and asks the device's monotonic clock for it. Nothing here
// sends a reply, so a fixed clock is enough to link.
uint32_t TimeFromBoot() { return 0; }
void DeviceLog(const char *, const char *, ...) {}
PacketFrame TxFrame;

// The heap hook: `FailNext` makes the display's next block allocation fail, which is what a loaded
// board looks like when a layout asks for more RAM than is free. The macro must be in place only
// while the block headers are included (every other allocation in the test is the host's).
static bool FailNext = false;
static uint32_t AllocCount = 0;
extern "C" void *TestAlloc(size_t Size)
{
    if (FailNext)
    {
        FailNext = false;
        return nullptr;
    }
    AllocCount++;
    return std::malloc(Size);
}
#define malloc TestAlloc
#include "Blocks/Vysi1Display.h"
#undef malloc

#include "check.h"

// The 16x16 snake the Christmas rig is wired as: row 0 left-to-right, row 1 right-to-left, and so on
// (the same table vysi1_layout_test.cpp decodes out of the 515-byte file).
static uint16_t WireOf(uint32_t Col, uint32_t Row)
{
    return (uint16_t)(Row * 16 + ((Row % 2 == 0) ? Col : (15 - Col)));
}

static void Snake16(uint16_t *Cells)
{
    for (uint32_t Row = 0; Row < 16; Row++)
        for (uint32_t Col = 0; Col < 16; Col++)
            Cells[Row * 16 + Col] = WireOf(Col, Row);
}

int main()
{
    Vysi1Volatile VolA, VolB;
    Vysi1Persistent PerA, PerB;
    Vysi1Display PanelA(VolA, PerA);
    Vysi1Display PanelB(VolB, PerB);

    // ---- A: no map, no arrays ------------------------------------------------------------------
    CHECK_EQ(PanelA.LedCount, 0);
    CHECK(PanelA.Buffer == nullptr);
    CHECK(PanelA.Layout == nullptr);
    CHECK(PanelA.Canvas == nullptr);
    CHECK_EQ(Vysi1Display::PanelBytes(0, 0), 0);
    CHECK(PanelA.Render() == Vysi1Show::Nothing); // must not touch a null buffer
    CHECK_EQ(PanelA.LedCount, 0);
    std::printf("no map: %u px, %u cell(s), buffer %s\n", (unsigned)PanelA.LedCount,
                (unsigned)PanelA.LayoutCells, PanelA.Buffer ? "allocated" : "none");

    // ---- B: the 16x16 snake panel ---------------------------------------------------------------
    static uint16_t Cells[Vysi1Display::MaxLeds];
    Snake16(Cells);
    CHECK(PanelA.InstallMap(Cells, 256, 102, 16, 16) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(PanelA.LedCount, 256);
    CHECK_EQ(PanelA.LayoutCells, 256);
    CHECK_EQ(PanelA.Lw, 16);
    CHECK_EQ(PanelA.Lh, 16);
    CHECK_EQ(PanelA.BrightnessLimit, 102); // the file's 40 % cap travels with the map
    CHECK(PanelA.Buffer != nullptr && PanelA.Canvas != nullptr);
    CHECK_EQ(Vysi1Display::PanelBytes(256, 256), 2816); // 256 * 4 + 256 * 2 + 256 * 5
    // The cell table is the map: cell (x, y) drives the LED the wiring gives it, and nothing else
    // stores the wiring.
    uint32_t Mapped = 0;
    for (uint32_t i = 0; i < 256; i++)
        if (PanelA.Layout[i] == WireOf(i % 16, i / 16))
            Mapped++;
    CHECK_EQ(Mapped, 256u);
    std::printf("16x16 snake: %u px, %u cells, block %u B, cell 0 -> LED %u, cell 16 -> LED %u\n",
                (unsigned)PanelA.LedCount, (unsigned)PanelA.LayoutCells,
                (unsigned)Vysi1Display::PanelBytes(PanelA.LedCount, PanelA.LayoutCells),
                (unsigned)PanelA.Layout[0], (unsigned)PanelA.Layout[16]);

    // ---- C: a frame allocates nothing, and an empty display writes its black frame ---------------
    PerA.RenderBuffer = -1;
    const uint32_t AllocsBeforeFrame = AllocCount;
    CHECK(PanelA.Render() == Vysi1Show::Nothing); // -1: nothing drawn, not an error
    bool Dark = true;
    for (uint32_t i = 0; i < PanelA.LedCount; i++)
        Dark = Dark && PanelA.Buffer[i].Red == 0 && PanelA.Buffer[i].Green == 0 &&
                      PanelA.Buffer[i].Blue == 0 && PanelA.Buffer[i].Alpha == 0;
    CHECK(Dark);
    PanelA.Render();
    CHECK_EQ(AllocCount, AllocsBeforeFrame); // nothing allocated for a frame
    std::printf("frames: 0 allocation(s), empty display -> %u px of black\n", (unsigned)PanelA.LedCount);

    // ---- D: two panels are independent ----------------------------------------------------------
    uint16_t Small[110];
    for (uint32_t i = 0; i < 110; i++)
        Small[i] = (uint16_t)(i < 87 ? i : Vysi1LayoutFile::Unused);
    CHECK(PanelB.InstallMap(Small, 110, 178, 11, 10) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(PanelB.LedCount, 87);
    CHECK_EQ(PanelB.LayoutCells, 110);
    CHECK_EQ(PanelA.LedCount, 256); // sizing Display2 changed nothing on Display1
    CHECK(PanelA.Buffer != PanelB.Buffer);
    CHECK_EQ(Vysi1Display::PanelBytes(PanelB.LedCount, PanelB.LayoutCells), 1118); // 87 * 4 + 110 * 7
    std::printf("independent panels: A %u px / %u cells, B %u px / %u cells\n",
                (unsigned)PanelA.LedCount, (unsigned)PanelA.LayoutCells,
                (unsigned)PanelB.LedCount, (unsigned)PanelB.LayoutCells);

    // ---- E: the ceiling -------------------------------------------------------------------------
    static uint16_t Big[Vysi1Display::MaxLeds];
    for (uint32_t i = 0; i < Vysi1Display::MaxLeds; i++)
        Big[i] = (uint16_t)i;
    CHECK(PanelA.InstallMap(Big, 4096, 178, 64, 64) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(PanelA.LedCount, 4096);
    CHECK_EQ(PanelA.LayoutCells, 4096);
    CHECK_EQ(Vysi1Display::PanelBytes(4096, 4096), 45056); // 4096 * 11
    // The block is ONE allocation, and its last canvas byte is inside it.
    const uintptr_t LastCanvasByte = (uintptr_t)(PanelA.Canvas + PanelA.LayoutCells * 5 - 1);
    CHECK(LastCanvasByte >= (uintptr_t)PanelA.Buffer);
    CHECK(LastCanvasByte - (uintptr_t)PanelA.Buffer < Vysi1Display::PanelBytes(4096, 4096));
    std::printf("ceiling: %u px, %u cell(s), block %u B\n", (unsigned)PanelA.LedCount,
                (unsigned)PanelA.LayoutCells,
                (unsigned)Vysi1Display::PanelBytes(4096, 4096));

    const ColourClass *KeptBuffer = PanelA.Buffer;
    const uint16_t KeptCount = PanelA.LedCount;
    // One index OVER the ceiling: refused, and the 4096-pixel panel stays live.
    Big[0] = Vysi1Display::MaxLeds; // 4096 - at the ceiling, not under it
    CHECK(PanelA.InstallMap(Big, 4096, 178, 64, 64) == Vysi1LayoutFile::Result::IndexBeyondCapacity);
    CHECK_EQ(PanelA.LedCount, KeptCount);
    CHECK(PanelA.Buffer == KeptBuffer); // the previous block was not touched or freed
    Big[0] = 0xFFFF - 1; // and an absurd index is not wrapped
    CHECK(PanelA.InstallMap(Big, 4096, 178, 64, 64) == Vysi1LayoutFile::Result::IndexBeyondCapacity);
    CHECK_EQ(PanelA.LedCount, KeptCount);
    std::printf("over ceiling: refused, count still %u\n", (unsigned)PanelA.LedCount);

    // ---- F: a heap refusal leaves the previous layout live --------------------------------------
    // Back to the 87-pixel map first, so the refusal is measured against a small panel. (Big[0] is
    // still the absurd index from the over-ceiling pass: restore it, or the ceiling - not the heap -
    // is what refuses.)
    Big[0] = 0;
    CHECK(PanelA.InstallMap(Small, 110, 178, 11, 10) == Vysi1LayoutFile::Result::Ok);
    const ColourClass *SmallBuffer = PanelA.Buffer;
    FailNext = true;
    CHECK(PanelA.InstallMap(Big, 256, 102, 16, 16) == Vysi1LayoutFile::Result::OutOfMemory); // cannot be had
    CHECK_EQ(PanelA.LedCount, 87);
    CHECK(PanelA.Buffer == SmallBuffer);
    CHECK_EQ(PanelA.LayoutCells, 110);
    std::printf("heap refusal: refused, count still %u\n", (unsigned)PanelA.LedCount);

    // ---- G: the frame-time model the ceiling is quoted in ---------------------------------------
    // 24 bits per pixel at ~1.25 us per bit (800 kHz WS2812, and Devices/Tamu_v2.0A/LED.h's bit slot
    // is NOP36+NOP108+NOP64 = 208 NOP cycles + two GPIO stores at 160 MHz, i.e. ~1.3 us): the tuned
    // figure quoted everywhere is 30 us per pixel, blocking, and both strips share the timeline.
    const uint32_t PixelUs = 30;
    const uint32_t TickMs = 2; // the main loop's Sleep(2)
    const uint32_t Sizes[] = {87, 256, 1024, 2048, 4096};
    uint32_t PreviousUs = 0;
    for (uint32_t i = 0; i < sizeof(Sizes) / sizeof(Sizes[0]); i++)
    {
        const uint32_t Us = Sizes[i] * PixelUs;
        const uint32_t PassUs = Us + TickMs * 1000;
        std::printf("send %4u px: %6u us (%u.%02u ms), pass %6u us -> %3u fps, x%.1f the tick\n", (unsigned)Sizes[i],
                    (unsigned)Us, (unsigned)(Us / 1000), (unsigned)((Us % 1000) / 10), (unsigned)PassUs,
                    (unsigned)(1000000u / PassUs), (float)Us / (float)(TickMs * 1000));
        if (PreviousUs)
            CHECK(Us / PreviousUs == Sizes[i] / Sizes[i - 1]); // linear in the pixel count
        PreviousUs = Us;
    }
    CHECK_EQ(256 * PixelUs, 7680);  // the 16x16 panel: 7.68 ms per frame
    CHECK_EQ(4096 * PixelUs, 122880); // the ceiling: 122.88 ms per frame, ~8 fps

    std::printf("%s: %d checks, %d failure(s)\n", failures ? "FAILED" : "ok", checks, failures);
    return failures ? 1 : 0;
}
