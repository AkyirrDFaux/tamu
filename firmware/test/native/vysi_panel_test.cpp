// Host-side test for the panel's per-layout heap sizing (t_e7962e46) and its per-block part fit
// (t_982875fe): the display's arrays are one heap block sized by the LAYOUT (pixels, cells) and by
// the RENDER BLOCK (parts), so a panel costs what it is, not what the biggest panel or the busiest
// picture could be - and the firmware's only limits are ONE pixel ceiling and ONE part ceiling.
//
// The real Blocks/Vysi1Render.h is compiled unmodified (the same four device-layer stubs as
// vysi_render_kind_test.cpp / vysi_render_cache_test.cpp), and `malloc` is redirected to a test
// allocator so the "no heap" path is exercised as well as the normal one.
//
// What is pinned here:
//   - a panel with no map owns no arrays at all, and Render() on it touches nothing;
//   - a 16x16 snake panel (515-byte file, 256 pixels) installs for its pixel/cell price, and the
//     screen coordinates of the snake's mirrored row are right (a mirrored half looks plausible
//     otherwise);
//   - the per-part rows arrive with the render block: before a block is named the panel carries no
//     slots, after the first Render it carries exactly the block's two parts;
//   - Render() fills exactly the installed pixels with the block-sized arrays;
//   - the 4096-pixel ceiling installs and one index over it is refused with the previous count and
//     map still live;
//   - two panels are independent: a 256-pixel panel on Display1 does not enlarge Display2;
//   - a heap refusal leaves the previous layout live (no half-built panel);
//   - the block is ONE allocation whose last part array stays inside it;
//   - the frame-time model the ceiling is quoted in (30 us per pixel, blocking) is linear.
//
// This proves the ALLOCATION and the count arithmetic on the host. The file -> panel path on the
// board (Storage read, boot log line "layout 1 'LAY_16': ok, 256 px, 21 part(s), 8083 B") is not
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
extern "C" void *TestAlloc(size_t Size)
{
    if (FailNext)
    {
        FailNext = false;
        return nullptr;
    }
    return std::malloc(Size);
}
#define malloc TestAlloc
#include "Blocks/Vysi1Display.h"
#undef malloc

#include "check.h"

static const ValueInfo Enum1 = { (uint16_t)DataType::Enum, 1, 0 };
static const ValueInfo Col4 = { (uint16_t)DataType::Colour, 4, 0 };
static const ValueInfo Geo0 = { (uint16_t)DataType::Geometry, 0, 0 };
static const ValueInfo Tex0 = { (uint16_t)DataType::Texture, 0, 0 };

// A scene of two fields on `Block`: field 0 = Fill geometry, field 1 = Fill texture in `Colour`.
static void Scene(DynamicBlockDescriptor &B, ColourClass Colour)
{
    uint8_t Shape = (uint8_t)Geometries::Fill;
    uint8_t Type = (uint8_t)Textures2D::Fill;
    CHECK(B.SetEntry(0, 0, nullptr, 0, Geo0));
    CHECK(B.SetEntry(0, (uint8_t)GeometryKey::Shape, &Shape, 1, Enum1));
    CHECK(B.SetEntry(1, 0, nullptr, 0, Tex0));
    CHECK(B.SetEntry(1, (uint8_t)TextureKey::Type, &Type, 1, Enum1));
    CHECK(B.SetEntry(1, (uint8_t)TextureKey::Colour1, &Colour, 4, Col4));
}

// The 16x16 snake the Christmas rig is wired as: row 0 left-to-right, row 1 right-to-left, and so on
// (the same table vysi1_layout_test.cpp decodes out of the 515-byte file).
static void Snake16(uint16_t *Cells)
{
    for (uint32_t Row = 0; Row < 16; Row++)
        for (uint32_t Col = 0; Col < 16; Col++)
        {
            const uint32_t Wire = (Row % 2 == 0) ? (Row * 16 + Col) : (Row * 16 + (15 - Col));
            Cells[Row * 16 + Col] = (uint16_t)Wire;
        }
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
    CHECK(PanelA.Mask == nullptr);
    CHECK(PanelA.GeoMask == nullptr);
    CHECK_EQ(PanelA.SlotCapacity, 0);
    CHECK_EQ(Vysi1Display::PanelBytes(0, 0, 0), 0);
    PanelA.Render(); // must not touch a null buffer
    CHECK_EQ(PanelA.LedCount, 0);
    std::printf("no map: %u px, %u slot(s), buffer %s\n", (unsigned)PanelA.LedCount,
                (unsigned)PanelA.SlotCapacity, PanelA.Buffer ? "allocated" : "none");

    // ---- B: the 16x16 snake panel ---------------------------------------------------------------
    static uint16_t Cells[Vysi1Display::MaxLeds];
    Snake16(Cells);
    CHECK(PanelA.InstallMap(Cells, 256, 102, 16, 16) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(PanelA.LedCount, 256);
    CHECK_EQ(PanelA.LayoutCells, 256);
    CHECK_EQ(PanelA.Lw, 16);
    CHECK_EQ(PanelA.Lh, 16);
    CHECK_EQ(PanelA.BrightnessLimit, 102); // the file's 40 % cap travels with the map
    CHECK(PanelA.Buffer != nullptr && PanelA.GeoMask != nullptr);
    // No render block is named yet (PerA.RenderBlock is -1), so the picture declares no parts and
    // the panel carries no mask rows: the block is pixels + cells only.
    CHECK_EQ(PanelA.SlotCapacity, 0);
    CHECK_EQ(Vysi1Display::PanelBytes(PanelA.LedCount, PanelA.LayoutCells, 0), 2560); // 256 * 8 + 512
                                                                                       
    // Row 0 is left-to-right: LED 0 sits at the left of the TOP row (screen y = 15), LED 15 at the
    // right. Row 1 is mirrored: wire 16 is the LAST cell of row 1 (screen x 15, y 14), wire 31 is its
    // first.
    CHECK_EQ(PanelA.LedX[0], 0);
    CHECK_EQ(PanelA.LedY[0], 15);
    CHECK_EQ(PanelA.LedX[15], 15);
    CHECK_EQ(PanelA.LedY[15], 15);
    CHECK_EQ(PanelA.LedX[16], 15);
    CHECK_EQ(PanelA.LedY[16], 14);
    CHECK_EQ(PanelA.LedX[31], 0);
    CHECK_EQ(PanelA.LedY[31], 14);
    CHECK_EQ(PanelA.LedX[255], 0); // row 15 is mirrored too: wire 255 is the FIRST cell of the bottom row
    CHECK_EQ(PanelA.LedY[255], 0);
    CHECK_EQ(PanelA.LedX[240], 15);
    CHECK_EQ(PanelA.LedY[240], 0);
    bool AllPresent = true;
    for (uint32_t i = 0; i < 256; i++)
        AllPresent = AllPresent && PanelA.LedPresent[i];
    CHECK(AllPresent);
    std::printf("16x16 snake: %u px, %u cells, %u slot(s), block %u B, LED16 at (%u,%u)\n",
                (unsigned)PanelA.LedCount, (unsigned)PanelA.LayoutCells, (unsigned)PanelA.SlotCapacity,
                (unsigned)Vysi1Display::PanelBytes(PanelA.LedCount, PanelA.LayoutCells,
                                                   PanelA.SlotCapacity),
                (unsigned)PanelA.LedX[16], (unsigned)PanelA.LedY[16]);

    // ---- C: Render() fits the parts and fills exactly the installed pixels ----------------------
    CHECK(DynamicBlockRegistry.AddBlock());
    PerA.RenderBlock = 0;
    DynamicBlockDescriptor &Block = *DynamicBlockRegistry.GetBlock(0);
    Scene(Block, ColourClass(255, 255, 255, 255)); // 2 parts: one geometry, one texture
    VolA.Brightness = 100;
    PanelA.Render();
    // The block's own two parts are what the panel now carries - the fit followed the picture.
    CHECK_EQ(PanelA.SlotCapacity, 2);
    CHECK_EQ(PanelA.CachedFieldCount, 2);
    CHECK_EQ(Vysi1Display::PanelBytes(256, 256, 2), 3086); // 256 * 10 + 14 + 512
    // The panel's block is still ONE allocation: its last part array ends inside it.
    const uintptr_t LastByte = (uintptr_t)(PanelA.CachedFieldOp + PanelA.SlotCapacity - 1);
    CHECK(LastByte >= (uintptr_t)PanelA.Buffer);
    CHECK(LastByte - (uintptr_t)PanelA.Buffer < Vysi1Display::PanelBytes(256, 256, 2));
    // ... and its last geometry-mask byte does too (the row stride is the pixel count).
    CHECK((uintptr_t)(PanelA.GeoMaskRow(PanelA.SlotCapacity - 1) + 255) <
          (uintptr_t)(PanelA.CachedFields));
    bool Lit = true;
    for (uint32_t i = 0; i < 256; i++)
        Lit = Lit && PanelA.Buffer[i].Red != 0 && PanelA.Buffer[i].Green != 0;
    CHECK(Lit);
    // The last pixel of a 256-pixel panel is in the buffer - and it is the layout's own 40 % cap
    // (brightness limit 102) that scales a full-brightness white to 101, not a 256-pixel shortening.
    CHECK_EQ(PanelA.Buffer[255].Red, 101);
    CHECK_EQ(PanelA.Buffer[0].Red, 101);
    std::printf("render: 256 px lit, 2 slots fitted, block %u B, LED255 = (%u,%u,%u)\n",
                (unsigned)Vysi1Display::PanelBytes(256, 256, 2),
                (unsigned)PanelA.Buffer[255].Red, (unsigned)PanelA.Buffer[255].Green,
                (unsigned)PanelA.Buffer[255].Blue);

    // ---- D: two panels are independent ----------------------------------------------------------
    uint16_t Small[110];
    for (uint32_t i = 0; i < 110; i++)
        Small[i] = (uint16_t)(i < 87 ? i : Vysi1LayoutFile::Unused);
    CHECK(PanelB.InstallMap(Small, 110, 178, 11, 10) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(PanelB.LedCount, 87);
    CHECK_EQ(PanelB.SlotCapacity, 0); // Display2 names no render block: no parts, no rows
    CHECK_EQ(PanelA.LedCount, 256);   // sizing Display2 changed nothing on Display1
    CHECK(PanelA.Buffer != PanelB.Buffer);
    CHECK_EQ(Vysi1Display::PanelBytes(PanelB.LedCount, PanelB.LayoutCells, 0), 916); // 87 * 8 + 220
    std::printf("independent panels: A 256 px / 2 slots, B 87 px / 0 slots\n");

    // ---- E: the ceiling -------------------------------------------------------------------------
    static uint16_t Big[Vysi1Display::MaxLeds];
    for (uint32_t i = 0; i < Vysi1Display::MaxLeds; i++)
        Big[i] = (uint16_t)i;
    CHECK(PanelA.InstallMap(Big, 4096, 178, 64, 64) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(PanelA.LedCount, 4096);
    CHECK_EQ(PanelA.LayoutCells, 4096);
    CHECK_EQ(PanelA.SlotCapacity, 2); // the same two parts travel with the new map
    // At the old 12-part width the ceiling panel costs what it did before this change - the old
    // 90 112 B (4096 * 20 + 4096 * 2) plus the 84 B of per-part state that used to be static
    // members - while the panel here carries this block's 2 parts and is much cheaper.
    CHECK_EQ(Vysi1Display::PanelBytes(4096, 4096, 12), 90196); // 90112 + 12 * 7
    CHECK_EQ(Vysi1Display::PanelBytes(4096, 4096, 2), 49166);  // 4096 * 10 + 14 + 8192
    std::printf("ceiling: %u px, %u part(s), block %u B (12 parts would be %u B)\n",
                (unsigned)PanelA.LedCount, (unsigned)PanelA.SlotCapacity,
                (unsigned)Vysi1Display::PanelBytes(4096, 4096, 2),
                (unsigned)Vysi1Display::PanelBytes(4096, 4096, 12));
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

    Block.Release();
    std::printf("%s: %d checks, %d failure(s)\n", failures ? "FAILED" : "ok", checks, failures);
    return failures ? 1 : 0;
}
