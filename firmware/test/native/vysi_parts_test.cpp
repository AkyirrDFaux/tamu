// Host-side test for the per-part sizing of the LED display (t_982875fe): the number of parts
// (geometry + texture fields) a picture may have is the PICTURE's, not a firmware constant, and a
// block over the one ceiling is refused by name instead of being truncated.
//
// The real Blocks/Vysi1Render.h is compiled unmodified (the same four device-layer stubs as
// vysi_panel_test / vysi_render_cache_test / vysi_render_kind_test), and `malloc` is redirected to a
// counting allocator, so both "does this allocate?" and "what does the heap refusal do?" are
// observed rather than inferred.
//
// The scene is a 16x16 panel (256 pixels) and a picture of 21 parts: twenty single-cell Square
// geometries (op Add, one per distinct cell in a 5x4 block of the grid) and one white Fill texture
// that colours them. Each geometry part lights exactly one LED, so the picture's lit-cell count IS
// the number of parts that contributed - there is nowhere for a dropped part to hide.
//
// What is pinned here:
//   - the panel's per-part arrays are fitted to the block's own count at load (21 slots, 8083 B),
//     so a 21-part picture costs 256 * 29 + 21 * 7 + 256 * 2 and not a fixed 12-part width;
//   - all twenty-one parts render: 20 lit cells, each of the twenty at its own cell, and the grid
//     dump shows them;
//   - per added part costs 1 B per pixel + 7 B: 263 B at 256 px (arithmetic, quoted);
//   - a render pass allocates nothing (the fit is O(1) while the block does not move);
//   - a 65-part block is refused BY NAME (TooManyFields) and the previous frame stays lit, byte for
//     byte - never the first 12 parts drawn in silence;
//   - a heap refusal while GROWING is refused by name too (OutOfMemory), with the previous frame
//     and the previous slot count still live.
//
// The "before" half of the card's acceptance (what the old fixed 12-part cache did with the same
// picture: 12 mask rows and no texture, so a BLACK frame) is measured by compiling the probe
// .pio/probe/old_parts.cpp against `git show HEAD:firmware/src/Blocks/Vysi1*.h`: that probe uses
// only the API both headers have, so one source runs against both.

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

// The heap hook: every allocation the display makes is counted (the fit's are the ones this test
// watches), and `FailNext` makes the next one fail - what a loaded board looks like when the picture
// outgrows the free heap.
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

static const ValueInfo Enum1 = { (uint16_t)DataType::Enum, 1, 0 };
static const ValueInfo Num4 = { (uint16_t)DataType::Number, 4, 0 };
static const ValueInfo Col4 = { (uint16_t)DataType::Colour, 4, 0 };
static const ValueInfo Mat23 = { (uint16_t)DataType::Matrix, sizeof(Matrix<2, 3>), 0 };
static const ValueInfo Geo0 = { (uint16_t)DataType::Geometry, 0, 0 };
static const ValueInfo Tex0 = { (uint16_t)DataType::Texture, 0, 0 };
static const ValueInfo None0 = { (uint16_t)DataType::None, 0, 0 };

// One geometry part per grid cell it lights: a unit Square whose centre is moved onto screen cell
// (Col, Row). The display's base transform centres the origin at (Lw/2 - 0.5, Lh/2 - 0.5), so the
// part's Position translation is (7.5 - Col, 7.5 - Row) and the shape covers exactly that LED.
static void CellPart(DynamicBlockDescriptor &B, uint8_t Field, uint8_t Col, uint8_t Row)
{
    uint8_t Shape = (uint8_t)Geometries::Square;
    uint8_t Op = (uint8_t)GeometryOperation::Add;
    Number Size = Number(1);
    Matrix<2, 3> M;
    M(0, 0) = Number(1);
    M(0, 1) = Number(0);
    M(0, 2) = N(7.5 - Col);
    M(1, 0) = Number(0);
    M(1, 1) = Number(1);
    M(1, 2) = N(7.5 - Row);
    CHECK(B.SetEntry(Field, 0, nullptr, 0, Geo0));
    CHECK(B.SetEntry(Field, (uint8_t)GeometryKey::Shape, &Shape, 1, Enum1));
    CHECK(B.SetEntry(Field, (uint8_t)GeometryKey::Operation, &Op, 1, Enum1));
    CHECK(B.SetEntry(Field, (uint8_t)GeometryKey::Size, &Size, 4, Num4));
    CHECK(B.SetEntry(Field, (uint8_t)GeometryKey::Position, &M, sizeof(M), Mat23));
}

// The texture part that colours the geometry mask.
static void FillPart(DynamicBlockDescriptor &B, uint8_t Field, ColourClass Colour)
{
    uint8_t Type = (uint8_t)Textures2D::Fill;
    CHECK(B.SetEntry(Field, 0, nullptr, 0, Tex0));
    CHECK(B.SetEntry(Field, (uint8_t)TextureKey::Type, &Type, 1, Enum1));
    CHECK(B.SetEntry(Field, (uint8_t)TextureKey::Colour1, &Colour, 4, Col4));
}

// Drops a part completely: removing only the key-0 marker leaves its values behind, and the field
// would still be listed.
static void DropPart(DynamicBlockDescriptor &B, uint8_t Field)
{
    for (uint8_t K = 0; K <= (uint8_t)GeometryKey::NoiseSeed; K++)
        B.SetEntry(Field, K, nullptr, 0, None0);
}

// The 16x16 snake the rig is wired as (the same table vysi_panel_test.cpp uses).
static void Snake16(uint16_t *Cells)
{
    for (uint32_t Row = 0; Row < 16; Row++)
        for (uint32_t Col = 0; Col < 16; Col++)
        {
            const uint32_t Wire = (Row % 2 == 0) ? (Row * 16 + Col) : (Row * 16 + (15 - Col));
            Cells[Row * 16 + Col] = (uint16_t)Wire;
        }
}

// The LED a screen cell drives (the snake map: row 0 of the layout is the TOP row, screen y 15, and
// every odd layout row is wired right-to-left).
static uint16_t WireOf(uint8_t X, uint8_t Y)
{
    const uint8_t Row = (uint8_t)(15 - Y);
    return (uint16_t)(Row * 16 + (Row % 2 == 0 ? X : (15 - X)));
}

static uint32_t LitCells(const Vysi1Display &D, bool PrintGrid)
{
    uint32_t Lit = 0;
    if (PrintGrid)
        std::printf("    grid (top row first, '#' = lit):\n");
    for (int Y = 15; Y >= 0; Y--)
    {
        if (PrintGrid)
            std::printf("    ");
        for (int X = 0; X < 16; X++)
        {
            const bool On = D.Buffer[WireOf((uint8_t)X, (uint8_t)Y)].Red != 0;
            if (On)
                Lit++;
            if (PrintGrid)
                std::printf("%c", On ? '#' : '.');
        }
        if (PrintGrid)
            std::printf("\n");
    }
    return Lit;
}

static bool FrameEqual(const Vysi1Display &D, const ColourClass *Frame)
{
    for (uint16_t i = 0; i < D.LedCount; i++)
        if (D.Buffer[i].Red != Frame[i].Red || D.Buffer[i].Green != Frame[i].Green ||
            D.Buffer[i].Blue != Frame[i].Blue || D.Buffer[i].Alpha != Frame[i].Alpha)
            return false;
    return true;
}

int main()
{
    Vysi1Volatile Vol;
    Vysi1Persistent Per;
    Vysi1Display Panel(Vol, Per);

    CHECK(DynamicBlockRegistry.AddBlock());
    Per.RenderBlock = 0;
    DynamicBlockDescriptor &Block = *DynamicBlockRegistry.GetBlock(0);

    // ---- the picture: 20 single-cell geometries + 1 fill = 21 parts ------------------------------
    for (uint8_t i = 0; i < 20; i++)
        CellPart(Block, i, i % 5, i / 5);
    FillPart(Block, 20, ColourClass(255, 255, 255, 255));
    CHECK_EQ((unsigned)Block.ListFields(nullptr, 0), 21u);

    // ---- the panel, with the block already named: the map load itself is what fits the slots ------
    static uint16_t Cells[Vysi1Display::MaxLeds];
    Snake16(Cells);
    CHECK(Panel.InstallMap(Cells, 256, 255, 16, 16) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(Panel.LedCount, 256);
    CHECK_EQ(Panel.SlotCapacity, 21); // fitted from the block's own count, at load
    CHECK_EQ(Vysi1Display::PanelBytes(256, 256, 21), 8083); // 256 * 29 + 147 + 512
    std::printf("panel: 256 px, %u slot(s) fitted, block %u B\n", (unsigned)Panel.SlotCapacity,
                (unsigned)Vysi1Display::PanelBytes(256, 256, 21));

    // The price of a part is arithmetic: one byte per pixel (its mask row) + 7 B of state.
    CHECK_EQ(Vysi1Display::PanelBytes(256, 256, 21) - Vysi1Display::PanelBytes(256, 256, 20), 263);
    std::printf("per part at 256 px: %u B (256 mask bytes + 7 state bytes)\n",
                (unsigned)(Vysi1Display::PanelBytes(256, 256, 21) -
                           Vysi1Display::PanelBytes(256, 256, 20)));

    // ---- every one of the 21 parts contributes ---------------------------------------------------
    Vol.Brightness = 100;
    const uint32_t AllocsBeforeFrame = AllocCount;
    Panel.Render();
    CHECK(Panel.FieldFitResult == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(Panel.CachedFieldCount, 21); // 20 geometries + 1 texture, all of them
    CHECK_EQ(LitCells(Panel, true), 20u); // each geometry lit its own cell; the texture coloured them
    // 13th..20th parts (1-based) - the eight the old 12-part cache dropped - are each lit.
    for (uint8_t i = 12; i < 20; i++)
        CHECK(Panel.Buffer[WireOf(i % 5, i / 5)].Red != 0);
    // ... and nothing else is: the picture has exactly these twenty cells.
    for (uint8_t i = 0; i < 20; i++)
    {
        const uint16_t Wire = WireOf(i % 5, i / 5);
        uint32_t Count = 0;
        for (uint8_t j = 0; j < 20; j++)
            if (WireOf(j % 5, j / 5) == Wire)
                Count++;
        CHECK_EQ(Count, 1); // the twenty cells are distinct
    }
    std::printf("21-part picture: %u of 256 cells lit, %u part(s) cached, cell of part 13 = (%u,%u)\n",
                (unsigned)LitCells(Panel, false), (unsigned)Panel.CachedFieldCount,
                (unsigned)(12 % 5), (unsigned)(12 / 5));

    // ---- a render pass allocates nothing ---------------------------------------------------------
    const uint32_t AllocsAfterFrame = AllocCount;
    CHECK_EQ(AllocsAfterFrame, AllocsBeforeFrame); // the fit allocated nothing for this frame
    Panel.Render();
    Panel.Render();
    Panel.Render();
    CHECK_EQ(AllocCount, AllocsAfterFrame); // ... and nothing on the next three either
    std::printf("three more frames: %u allocation(s)\n", (unsigned)(AllocCount - AllocsAfterFrame));

    ColourClass TwentyOne[256];
    for (uint16_t i = 0; i < 256; i++)
        TwentyOne[i] = Panel.Buffer[i];

    // ---- a 65-part block is refused BY NAME, leaving the previous picture lit ---------------------
    for (uint8_t i = 21; i < 65; i++)
        CellPart(Block, i, (uint8_t)((i - 21) % 16), (uint8_t)(14 - (i - 21) % 16));
    CHECK_EQ((unsigned)Block.ListFields(nullptr, 0), 65u);
    Panel.Render();
    CHECK(Panel.FieldFitResult == Vysi1LayoutFile::Result::TooManyFields);
    CHECK_EQ(Panel.SlotCapacity, 21);        // nothing was fitted, nothing was freed
    CHECK_EQ(LitCells(Panel, false), 20u);   // the previous picture is still the picture
    CHECK(FrameEqual(Panel, TwentyOne));     // ... byte for byte
    std::printf("65 parts (> %u): %s - frame unchanged, %u slot(s)\n",
                (unsigned)Vysi1Display::MaxFields,
                Vysi1LayoutFile::ResultName(Panel.FieldFitResult), (unsigned)Panel.SlotCapacity);

    // ---- a heap refusal while GROWING is refused by name too -------------------------------------
    // Down to 30 parts first (9 more than the fitted 21, well inside the ceiling): the growth needs
    // nine more mask rows, and the allocation is made to fail.
    for (uint8_t i = 30; i < 65; i++)
        DropPart(Block, i);
    CHECK_EQ((unsigned)Block.ListFields(nullptr, 0), 30u);
    FailNext = true;
    Panel.Render();
    CHECK(Panel.FieldFitResult == Vysi1LayoutFile::Result::OutOfMemory);
    CHECK_EQ(Panel.SlotCapacity, 21);
    CHECK(FrameEqual(Panel, TwentyOne));
    std::printf("grow to 30 parts with no heap: %s - frame unchanged, %u slot(s)\n",
                Vysi1LayoutFile::ResultName(Panel.FieldFitResult), (unsigned)Panel.SlotCapacity);

    // With the heap back, the same frame fits the 30 parts and draws the nine new cells.
    Panel.Render();
    CHECK(Panel.FieldFitResult == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(Panel.SlotCapacity, 30);
    std::printf("grow to 30 parts with the heap: %s, %u slot(s)\n",
                Vysi1LayoutFile::ResultName(Panel.FieldFitResult), (unsigned)Panel.SlotCapacity);

    // ---- back to 21 parts: the picture returns, and a SHRINK reuses the rows it already has ------
    for (uint8_t i = 21; i < 30; i++)
        DropPart(Block, i);
    CHECK_EQ((unsigned)Block.ListFields(nullptr, 0), 21u);
    const uint32_t AllocsBeforeShrink = AllocCount;
    Panel.Render();
    CHECK(Panel.FieldFitResult == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(Panel.SlotCapacity, 30);    // a smaller picture keeps the larger arrays
    CHECK_EQ(AllocCount, AllocsBeforeShrink); // and allocates nothing to do it
    CHECK_EQ(Panel.CachedFieldCount, 21);
    CHECK(FrameEqual(Panel, TwentyOne)); // exactly the 21-part frame again
    std::printf("shrink to 21 parts: %u slot(s) kept, %u allocation(s), frame reproduced\n",
                (unsigned)Panel.SlotCapacity, (unsigned)(AllocCount - AllocsBeforeShrink));

    Block.Release();
    std::printf("%s: %d checks, %d failure(s)\n", failures ? "FAILED" : "ok", checks, failures);
    return failures ? 1 : 0;
}
