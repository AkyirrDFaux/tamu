// Host-side test for the LED display drawing a render buffer (Docs/Modules and Blocks/LED
// Display.md, "Rendering"; Docs/Services/Render.md).
//
// What runs here is the firmware's own path: the real Blocks/Vysi1Draw.h over a real layout cell
// table, and the real RenderStore (Render/RenderStore.h) behind it, so the buffer field 2 names is
// the one the render service holds. The canvas a frame executes into is the panel's own, and every
// byte asserted is one the strip buffer carries after the frame - the scanout is measured, not
// described.
//
// The cases are the card's, in its words and its order:
//   - a display draws the buffer its index names
//   - a display with index -1 draws nothing and is not an error
//   - a buffer whose size disagrees with the layout is refused by name
//   - Offset is the transform a stack begins at, so a rotated Offset rotates the picture
//   - the scanout arithmetic: three channels, so a neutral colour stays neutral
//   - brightness scales the strip's channels and not the buffer
//   - a missing LED in the layout is left alone
//   - the same buffer drawn twice writes the same bytes
// plus the picture the card asks to be quoted: a buffer with a shape, a gradient and a mask,
// dumped cell by cell as the strip bytes it produced.

#include <cstdint>
#include <cstdio>
#include <cstring>

#include "Core/Types/Enums.h"
#include "Core/Types/Number.h"
#include "Core/Types/Vector.h"

// The device-layer symbols the block headers reference. None of them is reached from the draw path.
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

#include "Blocks/Vysi1Display.h"

#include "check.h"

static const uint8_t PanelW = 8;
static const uint8_t PanelH = 4;

// ---------------------------------------------------------------------------------------------
// Authoring a buffer by hand: [opcode u8][operand words u8][handle u16][operands], little endian.

struct Buf
{
    uint8_t Data[1024];
    uint32_t Len = 0;

    void U8(uint8_t Value) { Data[Len++] = Value; }
    void U16(uint16_t Value)
    {
        U8((uint8_t)(Value & 0xFF));
        U8((uint8_t)(Value >> 8));
    }
    void U32(uint32_t Value)
    {
        for (uint8_t i = 0; i < 4; i++)
            U8((uint8_t)((Value >> (8 * i)) & 0xFF));
    }
    void Header(RenderOpcode Op, uint8_t Words, uint16_t Handle)
    {
        U8((uint8_t)Op);
        U8(Words);
        U16(Handle);
    }
    void Fixed(int32_t Raw) { U32((uint32_t)Raw); }
};

static int32_t Fx(int32_t Whole) { return Whole << 16; }

// Colours are RGBA8888 words: the operand's bytes are R, G, B, A in that order.
static uint32_t Rgba(uint8_t R, uint8_t G, uint8_t B, uint8_t A)
{
    return (uint32_t)R | ((uint32_t)G << 8) | ((uint32_t)B << 16) | ((uint32_t)A << 24);
}

static void TranslateAt(Buf &B, uint16_t Handle, Number X, Number Y)
{
    B.Header(RenderOpcode::Transform, 6, Handle);
    B.Fixed(Fx(1));
    B.Fixed(0);
    B.Fixed(X.Value);
    B.Fixed(0);
    B.Fixed(Fx(1));
    B.Fixed(Y.Value);
}

static void Translate(Buf &B, uint16_t Handle, int32_t CellsX, int32_t CellsY)
{
    TranslateAt(B, Handle, Number(CellsX), Number(CellsY));
}

static void Rect(Buf &B, uint16_t Handle, RenderMaskOp Mode, int32_t Edge, int32_t W, int32_t H)
{
    B.Header(RenderOpcode::Rect, 4, Handle);
    B.U32((uint8_t)Mode);
    B.Fixed(Fx(Edge));
    B.Fixed(Fx(W));
    B.Fixed(Fx(H));
}

static void Ellipse(Buf &B, uint16_t Handle, RenderMaskOp Mode, int32_t Edge, int32_t Rx, int32_t Ry)
{
    B.Header(RenderOpcode::Ellipse, 4, Handle);
    B.U32((uint8_t)Mode);
    B.Fixed(Fx(Edge));
    B.Fixed(Fx(Rx));
    B.Fixed(Fx(Ry));
}

// One cell, named in panel cells: row in the high byte, column in the low.
static void Point(Buf &B, uint16_t Handle, RenderMaskOp Mode, uint8_t X, uint8_t Y)
{
    B.Header(RenderOpcode::Points, 2, Handle);
    B.U32((uint8_t)Mode);
    B.U32((uint32_t)((uint16_t)Y << 8) | X);
}

static void Fill(Buf &B, uint16_t Handle, uint32_t Colour)
{
    B.Header(RenderOpcode::Fill, 1, Handle);
    B.U32(Colour);
}

static void BlendLinear(Buf &B, uint16_t Handle, uint32_t From, uint32_t To, int32_t Extent)
{
    B.Header(RenderOpcode::BlendLinear, 3, Handle);
    B.U32(From);
    B.U32(To);
    B.Fixed(Fx(Extent));
}

// Puts a hand-written buffer into the render store the way the render service does: create it,
// then write its bytes as one operation.
static void Put(RenderStore &Store, uint8_t Index, const Buf &Body)
{
    RenderStoreRefusalInfo Refusal;
    CHECK(Store.Create(Index, Refusal));
    CHECK(Store.Write(Index, 0, (uint16_t)Body.Len, 0, Body.Data, (uint16_t)Body.Len, Refusal));
}

// ---------------------------------------------------------------------------------------------
// The panel and its map.

// The Christmas rig's wiring: row 0 left-to-right, row 1 right-to-left, and so on.
static uint16_t WireOf(uint8_t X, uint8_t Y, uint8_t W)
{
    return (uint16_t)(Y * W + (Y % 2 == 0 ? X : (uint8_t)(W - 1 - X)));
}

static void InstallSnake(Vysi1Display &Panel, uint16_t *Cells, uint8_t Limit, uint8_t W, uint8_t H)
{
    for (uint8_t Row = 0; Row < H; Row++)
        for (uint8_t Col = 0; Col < W; Col++)
            Cells[Row * W + Col] = WireOf(Col, Row, W);
    CHECK(Panel.InstallMap(Cells, (uint32_t)W * H, Limit, W, H) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(Panel.LedCount, (uint32_t)W * H);
}

static bool StripEquals(const Vysi1Display &A, const Vysi1Display &B)
{
    if (A.LedCount != B.LedCount)
        return false;
    for (uint16_t i = 0; i < A.LedCount; i++)
        if (A.Buffer[i].Red != B.Buffer[i].Red || A.Buffer[i].Green != B.Buffer[i].Green ||
            A.Buffer[i].Blue != B.Buffer[i].Blue || A.Buffer[i].Alpha != B.Buffer[i].Alpha)
            return false;
    return true;
}

static bool StripEqualsCopy(const Vysi1Display &A, const ColourClass *Other)
{
    for (uint16_t i = 0; i < A.LedCount; i++)
        if (A.Buffer[i].Red != Other[i].Red || A.Buffer[i].Green != Other[i].Green ||
            A.Buffer[i].Blue != Other[i].Blue || A.Buffer[i].Alpha != Other[i].Alpha)
            return false;
    return true;
}

static uint32_t LitLeds(const Vysi1Display &D)
{
    uint32_t Lit = 0;
    for (uint16_t i = 0; i < D.LedCount; i++)
        if (D.Buffer[i].Red != 0 || D.Buffer[i].Green != 0 || D.Buffer[i].Blue != 0 || D.Buffer[i].Alpha != 0)
            Lit++;
    return Lit;
}

// One cell's picture and the strip bytes it produced, side by side: what the scanout did is the
// difference between the two halves of the line.
static void DumpCell(const Vysi1Display &D, uint32_t Cell)
{
    const uint16_t Led = D.Layout[Cell];
    const uint8_t *Pixel = D.Rgba() + Cell * 4;
    std::printf("    cell (%u,%u)", (unsigned)(Cell % D.Lw), (unsigned)(Cell / D.Lw));
    if (Led == Vysi1LayoutFile::Unused || Led >= D.LedCount)
        std::printf(" -> no LED      canvas %3u %3u %3u %3u\n", (unsigned)Pixel[0], (unsigned)Pixel[1],
                    (unsigned)Pixel[2], (unsigned)Pixel[3]);
    else
        std::printf(" -> LED %2u  canvas %3u %3u %3u %3u -> strip %3u %3u %3u  (wire GRB %3u %3u %3u; the "
                    "fourth byte %3u is not sent)\n",
                    (unsigned)Led, (unsigned)Pixel[0], (unsigned)Pixel[1], (unsigned)Pixel[2],
                    (unsigned)Pixel[3], (unsigned)D.Buffer[Led].Red, (unsigned)D.Buffer[Led].Green,
                    (unsigned)D.Buffer[Led].Blue, (unsigned)D.Buffer[Led].Green,
                    (unsigned)D.Buffer[Led].Red, (unsigned)D.Buffer[Led].Blue,
                    (unsigned)D.Buffer[Led].Alpha);
}

int main()
{
    Vysi1Volatile VolA, VolB;
    Vysi1Persistent PerA, PerB;
    Vysi1Display Panel(VolA, PerA);
    Vysi1Display Other(VolB, PerB);
    RenderStore &Store = RenderSvc.Store;
    Store.Reset();

    static uint16_t Cells[Vysi1Display::MaxLeds];

    // ---- case 1: a display draws the buffer its index names -------------------------------------
    // The panel is 8x4 cells with the snake wiring, and its layout ceiling is 255 so a full
    // Brightness is the identity: the scanout is then the only thing between canvas and strip.
    InstallSnake(Panel, Cells, 255, PanelW, PanelH);
    InstallSnake(Other, Cells, 255, PanelW, PanelH);
    VolA.Brightness = 100;
    VolB.Brightness = 100;
    PerA.Offset = IdentityAffine23();
    PerB.Offset = IdentityAffine23();

    Buf Left, Right;
    Translate(Left, 16, 2, 2); // a 4x4 red patch over cells 0..3
    Rect(Left, 32, RenderMaskOp::Replace, 0, 4, 4);
    Fill(Left, 48, Rgba(200, 0, 0, 255));
    Translate(Right, 16, 6, 2); // and a green one over cells 4..7
    Rect(Right, 32, RenderMaskOp::Replace, 0, 4, 4);
    Fill(Right, 48, Rgba(0, 200, 0, 255));
    Put(Store, 0, Left);
    Put(Store, 1, Right);

    PerA.RenderBuffer = 0;
    CHECK(Panel.Render() == Vysi1Show::Drawn);
    CHECK_EQ(Panel.Buffer[WireOf(0, 0, PanelW)].Red, 200); // the left patch, through the snake
    CHECK_EQ(Panel.Buffer[WireOf(7, 0, PanelW)].Red, 0);
    CHECK_EQ(Panel.Buffer[WireOf(7, 0, PanelW)].Green, 0);
    const uint8_t LeftRed = Panel.Buffer[WireOf(0, 0, PanelW)].Red;
    PerA.RenderBuffer = 1;
    CHECK(Panel.Render() == Vysi1Show::Drawn);
    CHECK_EQ(Panel.Buffer[WireOf(0, 0, PanelW)].Red, 0);   // the right patch: the index chose it
    CHECK_EQ(Panel.Buffer[WireOf(7, 3, PanelW)].Green, 200);
    CHECK_EQ(LitLeds(Panel), 16u); // half the panel each time
    std::printf("buffer 0 -> left patch (LED %u red %u), buffer 1 -> right patch (LED %u green %u)\n",
                (unsigned)WireOf(0, 0, PanelW), (unsigned)LeftRed,
                (unsigned)WireOf(7, 3, PanelW), (unsigned)Panel.Buffer[WireOf(7, 3, PanelW)].Green);

    // An index that names no allocated buffer draws nothing either, and is not an error.
    PerA.RenderBuffer = 2;
    CHECK(Panel.Render() == Vysi1Show::Nothing);
    CHECK_EQ(LitLeds(Panel), 0u);

    // ---- case 2: index -1 draws nothing and is not an error -------------------------------------
    PerA.RenderBuffer = 0;
    CHECK(Panel.Render() == Vysi1Show::Drawn);
    CHECK(Panel.LastShow != Vysi1Show::SizeRefused && Panel.LastShow != Vysi1Show::DecodeRefused);
    PerA.RenderBuffer = -1;
    CHECK(Panel.Render() == Vysi1Show::Nothing);
    CHECK_EQ(LitLeds(Panel), 0u); // the frame is written (black), the picture is gone
    std::printf("index -1: %s, %u lit LED(s), strip written black\n",
                Vysi1ShowName(Panel.LastShow), (unsigned)LitLeds(Panel));
    CHECK(std::strcmp(Vysi1ShowName(Vysi1Show::Nothing), "nothing to draw (not an error)") == 0);

    // ---- case 3: a buffer whose size disagrees with the layout is refused by name ---------------
    // `Other` becomes a 2x2 panel, so its canvas and its pixel count are a REAL buffer of a size
    // this layout is not - which is the shape of the mistake the refusal exists for.
    uint16_t Tiny[4] = {0, 1, 2, 3};
    CHECK(Other.InstallMap(Tiny, 4, 255, 2, 2) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(Other.Pixels(), 4u);
    static ColourClass Before[Vysi1Display::MaxLeds];
    for (uint16_t i = 0; i < Panel.LedCount; i++)
        Before[i] = Panel.Buffer[i];
    CHECK(Panel.Scanout(Other.Rgba(), Other.Pixels()) == Vysi1Show::SizeRefused);
    CHECK(Panel.Scanout(Panel.Rgba(), Panel.Pixels() - 1) == Vysi1Show::SizeRefused);
    CHECK(Panel.Scanout(nullptr, Panel.Pixels()) == Vysi1Show::SizeRefused);
    CHECK(StripEqualsCopy(Panel, Before)); // refused: nothing scaled, nothing clipped, nothing written
    std::printf("a %u-pixel canvas on a %ux%u layout: %s (strip untouched)\n",
                (unsigned)Other.Pixels(), (unsigned)Panel.Lw, (unsigned)Panel.Lh,
                Vysi1ShowName(Vysi1Show::SizeRefused));
    CHECK(std::strcmp(Vysi1ShowName(Vysi1Show::SizeRefused),
                      "the canvas is not the layout's pixel count") == 0);
    // ... and a frame through the display's own path is never refused for its size: the canvas it
    // draws into is the layout's own.
    PerA.RenderBuffer = 0;
    CHECK(Panel.Render() == Vysi1Show::Drawn);

    // ---- case 4: Offset is the transform a stack begins at --------------------------------------
    // `Other` back to 8x8: a 2x2 patch at the origin, and the display's Offset rotated a quarter
    // turn about the panel's centre. The buffer does not change; the picture turns.
    InstallSnake(Other, Cells, 255, 8, 8);
    Buf Corner;
    Rect(Corner, 16, RenderMaskOp::Replace, 0, 2, 2);
    Fill(Corner, 32, Rgba(200, 0, 0, 255));
    Put(Store, 2, Corner);
    PerB.RenderBuffer = 2;
    CHECK(Other.Render() == Vysi1Show::Drawn);
    CHECK_EQ(Other.Buffer[WireOf(0, 0, 8)].Red, 200); // the origin cell, upright
    CHECK_EQ(LitLeds(Other), 1u);
    Other.Per.Offset = Matrix<2, 3>();
    // x' = 4 - (y - 4), y' = 4 + (x - 4): cell (0,0) centre (0.5,0.5) lands on (7.5,0.5).
    Other.Per.Offset(0, 0) = Number(0);
    Other.Per.Offset(0, 1) = Number(-1);
    Other.Per.Offset(0, 2) = Number(8);
    Other.Per.Offset(1, 0) = Number(1);
    Other.Per.Offset(1, 1) = Number(0);
    Other.Per.Offset(1, 2) = Number(0);
    CHECK(Other.Render() == Vysi1Show::Drawn);
    CHECK_EQ(Other.Buffer[WireOf(7, 0, 8)].Red, 200); // the picture is now in the top-right cell
    CHECK_EQ(Other.Buffer[WireOf(0, 0, 8)].Red, 0);
    CHECK_EQ(LitLeds(Other), 1u);
    std::printf("Offset identity: cell (0,0) lit; rotated a quarter turn: cell (7,0) lit\n");

    // ResetTransform returns to Offset, not to the identity: with Offset two cells down, a patch
    // placed after a Transform is at (2,2) and the one after ResetTransform is at (0,2) - the
    // Offset, where every execution begins.
    Buf ResetPic;
    TranslateAt(ResetPic, 16, N(2.5), N(0)); // 2.5 cells right: a 1x1 patch lands on one cell
    Rect(ResetPic, 32, RenderMaskOp::Replace, 0, 1, 1);
    ResetPic.Header(RenderOpcode::ResetTransform, 0, 48);
    Rect(ResetPic, 64, RenderMaskOp::Add, 0, 1, 1);
    Fill(ResetPic, 80, Rgba(0, 0, 200, 255));
    Put(Store, 3, ResetPic);
    PerB.RenderBuffer = 3;
    Other.Per.Offset = IdentityAffine23();
    Other.Per.Offset(1, 2) = N(2.5); // Offset: 2.5 cells down, so a 1x1 patch lands on one cell
    CHECK(Other.Render() == Vysi1Show::Drawn);
    CHECK_EQ(Other.Buffer[WireOf(2, 2, 8)].Red, 0);   // after the Transform (Offset + 2.5 right)
    CHECK_EQ(Other.Buffer[WireOf(2, 2, 8)].Blue, 200);
    CHECK_EQ(Other.Buffer[WireOf(0, 2, 8)].Blue, 200); // after ResetTransform (back at Offset)
    CHECK_EQ(Other.Buffer[WireOf(2, 0, 8)].Blue, 0);   // the identity is not where a stack starts
    CHECK_EQ(LitLeds(Other), 2u);
    std::printf("ResetTransform: patch at (2,2) and the reset one at (0,2), not at (2,0)\n");

    // ---- case 5: the scanout arithmetic, channel for channel ------------------------------------
    // The panel is 8x4 with a 255 ceiling and Brightness 100 %, so the scanout's scale is the
    // identity and what the canvas holds is what the strip is written. The strip is THREE-channel:
    // the fourth byte is not transmitted, so a neutral colour must survive as three equal channels
    // instead of being split into a white level (which nothing sends) and black.
    //
    // The four pixels are the card's: a neutral white, a neutral grey, a pure-ish blue, and a
    // half-transparent red - the last one pinning the alpha rule, which is unchanged: compositing
    // over black halves each channel.
    struct ScanoutCase
    {
        const char *Name;
        uint8_t Pixel[4];
        uint8_t Strip[3];
    };
    static const ScanoutCase Arithmetic[] = {
        {"white 255,255,255", {255, 255, 255, 255}, {255, 255, 255}},
        {"grey 128,128,128", {128, 128, 128, 255}, {128, 128, 128}},
        {"blue 40,100,255", {40, 100, 255, 255}, {40, 100, 255}},
        {"half-transparent red 255,0,0,128", {255, 0, 0, 128}, {128, 0, 0}},
    };
    for (const ScanoutCase &Case : Arithmetic)
    {
        memset(Panel.Rgba(), 0, Panel.Pixels() * 4); // black: only cell (0,0) carries the pixel
        memcpy(Panel.Rgba(), Case.Pixel, 4);
        CHECK(Panel.Scanout(Panel.Rgba(), Panel.Pixels()) == Vysi1Show::Drawn);
        const ColourClass &Out = Panel.Buffer[WireOf(0, 0, PanelW)];
        CHECK_EQ(Out.Red, Case.Strip[0]);
        CHECK_EQ(Out.Green, Case.Strip[1]);
        CHECK_EQ(Out.Blue, Case.Strip[2]);
        CHECK_EQ(Out.Alpha, 0); // no fourth channel goes on the wire
        CHECK_EQ(Panel.Rgba()[0], Case.Pixel[0]); // the canvas is the input: untouched
        CHECK_EQ(Panel.Rgba()[3], Case.Pixel[3]);
        CHECK_EQ(Panel.Buffer[WireOf(1, 0, PanelW)].Red, 0); // its neighbour was black
        CHECK_EQ(Panel.Buffer[WireOf(1, 0, PanelW)].Green, 0);
        CHECK_EQ(Panel.Buffer[WireOf(1, 0, PanelW)].Blue, 0);
        std::printf("%-32s canvas %3u %3u %3u %3u -> strip %3u %3u %3u (fourth byte %u, not sent)\n",
                    Case.Name, (unsigned)Case.Pixel[0], (unsigned)Case.Pixel[1],
                    (unsigned)Case.Pixel[2], (unsigned)Case.Pixel[3], (unsigned)Out.Red,
                    (unsigned)Out.Green, (unsigned)Out.Blue, (unsigned)Out.Alpha);
    }

    // ---- case 6: brightness scales the strip's channels and not the buffer ----------------------
    // A colour with all three channels lit, so a channel the old RGBW split would have moved into
    // the white component is visible in the arithmetic: (200,120,60) stays (200,120,60) at 100 %.
    Buf Tone;
    Fill(Tone, 16, Rgba(200, 120, 60, 255));
    Put(Store, 3, Tone); // (buffer 3 was the ResetTransform buffer, on the other panel)
    PerA.RenderBuffer = 3;
    VolA.Brightness = 100;
    CHECK(Panel.Render() == Vysi1Show::Drawn);
    const uint32_t Led0 = WireOf(0, 0, PanelW);
    CHECK_EQ(Panel.Buffer[Led0].Red, 200);
    CHECK_EQ(Panel.Buffer[Led0].Green, 120);
    CHECK_EQ(Panel.Buffer[Led0].Blue, 60);
    CHECK_EQ(Panel.Buffer[Led0].Alpha, 0); // no white channel to carry
    static uint8_t CanvasCopy[Vysi1Display::MaxLeds * 4];
    memcpy(CanvasCopy, Panel.Rgba(), Panel.Pixels() * 4);
    static uint8_t Body[RenderMaxBytes];
    const uint16_t BodyLen = Store.Length(3);
    memcpy(Body, Store.Buffer(3), BodyLen);

    VolA.Brightness = 50;
    CHECK(Panel.Render() == Vysi1Show::Drawn);
    CHECK_EQ(Panel.Buffer[Led0].Red, 100);  // half of 200
    CHECK_EQ(Panel.Buffer[Led0].Green, 60); // half of 120
    CHECK_EQ(Panel.Buffer[Led0].Blue, 30);  // half of 60
    CHECK_EQ(Panel.Buffer[Led0].Alpha, 0);
    CHECK(memcmp(CanvasCopy, Panel.Rgba(), Panel.Pixels() * 4) == 0); // the picture itself is untouched
    CHECK_EQ(Store.Length(3), BodyLen);                           // ... and so is the buffer
    CHECK(memcmp(Body, Store.Buffer(3), BodyLen) == 0);
    std::printf("brightness 100 -> strip 200 120  60; 50 -> strip %u %u %u; canvas and buffer unchanged\n",
                (unsigned)Panel.Buffer[Led0].Red, (unsigned)Panel.Buffer[Led0].Green,
                (unsigned)Panel.Buffer[Led0].Blue);
    VolA.Brightness = 100;

    // ---- case 7: a missing LED in the layout is left alone --------------------------------------
    // A 4x2 panel whose cells 1 and 5 drive no LED. White fills the whole canvas, so a dark LED
    // there can only be the map's 0xFFFF being respected.
    uint16_t Gap[8] = {0, Vysi1LayoutFile::Unused, 2, 3, 4, Vysi1LayoutFile::Unused, 6, 7};
    CHECK(Other.InstallMap(Gap, 8, 255, 4, 2) == Vysi1LayoutFile::Result::Ok);
    CHECK_EQ(Other.LedCount, 8);
    Other.Per.Offset = IdentityAffine23();
    PerB.RenderBuffer = 0; // `Left`, the 4x4 red patch - not the whole panel; use a fill instead
    Buf White;
    Fill(White, 16, Rgba(255, 255, 255, 255));
    Put(Store, 0, White);
    CHECK(Other.Render() == Vysi1Show::Drawn);
    CHECK_EQ(Other.Rgba()[0 * 4 + 0], 255); // the canvas is white everywhere...
    CHECK_EQ(Other.Rgba()[1 * 4 + 0], 255); // ... including the cell whose LED is missing
    CHECK_EQ(Other.Rgba()[1 * 4 + 3], 255);
    CHECK_EQ(Other.Buffer[0].Red, 255);   // white keeps all three channels: nothing is subtracted
    CHECK_EQ(Other.Buffer[0].Green, 255);
    CHECK_EQ(Other.Buffer[0].Blue, 255);
    CHECK_EQ(Other.Buffer[0].Alpha, 0);     // ... and no fourth channel is produced
    CHECK_EQ(Other.Buffer[1].Alpha, 0);     // LED 1 is named by no cell: untouched
    CHECK_EQ(Other.Buffer[1].Red, 0);
    CHECK_EQ(Other.Buffer[5].Alpha, 0);     // ... and so is LED 5
    CHECK_EQ(LitLeds(Other), 6u);           // the six LEDs the map does name
    std::printf("missing LEDs: cells (1,0) and (1,1) are white, LEDs 1 and 5 stay black, %u lit\n",
                (unsigned)LitLeds(Other));

    // ---- the picture: a shape, a gradient and a mask, dumped -----------------------------------
    // The 8x4 panel again, at full brightness and a 255 ceiling, so what the dump shows is the
    // scanout itself: a dark grey background, an ellipse with a one-cell graded edge, a ramp from
    // a red to white inside it, and one white cell placed by a Points mask.
    InstallSnake(Panel, Cells, 255, PanelW, PanelH);
    PerA.Offset = IdentityAffine23();
    VolA.Brightness = 100;
    Buf Picture;
    Fill(Picture, 16, Rgba(30, 30, 30, 255));                  // the background, no mask
    Translate(Picture, 32, 4, 2);                              // the shape sits centre-right
    Ellipse(Picture, 48, RenderMaskOp::Replace, 1, 3, 2);      // the shape: edge ramps over 1 cell
    BlendLinear(Picture, 64, Rgba(255, 60, 60, 255),           // the gradient: red -> white
                Rgba(255, 255, 255, 255), 6);
    Point(Picture, 80, RenderMaskOp::Replace, 3, 1);           // the mask: one cell only
    Fill(Picture, 96, Rgba(255, 255, 255, 255));               // ... and a white sparkle there
    Put(Store, 1, Picture);
    PerA.RenderBuffer = 1;
    CHECK(Panel.Render() == Vysi1Show::Drawn);

    std::printf("  picture: 8x4, Brightness 100 %%, layout limit 255 -> scanout is the identity\n");
    std::printf("  canvas = RGBA8888 (rows packed), strip = R G B (a fourth byte exists and is not sent),\n");
    std::printf("  wire = the driver's GRB order\n");
    for (uint32_t Cell = 0; Cell < Panel.Pixels(); Cell++)
        DumpCell(Panel, Cell);

    // The arithmetic is visible in the numbers, not just in the printout: the background's grey
    // arrives as three equal channels (it used to leave them empty and put a white level in a
    // fourth one), and the sparkle is pure white on all three.
    CHECK_EQ(Panel.Rgba()[(0 * PanelW + 0) * 4 + 0], 30); // the background's canvas pixel is grey
    CHECK_EQ(Panel.Buffer[WireOf(0, 0, PanelW)].Red, 30);   // ... and the strip carries it
    CHECK_EQ(Panel.Buffer[WireOf(0, 0, PanelW)].Green, 30);
    CHECK_EQ(Panel.Buffer[WireOf(0, 0, PanelW)].Blue, 30);
    CHECK_EQ(Panel.Buffer[WireOf(0, 0, PanelW)].Alpha, 0);  // the fourth byte is not transmitted
    CHECK_EQ(Panel.Buffer[WireOf(3, 1, PanelW)].Red, 255);  // the sparkle
    CHECK_EQ(Panel.Buffer[WireOf(3, 1, PanelW)].Green, 255);
    CHECK_EQ(Panel.Buffer[WireOf(3, 1, PanelW)].Blue, 255);
    // Inside the ellipse the ramp's near end is opaque, so all three channels reach the strip as
    // the canvas holds them - nothing is moved into a white channel.
    CHECK(Panel.Rgba()[(2 * PanelW + 4) * 4 + 1] > 60); // green in the canvas
    CHECK_EQ(Panel.Buffer[WireOf(4, 2, PanelW)].Green, Panel.Rgba()[(2 * PanelW + 4) * 4 + 1]);
    CHECK(Panel.Buffer[WireOf(4, 2, PanelW)].Red > 100); // its red stays

    // ---- case 8: the same buffer drawn twice writes the same bytes ------------------------------
    static ColourClass First[Vysi1Display::MaxLeds];
    for (uint16_t i = 0; i < Panel.LedCount; i++)
        First[i] = Panel.Buffer[i];
    CHECK(Panel.Render() == Vysi1Show::Drawn);
    CHECK(StripEqualsCopy(Panel, First));
    CHECK(Panel.Render() == Vysi1Show::Drawn);
    CHECK(StripEqualsCopy(Panel, First));
    // ... and a second panel of the same layout draws it the same, through its own canvas.
    InstallSnake(Other, Cells, 255, PanelW, PanelH);
    Other.Per.Offset = IdentityAffine23();
    VolB.Brightness = 100;
    PerB.RenderBuffer = 1;
    CHECK(Other.Render() == Vysi1Show::Drawn);
    CHECK(StripEquals(Panel, Other));
    std::printf("the same buffer three times, and on a second panel: %u LEDs, identical bytes\n",
                (unsigned)Panel.LedCount);

    std::printf("%s: %d checks, %d failure(s)\n", failures ? "FAILED" : "ok", checks, failures);
    return failures ? 1 : 0;
}
