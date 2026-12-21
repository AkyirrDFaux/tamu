#pragma once

// The display's draw path: the buffer field 2 names becomes the strip.
//
// Part of the LED display block; included by Blocks/Vysi1Display.h in dependency order.
//
// Two steps, in the order the docs state them (Docs/Modules and Blocks/LED Display.md,
// "Rendering"; Docs/Services/Render.md, "Paint"):
//
//   Render()   decodes the named buffer, executes it into the canvas the layout's size, and scans
//              the canvas out through the layout's LED table.
//   Scanout()  the canvas -> strip step: composite over black, apply Brightness, and write the
//              three channels to only the LEDs the layout names. The strip is three-channel; the
//              buffer stays RGBA8888 and its alpha still composites over black.
//
// Nothing here allocates: the canvas belongs to the panel's heap block, the handle table is the
// render store's own workspace, and the coverage mask is the other half of the canvas.

#include <cstring>

#include "Blocks/Vysi1Layout.h"

// The display's Offset as the transform every execution begins at.
//
// The renderer's cells ARE the layout's cells (Docs/Services/Render.md, "Coordinates": origin at
// the top-left cell, x right, y down), so the field is handed over unchanged - no flip and no
// centring. Rotating the display is a write of Offset; rotating a shape inside the picture is a
// Transform in the buffer, and ResetTransform returns to this.
inline RenderAffine Vysi1Display::OffsetAffine() const
{
    RenderAffine Out;
    Out.M00 = Per.Offset(0, 0);
    Out.M01 = Per.Offset(0, 1);
    Out.M02 = Per.Offset(0, 2);
    Out.M10 = Per.Offset(1, 0);
    Out.M11 = Per.Offset(1, 1);
    Out.M12 = Per.Offset(1, 2);
    return Out;
}

// Scans an executed canvas out onto the strip.
//
// The canvas's size is the layout's size - one pixel per cell, rows packed - so a canvas whose
// pixel count disagrees with the layout is REFUSED BY NAME rather than scaled or clipped: a picture
// built for another panel is a fault, and a resampled one would hide it (Docs/Modules and Blocks/
// LED Display.md, "Size").
//
// Every other rule is the doc's scanout paragraph: the pixel is composited over black (its alpha
// resolved into its channels), scaled by Brightness against the layout's own ceiling, and written
// to the LED the layout's table names for that cell. The strip is three-channel - there is no
// white LED to move a neutral colour into - so the resolved R, G and B ARE what the pixel shows. A
// cell carrying 0xFFFF drives no LED and is left alone - the strip keeps what it had there, which
// is black because the frame was cleared before this.
inline Vysi1Show Vysi1Display::Scanout(const uint8_t *Rgba, uint32_t Pixels)
{
    if (Rgba == nullptr || Pixels != (uint32_t)Lw * Lh || Pixels > LayoutCells)
        return Vysi1Show::SizeRefused;

    // Brightness is field 0, 0-100 %, mapped linearly onto the layout's limit - a 0-255 byte read
    // as a percentage (178 -> 70 %), the physical ceiling the board's current allows. The scale is
    // 256-wide so 100 % is the identity after the >> 8 rather than 254/255 of it.
    Number Brightness = Vol.Brightness;
    if (Brightness < N(0)) Brightness = N(0);
    if (Brightness > N(100)) Brightness = N(100);
    const Number Limit((int32_t)(((uint32_t)BrightnessLimit * 100u + 127u) / 255u));
    Brightness = (Brightness * Limit) / N(100);
    const uint32_t Scale = (Brightness.Value >= N(100).Value)
                               ? 256
                               : (uint32_t)((Brightness * N(256)) / N(100)).ToInt();

    for (uint32_t Cell = 0; Cell < Pixels; Cell++)
    {
        const uint16_t Led = Layout[Cell];
        if (Led == Vysi1LayoutFile::Unused || Led >= LedCount)
            continue; // a missing LED is left alone: this cell writes nothing
        const uint8_t *Pixel = Rgba + Cell * 4;
        // Over black: a channel's contribution is its own alpha, so a half-transparent red is half
        // a red LED rather than a red LED at full duty.
        const uint32_t Alpha = Pixel[3];
        const uint32_t Red = ((uint32_t)Pixel[0] * Alpha + 127) / 255;
        const uint32_t Green = ((uint32_t)Pixel[1] * Alpha + 127) / 255;
        const uint32_t Blue = ((uint32_t)Pixel[2] * Alpha + 127) / 255;
        // Three channels, no split: the strip is RGB, and the driver sends Green, Red and Blue per
        // pixel. Extracting a white component here would subtract it from all three and then have
        // nowhere to send it - a neutral colour would reach the strip as black.
        // Brightness scales each channel HERE, at the strip: the picture is already drawn.
        Buffer[Led] = ColourClass((uint8_t)((Red * Scale) >> 8), (uint8_t)((Green * Scale) >> 8),
                                  (uint8_t)((Blue * Scale) >> 8), 0);
    }
    return Vysi1Show::Drawn;
}

// One frame.
//
// The buffer is decoded BEFORE anything is written, so a buffer the decoder refuses is never
// executed and the frame it would have replaced stays on the strip (Render.md, "Initialisation").
// A display with nothing to draw - index -1, or no buffer at that index - writes a black frame:
// that is the empty-display case, and it is not an error.
inline Vysi1Show Vysi1Display::Render()
{
    // No map, no frame: a panel whose layout file was not loaded has no strip buffer and no cell
    // table, so there is nothing to write and nothing is measured.
    if (!Buffer || LedCount == 0 || Lw == 0 || Lh == 0)
        return LastShow = Vysi1Show::Nothing;

    const uint32_t NowMs = TimeFromBoot();

    RenderStore &Store = RenderSvc.Store;
    const int32_t Index = Per.RenderBuffer;
    const bool Named = Index >= 0 && Index < RenderMaxBuffers && Store.Exists((uint8_t)Index);
    RenderRefusalInfo Refusal;
    RenderTable Table;
    if (Named)
    {
        // The store's own workspace, reused: nothing on the render path allocates, and the store
        // re-derives its table for every one of its operations, so a frame may borrow it.
        Table.Entries = Store.Entries;
        Table.Capacity = RenderStoreTableCapacity;
        Table.Count = 0;
        const uint32_t Length = Store.Length((uint8_t)Index);
        if (!RenderDecode(Store.Buffer((uint8_t)Index), Length, Length, Table, Refusal))
            return LastShow = Vysi1Show::DecodeRefused;
    }

    // The frame: black everywhere the layout's table does not name an LED, then the picture over it.
    memset((void *)Buffer, 0, LedCount * sizeof(ColourClass));
    Vysi1Show Show = Vysi1Show::Nothing;
    if (Named)
    {
        RenderCanvas Picture;
        RenderCanvasBegin(Picture, Rgba(), Coverage(), Lw, Lh, OffsetAffine());
        RenderExecute(Store.Buffer((uint8_t)Index), Table, Picture);
        Show = Scanout(Rgba(), Pixels());
    }
    if (Show != Vysi1Show::SizeRefused)
        MeasureFrame(NowMs);
    return LastShow = Show;
}

// The refresh rate is measured over the frames the display actually WRITES: the interval between
// two written frames, not between two passes. A paused picture still writes its black frame (so a
// paused display shows the rate it is free to run at), while a pass that drew nothing at all - no
// map, or a buffer the decoder refused, whose previous frame stays lit - contributes no interval.
//
// A gap longer than a second is not a frame period: a bus session holds the frame for as long as it
// runs, and the first frame afterwards must not report a rate the panel never ran at. That one
// rebaselines instead of being averaged in.
inline void Vysi1Display::MeasureFrame(uint32_t NowMs)
{
    if (HaveFrame)
    {
        const uint32_t PeriodMs = NowMs - LastFrameMs; // wraps with the millisecond clock
        if (PeriodMs > 0 && PeriodMs <= 1000)
        {
            // EMA weights (alpha = 0.1) in 16.16 fixed point; the pair sums to exactly 1.0 so the
            // average does not drift.
            static const Number FpsEmaNew = Number::FromRaw(6554);          // 0.1
            static const Number FpsEmaKeep = Number::FromRaw(65536 - 6554); // 0.9
            const int64_t PeriodUs = (int64_t)PeriodMs * 1000;
            const Number Instant = Number::FromRaw((int32_t)((1000000LL << 16) / PeriodUs));
            Vol.RefreshRate = Vol.RefreshRate * FpsEmaKeep + Instant * FpsEmaNew;
        }
    }
    LastFrameMs = NowMs;
    HaveFrame = true;
}
