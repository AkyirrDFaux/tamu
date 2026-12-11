#pragma once

// Block structs, the display class and the layout/boot/field-write hooks.
//
// Part of the LED display block; included by
// Blocks/Vysi1Display.h in dependency order.
//
// The block draws a RENDER BUFFER and nothing else (Docs/Modules and Blocks/LED Display.md,
// "Rendering"): field 2 is the index of one of the render service's buffers, the display executes
// that buffer into an RGBA canvas the size of the layout, and scans the canvas out through the
// layout's LED table. There is no parameter path - no shapes, textures or effects dictionaries in
// a block: what a picture is, a render buffer's instructions say (Docs/Services/Render.md), and the
// render service is how they are written (owner, 2026-12-11).

#include "Blocks/Vysi1LayoutFile.h" // layout-file decode (shared with the host tests)
#include "Core/Functions/Memory.h"
#include "Core/Services/Render.h" // RenderSvc.Store: the buffers field 2 can name
#include "Core/Types/Colour.h"
#include "Core/Types/Matrix.h"
#include "Core/Types/Vector.h"
#include "Render/RenderRun.h" // the decode + execute pipeline, and the transform it begins at

#include <cstddef> // offsetof
#include <cstdlib> // malloc/free: the panel arrays are one heap block per layout load

// The compiled-in layout: 11x10 cells, 1-based LED indexes (0 = a cell with no LED). DATA ONLY -
// its one reader is PreloadVysiLayout(), which writes it into STORAGE as the file LAY_1 (Valu); it
// is never installed on a panel (owner rule, 2026-11-03). constexpr so the capacity check below can
// read it at compile time.
constexpr uint8_t LayoutVysiv1_0[10 * 11]{
    0, 0, 0, 28, 29, 48, 49, 68, 0, 0, 0,
    0, 0, 11, 27, 30, 47, 50, 67, 69, 0, 0,
    0, 10, 12, 26, 31, 46, 51, 66, 70, 82, 0,
    1, 9, 13, 25, 32, 45, 52, 65, 71, 81, 83,
    2, 8, 14, 24, 33, 44, 53, 64, 72, 80, 84,
    3, 7, 15, 23, 34, 43, 54, 63, 73, 79, 85,
    4, 6, 16, 22, 35, 42, 55, 62, 74, 78, 86,
    0, 5, 17, 21, 36, 41, 56, 61, 75, 77, 0,
    0, 0, 18, 20, 37, 40, 57, 60, 76, 0, 0,
    0, 0, 0, 19, 38, 39, 58, 59, 0, 0, 0};

// Preloads the Vysi v1.0 LED layout into STORAGE as the file "LAY_1" on first boot. This writes a
// FILE - it never installs a map on a panel: the panel's map is the file its Layout File Name
// register names, read back through LoadLayoutFromStorage() like any other layout file. Only
// created when absent, so a user's customized layout is never overwritten. File format per
// Docs/Modules and Blocks/LED Display.md: u8 brightness limit (0-255 as a percentage), u8 width, u8
// height, then w*h u16 LE 0-based LED indices (0xFFFF = unused).
inline void PreloadVysiLayout()
{
    char Lay1[8];
    PackName("LAY_1", Lay1);
    if (Storage.FileExists(Lay1) != 0xFFFFFFFF)
        return; // already present (preloaded earlier)

    uint8_t Buf[3 + 11 * 10 * 2];
    Buf[0] = 178; // brightness limit: 0-255 as a percentage -> 70%
    Buf[1] = 11;  // width
    Buf[2] = 10;  // height
    // The 3-byte header puts every u16 at an odd offset, so write them through memcpy.
    for (uint32_t i = 0; i < 11 * 10; i++)
        StoreUnaligned(Buf + 3 + i * 2,
                       (uint16_t)((LayoutVysiv1_0[i] == 0) ? 0xFFFF : (LayoutVysiv1_0[i] - 1)));

    if (!Storage.CreateFile(Lay1, sizeof(Buf)))
        return;
    if (!Storage.WriteToFile(Lay1, 0, sizeof(Buf), (const char *)Buf))
    {
        // A half-written LAY_1 must not survive: the FileExists guard above would then skip it
        // on every later boot and the display would run on a corrupt layout forever. Delete it
        // so the next boot retries the preload.
        Storage.DeleteFile(Lay1);
        return;
    }
}

// Identity 2x3 affine ([1 0 0; 0 1 0]), the default Offset transform.
static inline Matrix<2, 3> IdentityAffine23()
{
    Matrix<2, 3> Mat;
    Mat(0, 0) = Number(1);
    Mat(0, 1) = Number(0);
    Mat(0, 2) = Number(0);
    Mat(1, 0) = Number(0);
    Mat(1, 1) = Number(1);
    Mat(1, 2) = Number(0);
    return Mat;
}

struct Vysi1Volatile
{
    Number Brightness = 30; //% (offset 0)
    Number RefreshRate;     // Out: the rate of the frames the display actually writes, averaged
};

struct Vysi1Persistent
{
    // 2x3 transformation at offset 0. A matrix is exactly its cells - 6 Numbers, 24 B - and its
    // shape is in the field's type (ValueTypeCode::Matrix(2, 3)); there is no height/width prefix
    // on the wire or in this struct any more (owner, 2026-12-06). It is the transform every
    // execution of the display's buffer begins at, which ResetTransform returns to: rotating the
    // display is a write of this field, and rotating a shape inside the picture is a Transform in
    // the buffer. The fields behind it therefore sit 4 bytes lower than they used to.
    Matrix<2, 3> Offset = IdentityAffine23();
    int32_t RenderBuffer = -1; // the render buffer this display draws; -1 draws nothing, offset 24
    // Layout File Name: plain 8-char storage file name, space padded. It starts BLANK: the
    // firmware names no layout, so a board nobody has given a layout file to has none (no map -
    // the panel stays dark). The map is only ever the file this field names, loaded at boot and on
    // a write of this field (a write is rejected if the file cannot be loaded).
    char LayoutFile[8] = {' ', ' ', ' ', ' ', ' ', ' ', ' ', ' '}; // offset 28
};

// The dynamic field offsets in Vysi1_Entries must track the struct layout: the 2x3 Offset Matrix
// occupies 24 B (6 Numbers, no prefix), so RenderBuffer is at 24 and LayoutFile at 28. These
// asserts fail the build if either drifts.
static_assert(sizeof(Matrix<2, 3>) == 24, "a 2x3 matrix is its 6 cells - no wire prefix");
static_assert(offsetof(Vysi1Persistent, RenderBuffer) == 24, "RenderBuffer must be at offset 24");
static_assert(offsetof(Vysi1Persistent, LayoutFile) == 28, "LayoutFile must be at offset 28");

const BlockEntry Vysi1_Entries[] = {
    { MakeFieldKey(0, 0), 0,  {(uint16_t)DataType::Number, sizeof(Number), 0} },                   // Brightness
    { MakeFieldKey(1, 0), 0,  {Matrix<2, 3>::TypeCode(), sizeof(Matrix<2, 3>), ValuePersistent} },  // Offset (2x3)
    { MakeFieldKey(2, 0), 24, {(uint16_t)DataType::Index, sizeof(int32_t), ValuePersistent} },      // Render Buffer Index (-1 = nothing)
    { MakeFieldKey(3, 0), 28, {(uint16_t)DataType::Filename, 8, ValueTrigger | ValuePersistent} },  // Layout File Name
    { MakeFieldKey(4, 0), 4,  {(uint16_t)DataType::Number, sizeof(Number), ValueReadOnly} },        // Refresh Rate
};

// What the last frame did. Render() records it in LastShow; the strip always holds the frame the
// display last wrote.
enum class Vysi1Show : uint8_t
{
    Nothing = 0,   // nothing to draw - index -1, or no buffer at that index: not an error
    Drawn,         // the buffer executed and the strip was written
    SizeRefused,   // the canvas is not the layout's pixel count: refused, never scaled or clipped
    DecodeRefused, // the buffer did not decode: refused, and the frame it would replace stays lit
};

// Human-readable form of what the last frame did, for a log line or a diagnostic read. A refusal is
// named here the way the render store names its own: what was wrong, not that something was.
inline const char *Vysi1ShowName(Vysi1Show Value)
{
    switch (Value)
    {
    case Vysi1Show::Nothing: return "nothing to draw (not an error)";
    case Vysi1Show::Drawn: return "drawn";
    case Vysi1Show::SizeRefused: return "the canvas is not the layout's pixel count";
    case Vysi1Show::DecodeRefused: return "the buffer did not decode";
    }
    return "unknown";
}

// Renders the configured render buffer onto the strip.
//
// SIZE: there is no compiled-in panel size. The layout file decides how many pixels the panel has
// (the highest LED index it maps, + 1) and how many cells it draws (width x height); the firmware
// only sets a ceiling (MaxLeds). The arrays are ONE heap block per panel, allocated when a layout
// loads and released when it is replaced, so a board carries the arrays for the panel actually
// fitted instead of the largest one it could ever drive. Load time is the only place anything
// allocates: Render() and the send path walk the arrays that are already there, and the handle
// table a frame decodes into is the render store's own workspace (RenderSvc.Store), reused - it is
// not held between operations either.
class Vysi1Display
{
public:
    // THE pixel ceiling: no layout cell may carry an index at or above this, so no panel may have
    // more pixels than this, and no layout grid may hold more cells than this (a 64x64 panel uses
    // exactly 4096 cells and 4096 pixels). One index over it is a NAMED load failure
    // (Vysi1LayoutFile::Result::IndexBeyondCapacity) and the panel keeps the layout and count it
    // already had - never a clamp, never a truncated pixel, on either panel.
    //
    // What the ceiling costs when a layout really is that big: a pixel is its strip colour (4 B), a
    // cell is its map entry (2 B) plus its canvas pixel (RGBA + coverage, 5 B), so a dense 64x64
    // panel needs 4096 * 11 = 45 056 B of heap on THAT panel - about 14 % of the core's 327 680 B
    // of RAM, 90 KB for both panels (27 %, which may well fail with Result::OutOfMemory on a loaded
    // board; the failure is named and the previous layout stays). The real limit on a panel this
    // size is time, not RAM: the strips are sent bit-banged, blocking, at ~30 us per pixel, so 4096
    // px blocks the main loop for ~123 ms (see the frame-time note in Devices/Tamu_v2.0A/LED.h).
    static const uint32_t MaxLeds = 4096;

    // One cell's canvas: RGBA8888 (4 B) then its coverage (1 B). Rows are packed with no padding,
    // one pixel per layout cell - the picture the strip already expects (Render.md, "Paint").
    static constexpr uint32_t CanvasBytesPerCell = 5;

    // Bytes the heap block for `Leds` pixels and `Cells` layout cells needs - the figure the size
    // budget is quoted in: the strip (4 B per LED), the cell table (2 B per cell) and the canvas
    // (RGBA + coverage per cell). There is no per-picture term any more: a render buffer costs the
    // store's own fixed storage, not the display's.
    static constexpr uint32_t PanelBytes(uint32_t Leds, uint32_t Cells)
    {
        return Leds * (uint32_t)sizeof(ColourClass) + Cells * (uint32_t)sizeof(uint16_t) +
               Cells * CanvasBytesPerCell;
    }

    // The block's two halves live in the board's static spaces; the display holds references.
    Vysi1Volatile &Vol;
    Vysi1Persistent &Per;

    // The field-write trigger is handed only the block, so the displays self-register to let it
    // recover the owning instance from a block's persistent half.
    static const uint32_t MaxInstances = 4;
    static Vysi1Display *Instances[MaxInstances];
    static uint32_t InstanceCount;

    // ---- the panel's arrays: one heap block per layout load -------------------------------------
    // Block layout: ColourClass Buffer[LedCount] | uint16_t Layout[Cells] | uint8_t Canvas[Cells *
    // 5]. All null while the panel has no map: an unloaded panel owns no memory at all.
    //
    // Buffer is the strip: one ColourClass per LED the layout addresses, in chain order. After a
    // scanout its bytes are R, G and B - the buffer's alpha is resolved there - and the fourth byte
    // is 0: the strip is three-channel, so nothing puts it on the wire.
    ColourClass *Buffer = nullptr;
    // The panel's map: Lw x Lh cells, row first, each the LED index that cell drives or
    // Vysi1LayoutFile::Unused. This is the scanout's only source of geometry: nothing in a picture
    // knows about LED order, and nothing in the map knows what drew a pixel.
    uint16_t *Layout = nullptr;
    // The picture: Cells RGBA8888 pixels (rows packed) followed by Cells coverage bytes. Executed
    // into on every frame, scanned out, then overwritten on the next one.
    uint8_t *Canvas = nullptr;

    // Cells the block holds; a cell table is written by a layout load only.
    uint32_t LayoutCells = 0;

    // 0 x 0 = no map. The grid size is the loaded file's header; nothing in the firmware gives
    // the panel a size (or a map) of its own.
    uint8_t Lw = 0;
    uint8_t Lh = 0;
    // Docs/Modules and Blocks/LED Display.md: the layout file's leading byte, a 0-255
    // percentage cap on Vol.Brightness (178 = 70%). Replaced whenever a layout file loads; 0 while
    // no layout is loaded, so an unloaded panel cannot show anything even if something filled its
    // buffer.
    uint8_t BrightnessLimit = 0;
    // How many pixels the block holds: the highest LED index the loaded layout carries, + 1. The
    // per-panel send walks `LedCount` pixels, so the count - and the RAM - follow the layout file
    // rather than a firmware figure (Vysi1LayoutFile::Count).
    uint16_t LedCount = 0;

    // What the last Render() did, and why.
    Vysi1Show LastShow = Vysi1Show::Nothing;

    Vysi1Display(Vysi1Volatile &Vol, Vysi1Persistent &Per) : Vol(Vol), Per(Per) {
        if (InstanceCount < MaxInstances) Instances[InstanceCount++] = this;
        // Starts with NO map and with no arrays at all: nothing is pre-loaded and nothing is
        // allocated. The panel's map (and its RAM) arrives when the boot path loads the file the
        // Layout File Name register names (ApplyLayoutFromStorage).
        ClearLayout();
    }

    // Resolves the owning display from a block's persistent half (the field-write trigger only
    // receives the block, not the instance).
    static Vysi1Display *FromPersistent(const void *Per) {
        for (uint32_t i = 0; i < InstanceCount; i++)
            if ((const void *)&Instances[i]->Per == Per) return Instances[i];
        return nullptr;
    }

    // The frame: decode the buffer field 2 names, execute it, scan it out. Defined in
    // Blocks/Vysi1Draw.h.
    Vysi1Show Render();
    // The canvas -> strip step on its own, so the size rule is a named refusal at the seam where a
    // canvas of the wrong size could arrive. Defined in Blocks/Vysi1Draw.h.
    Vysi1Show Scanout(const uint8_t *Rgba, uint32_t Pixels);
    // The display's Offset in the renderer's own form.
    RenderAffine OffsetAffine() const;

    // The canvas's two halves.
    uint8_t *Rgba() { return Canvas; }
    const uint8_t *Rgba() const { return Canvas; }
    uint8_t *Coverage() { return Canvas + LayoutCells * 4u; }
    const uint8_t *Coverage() const { return Canvas + LayoutCells * 4u; }
    // Pixels one canvas holds: the layout's width x height, which is the one size a picture drawn
    // here can have.
    uint32_t Pixels() const { return (uint32_t)Lw * Lh; }

    // A freshly built block, before it becomes the live one: MakeArrays carves the block and hands
    // its pointers out (all null when the heap refuses, or when the map drives no LED and therefore
    // needs no arrays), Adopt() makes it live and releases the previous block.
    struct Arrays
    {
        uint8_t *Block = nullptr; // the allocation base; Buffer points at it
        ColourClass *Buffer = nullptr;
        uint16_t *Layout = nullptr;
        uint8_t *Canvas = nullptr;
        uint32_t Leds = 0;
        uint32_t Cells = 0;
    };

    // Carves one block for `Leds` pixels and `Cells` cells, zeroed. Nothing is published: on a
    // refusal the live arrays are still the ones the panel is using.
    static Arrays MakeArrays(uint32_t Leds, uint32_t Cells)
    {
        Arrays A;
        if (Leds == 0)
            return A; // a map that drives no LED needs no arrays
        const uint32_t Bytes = PanelBytes(Leds, Cells);
        uint8_t *Block = (uint8_t *)malloc(Bytes);
        if (!Block)
            return A;
        memset(Block, 0, Bytes);
        A.Block = Block;
        A.Buffer = (ColourClass *)Block;
        A.Layout = (uint16_t *)(Block + Leds * (uint32_t)sizeof(ColourClass));
        A.Canvas = (uint8_t *)(A.Layout + Cells);
        A.Leds = Leds;
        A.Cells = Cells;
        return A;
    }

    // Makes a freshly built block the live arrays and releases the previous one. This is the only
    // place the live pointers change, so Render() and the send path never see a half-built set.
    void Adopt(Arrays &A)
    {
        if (Buffer)
            free(Buffer); // the block's base pointer is Buffer
        Buffer = A.Buffer;
        Layout = A.Layout;
        Canvas = A.Canvas;
        LayoutCells = A.Cells;
        LedCount = (uint16_t)A.Leds;
        A = Arrays(); // ownership moved to the panel
    }

    // Takes a freshly built, already cell-filled block as the live map.
    void AdoptLayout(Arrays &A, uint8_t Brightness, uint8_t W, uint8_t H)
    {
        Adopt(A);
        BrightnessLimit = Brightness;
        Lw = W;
        Lh = H;
    }

    // Drops the map and every array the panel owned: the panel has none. Used at construction and
    // by the boot path when the named layout file cannot be loaded - never to install a firmware-
    // side table (owner rule, 2026-11-03: "No layout should be pre-loaded in the firmware"). With
    // no map there are no arrays and LedCount is 0, so Render() fills nothing and the per-panel
    // send walks 0 pixels.
    void ClearLayout()
    {
        Arrays Empty;
        Adopt(Empty); // frees the block; Buffer/Layout/Canvas go null
        Lw = 0;
        Lh = 0;
        BrightnessLimit = 0;
    }

    // Installs a cell table as this panel's map: the ONE commit step a layout load ends in (and the
    // entry point the host tests use, which have no flash). The arrays are allocated for the table's
    // highest index + 1, so the count - and the RAM - follow the map. A cell at or above MaxLeds, a
    // header that disagrees with the table, or a heap refusal changes nothing: the named result is
    // returned and the previous layout and count stay live.
    Vysi1LayoutFile::Result InstallMap(const uint16_t *Cells, uint32_t Entries, uint8_t Brightness,
                                       uint8_t W, uint8_t H)
    {
        if (W == 0 || H == 0 || Entries != (uint32_t)W * H || Entries > MaxLeds)
            return Vysi1LayoutFile::Result::BadHeader;
        if (Vysi1LayoutFile::ParseTable(Cells, Entries, (uint16_t)MaxLeds) != Vysi1LayoutFile::Result::Ok)
            return Vysi1LayoutFile::Result::IndexBeyondCapacity;
        const uint32_t Leds = Vysi1LayoutFile::Count(Cells, Entries); // highest index + 1, 0 = none
        Arrays A = MakeArrays(Leds, Entries);
        if (Leds != 0 && !A.Block)
            return Vysi1LayoutFile::Result::OutOfMemory; // no heap for this panel: previous map stays
        if (A.Layout)
            memcpy(A.Layout, Cells, Entries * sizeof(uint16_t));
        AdoptLayout(A, Brightness, W, H);
        return Vysi1LayoutFile::Result::Ok;
    }

    // Loads the layout file named by Per.LayoutFile (8-char storage name form). This is the ONLY
    // way a map reaches the panel - there is no firmware-side table to fall back to. The file's
    // cells decide how many LEDs the panel has (LedCount) and how much RAM it takes (the block is
    // sized from the highest index); the only limit the firmware adds is MaxLeds, and a cell over
    // it rejects the whole file instead of blanking that pixel.
    // The map is left untouched on any non-Ok result (blank name, missing/unreadable/bad file, heap
    // refusal), so a failed write leaves the previous map and count in use.
    Vysi1LayoutFile::Result LoadLayoutFromStorage()
    {
        // Blank name (all spaces or NULs; character fields are NUL-padded since B10): the register
        // names no file, so there is no layout to load. This is NOT a default layout request.
        if (Vysi1LayoutFile::IsBlankName(Per.LayoutFile))
            return Vysi1LayoutFile::Result::NoName;

        uint32_t Off, Size;
        if (!Storage.GetFileInfo(Per.LayoutFile, &Off, &Size))
            return Vysi1LayoutFile::Result::Missing;

        // Docs/Modules and Blocks/LED Display.md: u8 brightness limit, u8 width, u8 height,
        // then the index table. Only this format is accepted - a file written to the older
        // 2-byte header fails here and the caller refuses it.
        uint32_t Entries = 0;
        uint8_t Hdr[3];
        Vysi1LayoutFile::Result Res;
        if (Size < 3)
            Res = Vysi1LayoutFile::Result::TooSmall;
        else if (StorageFlash.Read(Off, Hdr, 3) != 3)
            Res = Vysi1LayoutFile::Result::ReadFailed;
        else
            Res = Vysi1LayoutFile::ParseHeader(Hdr, Size, MaxLeds, Entries);
        if (Res != Vysi1LayoutFile::Result::Ok)
            return Res;

        // Read the cell table into a temporary block of its own (width * height u16 = at most 8 KB
        // for a 4096-cell grid, freed below) and hand it to the commit step, which validates every
        // index and sizes the panel's block. The table stays off the task stack (a ceiling layout
        // is 8 KB of cells).
        uint16_t *Cells = (uint16_t *)malloc(Entries * sizeof(uint16_t));
        if (!Cells)
            return Vysi1LayoutFile::Result::OutOfMemory;
        if (StorageFlash.Read(Off + 3, Cells, Entries * 2) != Entries * 2)
        {
            free(Cells);
            return Vysi1LayoutFile::Result::ReadFailed;
        }
        Res = InstallMap(Cells, Entries, Hdr[0], Hdr[1], Hdr[2]);
        free(Cells);
        return Res; // a refusal above left the panel on the layout it had
    }

private:
    // The refresh rate's two ends: when the last frame was written, and whether one ever was.
    uint32_t LastFrameMs = 0;
    bool HaveFrame = false;
    void MeasureFrame(uint32_t NowMs);
};

// The strip, a cell and its canvas pixel: the figures a layout's RAM is quoted in.
static_assert(Vysi1Display::CanvasBytesPerCell == sizeof(ColourClass) + 1,
              "a canvas cell is RGBA8888 plus one coverage byte");
static_assert(Vysi1Display::PanelBytes(1, 1) == 11,
              "one pixel and one cell: 4 B strip + 2 B map + 5 B canvas");
static_assert(Vysi1Display::PanelBytes(256, 256) == 2816,
              "a 16x16 panel: 256 * 4 + 256 * 2 + 256 * 5");
static_assert(Vysi1Display::PanelBytes(4096, 4096) == 45056,
              "the ceiling panel: 4096 * 11 B - quote this, not a constant");
static_assert(alignof(ColourClass) <= alignof(std::max_align_t),
              "the colour buffer sits at the block's start, so malloc's alignment must satisfy it");

// Highest 1-based index the compiled-in table uses (0 = a cell with no LED).
constexpr uint16_t MaxBuiltinLayoutIndex()
{
    uint16_t Max = 0;
    for (uint32_t i = 0; i < sizeof(LayoutVysiv1_0); i++)
        if (LayoutVysiv1_0[i] > Max)
            Max = LayoutVysiv1_0[i];
    return Max;
}
static_assert(MaxBuiltinLayoutIndex() >= 1 && MaxBuiltinLayoutIndex() <= Vysi1Display::MaxLeds,
              "the compiled-in layout must address LEDs that fit the panel ceiling");

inline Vysi1Display *Vysi1Display::Instances[Vysi1Display::MaxInstances] = {};
inline uint32_t Vysi1Display::InstanceCount = 0;

// Boot apply: a panel's map comes from the FILE its Layout File Name register names - the same
// load a register write runs. The boot recall restores that field (and the display index) but does
// not re-run its write trigger, so the load is run once here.
//
// Nothing is pre-loaded: a blank name, a missing file or any other load refusal leaves the panel
// with NO map (ClearLayout) - never a firmware-side default table. That is the correct state for a
// board nobody has given a layout to (fresh flash, failed restore): it shows nothing until a setup
// gives it a file and names it.
inline Vysi1LayoutFile::Result ApplyLayoutFromStorage(Vysi1Display &Disp)
{
    const Vysi1LayoutFile::Result Res = Disp.LoadLayoutFromStorage();
    if (Res != Vysi1LayoutFile::Result::Ok)
        Disp.ClearLayout();
    return Res;
}

// Layout-file write trigger: stores the new Name and loads the layout file immediately
// so the stored name always matches the layout in use. A name that cannot be loaded - blank, a
// missing file, a bad file, a cell at or above the panel ceiling, no heap for the panel's arrays -
// is refused and the previous name (and map) stay, so the register never claims a layout the panel
// is not showing. The owning Vysi1Display is
// recovered from the block's persistent half, which recovers the per-display runtime layout.
inline bool OnVysi1FieldWrite(const StaticBlockDescriptor& Block, uint16_t Index, const void* Data, uint16_t Len)
{
    if (Index != 3 || Len != 8)
        return false;
    Vysi1Display* Disp = Vysi1Display::FromPersistent(Block.PersistentData);
    if (!Disp)
        return false;
    // Validate against the NEW name before committing it, so a failed layout
    // load leaves the stored name matching the layout actually in use
    // ("stored value equals applied value"). LoadLayoutFromStorage reads
    // Per.LayoutFile, so load through a temporary and only copy on success.
    char Pending[8];
    memcpy(Pending, Data, 8);
    char Saved[8];
    memcpy(Saved, Disp->Per.LayoutFile, 8);
    memcpy(Disp->Per.LayoutFile, Pending, 8);
    bool Ok = Disp->LoadLayoutFromStorage() == Vysi1LayoutFile::Result::Ok;
    if (!Ok)
        memcpy(Disp->Per.LayoutFile, Saved, 8); // revert the RAM field
    return Ok;
}

const BlockTrigger Vysi1_Triggers[] = {
    { MakeFieldKey(3, 0), OnVysi1FieldWrite },
};

const BlockSchema Vysi1Schema = {
    .Entries = Vysi1_Entries,
    .EntryCount = sizeof(Vysi1_Entries) / sizeof(BlockEntry),
    .Triggers = Vysi1_Triggers,
    .TriggerCount = sizeof(Vysi1_Triggers) / sizeof(BlockTrigger),
    .Type = BlockType::Vysi1Display,
};
