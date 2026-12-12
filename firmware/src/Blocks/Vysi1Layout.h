#pragma once

// Block structs, the display class and the layout/boot/field-write hooks.
//
// Part of the LED display block; included by
// Blocks/Vysi1Display.h in dependency order.

#include "Blocks/Vysi1Gamma.h"
#include "Blocks/GeometryMath.h" // GeometryParams/PrepareGeometry/ShapeAlpha
#include "Blocks/Render.h"
#include "Blocks/Vysi1LayoutFile.h" // layout-file decode (shared with the host tests)
#include "Core/Functions/Memory.h"
#include "Core/Types/Matrix.h"
#include "Core/Types/Vector.h"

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
// Docs/Modules/LED display.md: u8 brightness limit (0-255 as a percentage), u8 width, u8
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
    Number RefreshRate;     // Out: achieved render rate in FPS (averaged), offset 4
};
struct Vysi1Persistent
{
    // 2x3 transformation at offset 0. A matrix is exactly its cells - 6 Numbers, 24 B - and its
    // shape is in the field's type (ValueTypeCode::Matrix(2, 3)); there is no height/width prefix
    // on the wire or in this struct any more (owner, 2026-12-06). The fields behind it therefore
    // sit 4 bytes lower than they used to.
    Matrix<2, 3> Offset = IdentityAffine23();
    int32_t RenderBlock = -1; // Signed index into DynamicBlockRegistry; -1 = none, offset 24
    // Layout File Name: plain 8-char storage file name, space padded. It starts BLANK: the
    // firmware names no layout, so a board nobody has given a layout file to has none (no map -
    // the panel stays dark). The map is only ever the file this field names, loaded at boot and on
    // a write of this field (a write is rejected if the file cannot be loaded).
    char LayoutFile[8] = {' ', ' ', ' ', ' ', ' ', ' ', ' ', ' '}; // offset 28
};

// The dynamic field offsets in Vysi1_Entries must track the struct layout: the 2x3 Offset Matrix
// occupies 24 B (6 Numbers, no prefix), so RenderBlock is at 24 and LayoutFile at 28. These asserts
// fail the build if either drifts.
static_assert(sizeof(Matrix<2, 3>) == 24, "a 2x3 matrix is its 6 cells - no wire prefix");
static_assert(offsetof(Vysi1Persistent, RenderBlock) == 24, "RenderBlock must be at offset 24");
static_assert(offsetof(Vysi1Persistent, LayoutFile) == 28, "LayoutFile must be at offset 28");

const BlockEntry Vysi1_Entries[] = {
    { MakeFieldKey(0, 0), 0,  {(uint16_t)DataType::Number, sizeof(Number), 0} },                     // Brightness
    { MakeFieldKey(1, 0), 0,  {Matrix<2, 3>::TypeCode(), sizeof(Matrix<2, 3>), ValuePersistent} },    // Offset (2x3)
    { MakeFieldKey(2, 0), 24, {(uint16_t)DataType::Index, sizeof(int32_t), ValuePersistent} },       // Render Block Index (signed, -1 = none)
    { MakeFieldKey(3, 0), 28, {(uint16_t)DataType::Filename, 8, ValueTrigger | ValuePersistent} },   // Layout File Name
    { MakeFieldKey(4, 0), 4,  {(uint16_t)DataType::Number, sizeof(Number), ValueReadOnly} },         // Refresh Rate
};

// Renders the configured render block into the LED buffer, applying brightness and gamma correction.
// Performance-oriented rewrite: geometry contributions are cached per block generation
// (mask cache), so an unchanged scene costs one buffer clear + a per-LED fill pass per frame.
//
// SIZE: there is no compiled-in panel size. The layout file decides how many pixels the panel has
// (the highest LED index it maps, + 1) and the firmware only sets a ceiling (MaxLeds). The per-LED
// arrays are ONE heap block per panel, allocated when a layout is loaded and released when it is
// replaced, so a board carries the arrays for the panel actually fitted instead of the largest one
// it could ever drive. Load time is the only place anything allocates: Render() and the send path
// walk the arrays that are already there.
//
// PARTS: the same discipline sizes the per-part arrays. There is no compiled-in parts-per-picture
// constant any more: the render block reports how many fields (geometry + texture parts) it
// declares, and the panel's one heap block is carved for exactly that many mask rows and slots
// (EnsureFields). The only firmware figure left is MaxFields, a ceiling a block may not exceed, and
// a block over it is a NAMED refusal that leaves the last frame lit - never a frame silently drawn
// from the first N parts, which is what the old MaxCachedFields = 12 did.
class Vysi1Display
{
public:
    // Maximum render parts (geometry/texture fields) one panel may cache. The COUNT belongs to the
    // block, which reports it (ListFields with a zero cap) and is fitted to it; this is only what a
    // block may not exceed, and one part over it is Vysi1LayoutFile::Result::TooManyFields - named,
    // with the previous picture still live, never truncated.
    //
    // It is a RAM budget, not a design limit. One part costs 1 B per pixel (its geometry-mask row)
    // plus 7 B of per-part state, all in the panel's one heap block, so at 256 px:
    //     parts:    12        20        64 (this ceiling)
    //     block:  5716 B    7820 B   19 392 B        (256 * (8 + parts) + 7 * parts + 256 * 2)
    // i.e. 263 B per added part at 256 px. 64 parts on a 16x16 panel is ~18.9 KB, ~19 % of the
    // core's 98 KB RAM footprint; on the 4096-pixel ceiling panel the same 64 parts would be
    // 4096 * 72 + 448 + 8192 = 303 552 B, more than the free heap - so there the fit's other named
    // result (OutOfMemory) refuses the change and the previous picture stays. The ceiling bounds what
    // a picture may ask for; the heap bounds what a panel can carry.
    static const uint32_t MaxFields = 64;

    // THE pixel ceiling: no layout cell may carry an index at or above this, so no panel may have more
    // pixels than this, and no layout grid may hold more cells than this (a 64x64 panel uses exactly
    // 4096 cells and 4096 pixels). One index over it is a NAMED load failure
    // (Vysi1LayoutFile::Result::IndexBeyondCapacity) and the panel keeps the layout and count it
    // already had - never a clamp, never a truncated pixel, on either panel.
    //
    // What the ceiling costs when a layout really is that big: one pixel costs BytesPerLed(parts) and
    // one layout cell 2 B, so a dense 64x64 panel with 12 parts needs 4096 * 20 + 4096 * 2 = 90 112 B
    // of heap on THAT panel - about 28 % of the core's 327 680 B of RAM, and 180 224 B for both
    // panels (55 %, which may well fail with Result::OutOfMemory on a loaded board; the failure is
    // named and the previous layout stays). The real limit on a panel this size is time, not RAM: the
    // strips are sent bit-banged, blocking, at ~30 us per pixel, so 4096 px blocks the main loop for
    // ~123 ms (see the frame-time note in Devices/Tamu_v2.0A/LED.h). The ceiling bounds memory; time
    // is what bounds a panel in practice.
    static const uint32_t MaxLeds = 4096;

    // Bytes one pixel's arrays cost when the panel caches `Fields` parts: the colour buffer
    // (ColourClass = 4 B), its screen x, its screen y, its presence flag and its mask byte (4 B) and
    // its geometry alpha in each fitted part (one byte per part). Its layout cell is another 2 B.
    static constexpr uint32_t BytesPerLed(uint32_t Fields)
    {
        return sizeof(ColourClass) + 4 + Fields;
    }

    // The per-part arrays, once per panel rather than per pixel: each part's field index, kind and
    // mask operation (3 x u8) and the stamp of the dictionary content its mask was built from (u32).
    static constexpr uint32_t FieldStateBytes(uint32_t Fields)
    {
        return Fields * (sizeof(uint32_t) + 3);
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
    // Block layout: ColourClass Buffer[LedCount] | uint32_t CachedFieldStamp[slot] |
    // uint16_t Layout[LayoutCells] | LedX | LedY | LedPresent | Mask | GeoMask (slot rows of
    // LedCount) | CachedFields | CachedFieldKind | CachedFieldOp. All null while the panel has no
    // map: an unloaded panel owns no memory at all. `slot` is the fitted part count (SlotCapacity),
    // not a firmware constant - the render block decides it.
    ColourClass *Buffer = nullptr;
    // The panel's map: Lw x Lh cells, each the LED index that cell drives or Vysi1LayoutFile::Unused.
    uint16_t *Layout = nullptr;
    // Cells the block holds; a cell table is written by a layout load only.
    uint32_t LayoutCells = 0;
    // LED-centric screen coordinates (rebuilt when a layout loads). Screen y = 0 at the
    // bottom; the layout array is row-first with its first row on top.
    uint8_t *LedX = nullptr;
    uint8_t *LedY = nullptr;
    uint8_t *LedPresent = nullptr;
    // Mask: per-LED alpha (0..255) of the current mask section. Textures consume and
    // reset it; geometries accumulate into it.
    uint8_t *Mask = nullptr;
    // Cached per-part geometry alpha (0..255), invalidated on block/offset/layout change: one row of
    // LedCount bytes per fitted part (1 B per pixel per part; see BytesPerLed).
    uint8_t *GeoMask = nullptr;

    // 0 x 0 = no map. The grid size is the loaded file's header; nothing in the firmware gives
    // the panel a size (or a map) of its own.
    uint8_t Lw = 0;
    uint8_t Lh = 0;
    // Docs/Modules and blocks/LED display.md: the layout file's leading byte, a 0-255
    // percentage cap on Vol.Brightness (178 = 70%). Replaced whenever a layout file loads; 0 while
    // no layout is loaded, so an unloaded panel cannot show anything even if something filled its
    // buffer.
    uint8_t BrightnessLimit = 0;
    // How many pixels the block holds: the highest LED index the loaded layout carries, + 1. The
    // per-panel send walks `LedCount` pixels, so the count - and the RAM - follow the layout file
    // rather than a firmware figure (Vysi1LayoutFile::Count).
    uint16_t LedCount = 0;
    uint32_t LayoutGen = 0;

    DynamicBlockDescriptor *CacheBlockPtr = nullptr;
    int32_t CacheOffset[6] = {0, 0, 0, 0, 0, 0};
    uint32_t CacheLayoutGen = 0xFFFFFFFF;
    bool CacheValid = false;

    // Per-frame field classification, rebuilt every frame alongside the geometry masks: a part's
    // mask is recomputed only when its own stamp moved, but WHICH parts exist is read from the
    // block each frame (a write through a resolved address moves no generation to gate that on).
    // Kind: 1 = geometry, 2 = texture, 0 = other.
    // The arrays hold SlotCapacity entries - the count the render block reported when the panel's
    // block was carved - so they are exactly as long as the picture is.
    uint8_t *CachedFields = nullptr;    // slot -> the block's field index
    uint8_t *CachedFieldKind = nullptr;
    uint16_t CachedFieldCount = 0;
    uint16_t SlotCapacity = 0; // parts the live block's per-part arrays carry

    // Per-slot stamp of the geometry field's dictionary content at the last rebuild (0 = stale).
    // The mask of a field is recomputed only when ITS keys changed: a write to one part of the
    // block (the emote script rewrites the lid matrix every pass) no longer costs the whole
    // block's shape pass. A field whose stamp is unchanged keeps its GeoMask slot.
    uint32_t *CachedFieldStamp = nullptr;
    // The field's mask operation, read at rebuild time (it is part of the stamped content), so
    // the per-frame apply pass does not re-walk the dictionary once per part per frame.
    uint8_t *CachedFieldOp = nullptr;

    // What the fitted arrays were sized against, so a frame can tell in O(1) whether the fit is
    // still good: the render block, its generation (every dictionary change bumps it) and the pixel
    // count (the mask rows' stride). A block that only SHRANK keeps its larger arrays; growth and a
    // new layout re-carve the panel's block (Refit).
    DynamicBlockDescriptor *FitBlockPtr = nullptr;
    uint32_t FitGeneration = 0xFFFFFFFF;
    uint16_t FitLedCount = 0;
    // Why the last fit was refused, or Ok. Render() leaves the previous frame untouched on anything
    // else, so a panel over the ceiling (TooManyFields) or out of heap (OutOfMemory) keeps showing
    // the picture it had instead of losing parts.
    Vysi1LayoutFile::Result FieldFitResult = Vysi1LayoutFile::Result::Ok;

    // Set by ApplyGeometryField when any geometry wrote a non-zero alpha this frame.
    // Textures/effects apply only inside the mask, so an empty mask skips them entirely.
    bool MaskAny = false;

    // Bytes the heap block for `Leds` pixels, `Cells` layout cells and `Fields` fitted parts needs -
    // the figure the size budget is quoted in (see MaxLeds and MaxFields). One part adds
    // BytesPerLed's last byte for every pixel plus 7 B of state, so the price of a richer picture is
    // arithmetic: 1 B per pixel per part, + 7 B per part.
    static constexpr uint32_t PanelBytes(uint32_t Leds, uint32_t Cells, uint32_t Fields)
    {
        return Leds * BytesPerLed(Fields) + FieldStateBytes(Fields) +
               Cells * (uint32_t)sizeof(uint16_t);
    }

    // The geometry cache's row for render part `Slot`: LedCount bytes, carved out of the panel's one
    // heap block.
    uint8_t *GeoMaskRow(uint16_t Slot) { return GeoMask + (uint32_t)Slot * LedCount; }
    const uint8_t *GeoMaskRow(uint16_t Slot) const { return GeoMask + (uint32_t)Slot * LedCount; }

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

    void Render();
    void RenderGeometryField(DynamicBlockDescriptor *Block, uint16_t Field, uint16_t Slot);
    void ApplyGeometryField(uint16_t Slot);
    uint32_t FieldStamp(DynamicBlockDescriptor *Block, uint8_t Field);
    void RenderTextureField(DynamicBlockDescriptor *Block, uint16_t Field);
    Matrix<3, 3> PromoteAffine(const Matrix<2, 3> &Mat);
    Matrix<3, 3> BaseTransform();
    Matrix<3, 3> FieldTransform(const Matrix<2, 3> &Pos);
    int32_t ReadKeyInt(DynamicBlockDescriptor *Block, uint16_t Field, uint8_t Key, int32_t Def);
    ColourClass LerpColour(const ColourClass &C1, const ColourClass &C2, Number Factor);
    void ShiftHue(ColourClass &Colour, Number HueDeg);

    // A freshly built block, before it becomes the live one: MakeArrays carves the block and hands
    // its pointers out (all null when the heap refuses, or when the map drives no LED and therefore
    // needs no arrays), Adopt() makes it live and releases the previous block.
    struct Arrays
    {
        uint8_t *Block = nullptr; // the allocation base; Buffer points at it
        ColourClass *Buffer = nullptr;
        uint32_t *CachedFieldStamp = nullptr;
        uint16_t *Layout = nullptr;
        uint8_t *LedX = nullptr;
        uint8_t *LedY = nullptr;
        uint8_t *LedPresent = nullptr;
        uint8_t *Mask = nullptr;
        uint8_t *GeoMask = nullptr;
        uint8_t *CachedFields = nullptr;
        uint8_t *CachedFieldKind = nullptr;
        uint8_t *CachedFieldOp = nullptr;
        uint32_t Leds = 0;
        uint32_t Cells = 0;
        uint32_t Fields = 0;
    };

    // Carves one block for `Leds` pixels, `Cells` cells and `Fields` parts, zeroed. Nothing is
    // published: on a refusal the live arrays are still the ones the panel is using.
    //
    // The per-part stamps come first among the field arrays because a u32 array needs 4-byte
    // alignment: Buffer is 4 x Leds bytes, so the stamps start 4-aligned and the cell table after
    // them does too. Everything after the cell table is byte-wide except GeoMask's row stride.
    static Arrays MakeArrays(uint32_t Leds, uint32_t Cells, uint32_t Fields)
    {
        Arrays A;
        if (Leds == 0)
            return A; // a map that drives no LED needs no arrays
        const uint32_t Bytes = PanelBytes(Leds, Cells, Fields);
        uint8_t *Block = (uint8_t *)malloc(Bytes);
        if (!Block)
            return A;
        memset(Block, 0, Bytes);
        A.Block = Block;
        A.Buffer = (ColourClass *)Block;
        A.CachedFieldStamp = (uint32_t *)(Block + Leds * (uint32_t)sizeof(ColourClass));
        A.Layout = (uint16_t *)(A.CachedFieldStamp + Fields);
        uint8_t *Cursor = (uint8_t *)(A.Layout + Cells);
        A.LedX = Cursor; Cursor += Leds;
        A.LedY = Cursor; Cursor += Leds;
        A.LedPresent = Cursor; Cursor += Leds;
        A.Mask = Cursor; Cursor += Leds;
        A.GeoMask = Cursor; Cursor += Leds * Fields;
        A.CachedFields = Cursor; Cursor += Fields;
        A.CachedFieldKind = Cursor; Cursor += Fields;
        A.CachedFieldOp = Cursor;
        A.Leds = Leds;
        A.Cells = Cells;
        A.Fields = Fields;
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
        LedX = A.LedX;
        LedY = A.LedY;
        LedPresent = A.LedPresent;
        Mask = A.Mask;
        GeoMask = A.GeoMask;
        CachedFields = A.CachedFields;
        CachedFieldKind = A.CachedFieldKind;
        CachedFieldOp = A.CachedFieldOp;
        CachedFieldStamp = A.CachedFieldStamp;
        LayoutCells = A.Cells;
        LedCount = (uint16_t)A.Leds;
        SlotCapacity = (uint16_t)A.Fields;
        A = Arrays(); // ownership moved to the panel
    }

    // Takes a freshly built, already cell-filled block as the live map and rebuilds the per-LED
    // table from it. The loader and InstallMap share this commit step.
    void AdoptLayout(Arrays &A, uint8_t Brightness, uint8_t W, uint8_t H)
    {
        Adopt(A);
        BrightnessLimit = Brightness;
        Lw = W;
        Lh = H;
        RebuildLedTable();
    }

    // Rebuilds the per-LED screen-coordinate table from the committed map and bumps LayoutGen
    // (invalidates the geometry cache). The pixel count is not recomputed here: a load allocates the
    // block for the map's highest index + 1, so LedCount IS the array length, not a second guess.
    void RebuildLedTable()
    {
        if (!LedPresent)
        {
            LayoutGen++;
            return;
        }
        for (uint32_t i = 0; i < LedCount; i++)
        {
            LedPresent[i] = 0;
            LedX[i] = 0;
            LedY[i] = 0;
        }
        uint32_t Used = (uint32_t)Lw * Lh;
        if (Used > LayoutCells)
            Used = LayoutCells;
        for (uint32_t Index = 0; Index < Used; Index++)
        {
            uint16_t Idx = Layout[Index];
            // The loader refuses an index at or above the count before committing, so this guard
            // only covers a writer that sized the block itself (InstallMap, the host tests).
            if (Idx == Vysi1LayoutFile::Unused || Idx >= LedCount)
                continue;
            LedX[Idx] = (uint8_t)(Index % Lw);
            LedY[Idx] = (uint8_t)(Lh - 1 - (Index / Lw)); // screen y, 0 at bottom
            LedPresent[Idx] = 1;
        }
        LayoutGen++;
    }

    // ---- the per-part fit: the render block decides how many parts the panel caches --------------
    // The display draws whatever block its Render Block register names, and that block is dynamic:
    // its field set can move at any time (a setup restore appends parts, a script edits them). So the
    // count is asked of the BLOCK - ListFields with a zero cap counts the distinct fields without
    // writing a caller's buffer (RegisterService uses the same query for its meta reply) - and never
    // guessed from a firmware constant.
    DynamicBlockDescriptor *RenderBlock()
    {
        if (Per.RenderBlock < 0 || Per.RenderBlock >= DynamicBlockRegistry.BlockCount)
            return nullptr;
        return DynamicBlockRegistry.GetBlock((uint16_t)Per.RenderBlock);
    }

    // Distinct fields a block declares (0 when there is no block).
    static uint32_t FieldCount(DynamicBlockDescriptor *Block)
    {
        return Block ? (uint32_t)Block->ListFields(nullptr, 0) : 0;
    }

    // Records that the live arrays were fitted against this block, at this generation, for this
    // pixel count - the O(1) test EnsureFields makes every frame.
    void RecordFit(DynamicBlockDescriptor *Block)
    {
        FitBlockPtr = Block;
        FitGeneration = Block ? Block->Generation : 0xFFFFFFFF;
        FitLedCount = LedCount;
    }

    // Re-carves the panel's block for `Fields` part slots, carrying the map across: the cell table
    // and the per-LED coordinates are copied, the colour buffer and every mask start zeroed (a frame
    // is rebuilt every pass anyway). The previous block stays live until the new one exists, so a
    // heap refusal returns OutOfMemory and the last frame stays on the panel.
    Vysi1LayoutFile::Result Refit(uint32_t Fields, DynamicBlockDescriptor *Block)
    {
        Arrays A = MakeArrays(LedCount, LayoutCells, Fields);
        if (!A.Block)
            return Vysi1LayoutFile::Result::OutOfMemory;
        if (LayoutCells && Layout)
            memcpy(A.Layout, Layout, LayoutCells * sizeof(uint16_t));
        memcpy(A.LedX, LedX, LedCount);
        memcpy(A.LedY, LedY, LedCount);
        memcpy(A.LedPresent, LedPresent, LedCount);
        Adopt(A);
        CacheValid = false; // every part's mask is rebuilt into the new rows
        CachedFieldCount = 0;
        RecordFit(Block);
        return Vysi1LayoutFile::Result::Ok;
    }

    // Makes the panel's per-part arrays exactly as long as the render block's picture. Called once
    // per frame from Render(), this costs one pointer/generation/stride comparison until something
    // moves; the allocation itself happens only when the block, its part count (growth) or the pixel
    // count changed - never per frame, and never on the frame a refusal lands on.
    //
    // The count comes from the block (FieldCount), so a picture with 20 parts gets 20 rows and one
    // with 3 gets 3. Over the ceiling the answer is TooManyFields, BY NAME: nothing is allocated, the
    // arrays keep the shape they had, and Render() returns before it clears the buffer - so the
    // previous picture stays lit rather than being redrawn from part of the block.
    Vysi1LayoutFile::Result EnsureFields()
    {
        if (!Buffer || LedCount == 0)
            return FieldFitResult = Vysi1LayoutFile::Result::Ok; // no map: nothing to fit

        DynamicBlockDescriptor *Block = RenderBlock();
        const uint32_t Gen = Block ? Block->Generation : 0xFFFFFFFF;
        if (Block == FitBlockPtr && Gen == FitGeneration && LedCount == FitLedCount)
            return FieldFitResult = Vysi1LayoutFile::Result::Ok; // nothing moved since the fit

        const uint32_t Count = FieldCount(Block);
        if (Count > MaxFields)
            return FieldFitResult = Vysi1LayoutFile::Result::TooManyFields;

        // A block that only shrank keeps its larger arrays (no allocation, no churn); growth or a
        // new pixel count - the mask rows' stride - re-carves them.
        if (LedCount != FitLedCount || Count > SlotCapacity)
            return FieldFitResult = Refit(Count, Block); // Refit records the fit itself
        RecordFit(Block);
        return FieldFitResult = Vysi1LayoutFile::Result::Ok;
    }

    // Drops the map and every array the panel owned: the panel has none. Used at construction and by
    // the boot path when the named layout file cannot be loaded - never to install a firmware-side
    // table (owner rule, 2026-11-03: "No layout should be pre-loaded in the firmware"). With no map
    // every cell is "no LED", there are no arrays, and LedCount is 0, so Render() fills nothing, the
    // per-panel send walks 0 pixels and the panel shows nothing.
    void ClearLayout()
    {
        Arrays Empty;
        Adopt(Empty); // frees the block; Buffer/Layout/LedX/LedY/LedPresent/Mask/GeoMask go null
        Lw = 0;
        Lh = 0;
        BrightnessLimit = 0;
        // No slots and no fit: the next map is carved for whatever block is live when it loads.
        FitBlockPtr = nullptr;
        FitGeneration = 0xFFFFFFFF;
        FitLedCount = 0;
        CachedFieldCount = 0;
        CacheValid = false;
        LayoutGen++; // a map was in use before: invalidate the geometry cache
    }

    // Installs a cell table as this panel's map: the ONE commit step a layout load ends in (and the
    // entry point the host tests use, which have no flash). The arrays are allocated for the table's
    // highest index + 1, so the count - and the RAM - follow the map, and the per-part slots are
    // sized from the block the panel draws right now (Render re-fits them if that block changes). A
    // cell at or above MaxLeds, a header that disagrees with the table, or a heap refusal changes
    // nothing: the named result is returned and the previous layout and count stay live.
    Vysi1LayoutFile::Result InstallMap(const uint16_t *Cells, uint32_t Entries, uint8_t Brightness,
                                       uint8_t W, uint8_t H)
    {
        if (W == 0 || H == 0 || Entries != (uint32_t)W * H || Entries > MaxLeds)
            return Vysi1LayoutFile::Result::BadHeader;
        if (Vysi1LayoutFile::ParseTable(Cells, Entries, (uint16_t)MaxLeds) != Vysi1LayoutFile::Result::Ok)
            return Vysi1LayoutFile::Result::IndexBeyondCapacity;
        const uint32_t Leds = Vysi1LayoutFile::Count(Cells, Entries); // highest index + 1, 0 = none
        // The per-part arrays are fitted to the picture this panel draws. A block over the ceiling
        // does NOT refuse the map (a picture's size is not the map's business): the panel installs
        // with no slots and Render() refuses that block by name, leaving the previous frame lit.
        DynamicBlockDescriptor *Block = RenderBlock();
        const uint32_t Declared = FieldCount(Block);
        Arrays A = MakeArrays(Leds, Entries, Declared <= MaxFields ? Declared : 0);
        if (Leds != 0 && !A.Block)
            return Vysi1LayoutFile::Result::OutOfMemory; // no heap for this panel: previous map stays
        if (A.Layout)
            memcpy(A.Layout, Cells, Entries * sizeof(uint16_t));
        AdoptLayout(A, Brightness, W, H);
        RecordFit(Block);
        return Vysi1LayoutFile::Result::Ok;
    }

    // Loads the layout file named by Per.LayoutFile (8-char storage name form). This is the ONLY
    // way a map reaches the panel - there is no firmware-side table to fall back to. The file's
    // cells decide how many LEDs the panel has (LedCount) and how much RAM it takes (the block is
    // sized from the highest index); the only limit the firmware adds is MaxLeds, and a cell over it
    // rejects the whole file instead of blanking that pixel.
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

        // Docs/Modules and blocks/LED display.md: u8 brightness limit, u8 width, u8 height,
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

        // Read the cell table into a temporary block of its own (width * height u16 = at most 8 KB for
        // a 4096-cell grid, freed below) and hand it to the commit step, which validates every index
        // and sizes the panel's block. The table stays off the task stack (a ceiling layout is 8 KB of
        // cells), and the panel's own block - BytesPerLed(parts) per pixel plus the parts' rows - is
        // what decides whether a layout fits.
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
};

// The panel arrays live in a heap block sized per layout and per block, so there are no array sizes
// left to assert. What is pinned instead is the price the ceilings are quoted in: one pixel + one
// cell at the old 12-part width, the per-part cost, and a realistic 20-part picture on a 256-pixel
// panel (the figure the size budget is quoted in). The built-in table (data only: PreloadVysiLayout
// writes it into STORAGE as LAY_1 on a Valu, it is never installed on a panel) must fit the ceiling.
static_assert(Vysi1Display::BytesPerLed(12) == 20 && Vysi1Display::PanelBytes(1, 1, 12) == 106,
              "at the old 12-part width a pixel is 20 B and the state that used to be static (12 * 7 "
              "= 84 B) now sits in the panel's block: 20 + 2 + 84 = 106 B for one pixel and one cell");
static_assert(Vysi1Display::BytesPerLed(20) == 28,
              "a pixel costs 8 fixed bytes plus ONE geometry-mask byte per fitted part: 20 parts = 28 B");
static_assert(Vysi1Display::FieldStateBytes(20) == 140,
              "each part costs 7 B of state (field index, kind, mask op, content stamp)");
static_assert(Vysi1Display::PanelBytes(256, 256, 20) == 7820,
              "a 20-part picture on a 16x16 panel: 256 * 28 + 140 + 512 - quote this, not a constant");
static_assert(Vysi1Display::PanelBytes(256, 256, 64) == 19392,
              "the field ceiling at 256 px is 19 392 B (~18.9 KB of the core's 98 KB footprint)");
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

