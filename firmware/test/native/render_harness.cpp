// The render harness: a buffer on disk becomes a picture on disk, with no display and no device.
//
//	render_harness <buffer-file> [width] [height]
//	render_harness --write-demo <buffer-file>
//
// It loads the buffer, executes it, writes the RGBA result as a PPM (P6, 8-bit, alpha composited
// over black) beside the buffer - same name, .ppm - and prints the sha256 of the RGBA bytes on
// stdout, so two runs of the same buffer can be compared without looking at anything.
//
// A buffer the decoder refuses is printed with the refusal's own message and the exit code is 1:
// the picture is not written, because a refused buffer is never executed.

#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "Render/RenderRun.h"
#include "Render/RenderExport.h"
#include "Render/RenderSha256.h"

// Ceilings of this harness, not of the renderer: a panel of 64x64 cells covers any layout the
// display blocks can address today, and a buffer can never exceed RenderMaxBytes.
static const uint16_t MaxPanel = 64;
static uint8_t SourceBytes[RenderMaxBytes];
static uint8_t Rgba[MaxPanel * MaxPanel * 4];
static uint8_t Coverage[MaxPanel * MaxPanel];
static char Ppm[RenderPpmSize(MaxPanel, MaxPanel)];
static RenderHandleEntry Entries[RenderMaxBytes / 4];

// A buffer written out by hand, one instruction at a time: the format's four-byte header, the
// operand words in little endian, and nothing else.
struct DemoWriter
{
	uint8_t *Data;
	uint32_t Len = 0;

	void U8(uint8_t Value) { Data[Len++] = Value; }
	void U16(uint16_t Value)
	{
		Data[Len++] = (uint8_t)(Value & 0xFF);
		Data[Len++] = (uint8_t)(Value >> 8);
	}
	void U32(uint32_t Value)
	{
		for (uint8_t I = 0; I < 4; ++I)
			Data[Len++] = (uint8_t)((Value >> (8 * I)) & 0xFF);
	}
	void Header(uint8_t Opcode, uint8_t Words, uint16_t Handle)
	{
		U8(Opcode);
		U8(Words);
		U16(Handle);
	}
	void Fixed(int32_t Raw) { U32((uint32_t)Raw); }
};

static int32_t Fx(int32_t Whole)
{
	return Whole << 16;
}

// The demo picture, authored as bytes: a translated, quarter-turned rectangle with a soft edge,
// a clip that keeps the left half of it, an opaque fill through the mask, and a two-colour ramp
// across the panel. It exercises every opcode this phase implements.
static uint32_t WriteDemo(uint8_t *Out)
{
	DemoWriter W;
	W.Data = Out;
	// 16: Transform - move the origin to the panel's centre.
	W.Header(0x01, 6, 16);
	W.Fixed(Fx(1));
	W.Fixed(0);
	W.Fixed(Fx(8));
	W.Fixed(0);
	W.Fixed(Fx(1));
	W.Fixed(Fx(8));
	// 32: Transform - a quarter turn, composed onto the first (post-multiplied).
	W.Header(0x01, 6, 32);
	W.Fixed(0);
	W.Fixed(Fx(-1));
	W.Fixed(0);
	W.Fixed(Fx(1));
	W.Fixed(0);
	W.Fixed(0);
	// 48: Rect - 12x12 cells with a 2-cell edge, replacing the mask ("included everywhere"
	// before it, so Replace is the whole picture's shape).
	W.Header(0x11, 4, 48);
	W.Fixed(0);      // mode Replace
	W.Fixed(Fx(2));  // edge
	W.Fixed(Fx(12)); // w
	W.Fixed(Fx(12)); // h
	// 64: Transform - back to the panel's own origin for the clip below.
	W.Header(0x02, 0, 64);
	// 80: Transform - a clip whose right edge is the panel's middle.
	W.Header(0x01, 6, 80);
	W.Fixed(Fx(1));
	W.Fixed(0);
	W.Fixed(0);
	W.Fixed(0);
	W.Fixed(Fx(1));
	W.Fixed(Fx(8));
	// 96: Rect - Intersect with the left 8 columns: the clip.
	W.Header(0x11, 4, 96);
	W.Fixed(4);      // mode Intersect
	W.Fixed(0);      // edge
	W.Fixed(Fx(16)); // w
	W.Fixed(Fx(16)); // h
	// 112: Transform - the ramp's origin at the panel's top-left corner.
	W.Header(0x02, 0, 112);
	// 128: BlendLinear - red to green across 16 cells, along the transform's +x.
	W.Header(0x21, 3, 128);
	W.U32(0xFF0000FFu); // A: red, opaque
	W.U32(0xFF00FF00u); // B: green, opaque
	W.Fixed(Fx(16));    // extent
	return W.Len;
}

// The masking picture, authored as bytes: a rectangle with an Outline border, the doc's ring
// recipe (Ellipse Cut then Ellipse Outline Add), a Points glyph and a Noise sprinkle over the lot.
// It is the buffer the card renders and looks at, and its shape is what the handoff describes:
//
//	rows 0..8, columns 0..8   a 2-cell red border (the 8x8 rect's Outline), hollow from 1..6
//	rows 8..15, columns 8..15 an orange ring: a radius-4 disc, a radius-2.5 Cut, and the Outline
//	                          band around the cut - so a hole of radius 2 in its middle
//	rows 10..12, columns 1..3 a five-cell azure plus, named cell by cell (Points)
//	everywhere                a translucent white grain over about a fifth of the cells (Noise)
static uint32_t WriteMasks(uint8_t *Out)
{
	DemoWriter W;
	W.Data = Out;
	// 16: Transform - the border's rectangle is centred on cell (4, 4).
	W.Header(0x01, 6, 16);
	W.Fixed(Fx(1));
	W.Fixed(0);
	W.Fixed(Fx(4));
	W.Fixed(0);
	W.Fixed(Fx(1));
	W.Fixed(Fx(4));
	// 32: Rect - 8x8, hard edged, replacing the mask.
	W.Header(0x11, 4, 32);
	W.Fixed(0);      // mode Replace
	W.Fixed(0);      // edge
	W.Fixed(Fx(8));  // w
	W.Fixed(Fx(8));  // h
	// 48: Outline - the same rectangle's boundary at width 2, so a 2-cell band either side of it.
	W.Header(0x14, 2, 48);
	W.Fixed(0);      // mode Replace: the band alone, so the interior is a hole
	W.Fixed(Fx(2));  // width
	// 64: Fill - the border, opaque red.
	W.Header(0x20, 1, 64);
	W.U32(0xFF0000FFu);
	// 72: ResetTransform, then the ring's own centre at cell (12, 12).
	W.Header(0x02, 0, 72);
	W.Header(0x01, 6, 80);
	W.Fixed(Fx(1));
	W.Fixed(0);
	W.Fixed(Fx(12));
	W.Fixed(0);
	W.Fixed(Fx(1));
	W.Fixed(Fx(12));
	// 96: Ellipse - a disc of radius 4, replacing the mask.
	W.Header(0x12, 4, 96);
	W.Fixed(0);      // mode Replace
	W.Fixed(0);      // edge
	W.Fixed(Fx(4));  // rx
	W.Fixed(Fx(4));  // ry
	// 112: Ellipse - a smaller one, radius 2.5, Cut out of it: an annulus. It also leaves the
	// smaller ellipse as the last shape, which is what the Outline below reads.
	W.Header(0x12, 4, 112);
	W.Fixed(2);       // mode Cut
	W.Fixed(0);       // edge
	W.Fixed(Fx(5) / 2); // rx 2.5
	W.Fixed(Fx(5) / 2); // ry 2.5
	// 128: Outline - that smaller ellipse's boundary at width 1, added back: the ring's wall
	// becomes two cells thick and its hole is the radius the cut left.
	W.Header(0x14, 2, 128);
	W.Fixed(1);       // mode Add
	W.Fixed(Fx(1));   // width
	// 136: Fill - the ring, opaque orange.
	W.Header(0x20, 1, 136);
	W.U32(0xFF00A5FFu);
	// 144: ResetMask, then the glyph: five named cells in the panel's own coordinates.
	W.Header(0x10, 0, 144);
	W.Header(0x15, 6, 152); // mode + five cells
	W.Fixed(0);             // mode Replace
	W.U32(0x000A02u);       // row 10, column 2
	W.U32(0x000B02u);       // row 11, column 2
	W.U32(0x000C02u);       // row 12, column 2
	W.U32(0x000B01u);       // row 11, column 1
	W.U32(0x000B03u);       // row 11, column 3
	// 176: Fill - the glyph, opaque azure.
	W.Header(0x20, 1, 176);
	W.U32(0xFFFF8000u);
	// 184: ResetMask, then the sprinkle: white noise, seed 3, over a fifth of the panel.
	W.Header(0x10, 0, 184);
	W.Header(0x16, 4, 192);
	W.Fixed(0);   // mode Replace
	W.Fixed(0);   // kind White
	W.U32(3);     // seed
	W.Fixed(Fx(205));
	// 212: Fill - a translucent white over the grain's cells, so the picture reads as sprinkled
	// rather than as a second pattern of holes.
	W.Header(0x20, 1, 212);
	W.U32(0x80FFFFFFu);
	return W.Len;
}

// The splitters picture, authored as bytes: a DualParabola lens with an open Curve over it, which
// is the pair of curved masks the render stack gained last (0x18 Parabola, 0x19 DualParabola,
// 0x1A Curve, 0x00 Nop). It is the buffer the card renders and looks at:
//
//	rows 0..8                 the lens between y = (x -/+ 6)^2 / 4 - the panel's whole upper half,
//	                          with the two curves dipping to the centre line at x = 2 and x = 14
//	rows 4..15, its own arc   an open quadratic chain from (-8, 6) through the control point
//	                          (0, -8) to (8, 6), filled on its left of travel: the rows below it
//	both                      a Nop in the middle of the buffer, which changes nothing
static uint32_t WriteSplitters(uint8_t *Out)
{
	DemoWriter W;
	W.Data = Out;
	// 16: Transform - the frame's origin at the panel's centre.
	W.Header(0x01, 6, 16);
	W.Fixed(Fx(1));
	W.Fixed(0);
	W.Fixed(Fx(8));
	W.Fixed(0);
	W.Fixed(Fx(1));
	W.Fixed(Fx(8));
	// 32: DualParabola - y = x^2/4 twice, apexes eight cells either side, covering the lens between.
	W.Header(0x19, 4, 32);
	W.Fixed(0);        // mode Replace
	W.Fixed(Fx(1));    // edge
	W.Fixed(Fx(1) / 4); // k
	W.Fixed(Fx(16));   // separation
	// 48: Fill - the lens, translucent blue.
	W.Header(0x20, 1, 48);
	W.U32(0xC0FF0000u);
	// 56: Nop - the reserved slot, in the middle of the buffer.
	W.Header(0x00, 0, 56);
	// 64: Curve - from the bottom-left, through the control point below the centre, to the
	// bottom-right. (x, y, kind) per point.
	W.Header(0x1A, 2 + 3 * 3, 64);
	W.Fixed(0);         // mode Replace
	W.Fixed(Fx(1));     // edge
	W.Fixed(Fx(-8));
	W.Fixed(Fx(6));
	W.Fixed(0);
	W.Fixed(0);
	W.Fixed(Fx(-8));
	W.Fixed(1);         // kind = 1: a control point for the segment that follows
	W.Fixed(Fx(8));
	W.Fixed(Fx(6));
	W.Fixed(0);
	// 88: Fill - the chain's own side (the rows below it), translucent green.
	W.Header(0x20, 1, 88);
	W.U32(0xC000FF00u);
	return W.Len;
}

static bool ReadFile(const char *Path, uint32_t &OutLen)
{
	FILE *File = std::fopen(Path, "rb");
	if (File == nullptr)
	{
		std::printf("render_harness: cannot open %s\n", Path);
		return false;
	}
	OutLen = (uint32_t)std::fread(SourceBytes, 1, RenderMaxBytes, File);
	const bool TooLong = !std::feof(File);
	std::fclose(File);
	if (TooLong)
	{
		std::printf("render_harness: %s is larger than RenderMaxBytes (%d)\n", Path, RenderMaxBytes);
		return false;
	}
	return true;
}

// The PPM's path: the buffer's own name with .ppm in place of its extension.
static void PpmPath(const char *BufferPath, char *Out, uint32_t Cap)
{
	uint32_t Len = (uint32_t)std::strlen(BufferPath);
	uint32_t Dot = Len;
	for (uint32_t I = Len; I > 0; --I)
	{
		if (BufferPath[I - 1] == '.')
		{
			Dot = I - 1;
			break;
		}
		if (BufferPath[I - 1] == '/')
			break;
	}
	if (Dot + 4 >= Cap)
		Dot = Len;
	for (uint32_t I = 0; I < Dot && I + 1 < Cap; ++I)
		Out[I] = BufferPath[I];
	uint32_t At = Dot < Cap ? Dot : Cap - 1;
	const char *Suffix = ".ppm";
	for (uint32_t I = 0; Suffix[I] != '\0' && At + 1 < Cap; ++I)
		Out[At++] = Suffix[I];
	Out[At] = '\0';
}

int main(int Argc, char **Argv)
{
	if (Argc == 3 && (std::strcmp(Argv[1], "--write-demo") == 0 ||
					  std::strcmp(Argv[1], "--write-masks") == 0 ||
					  std::strcmp(Argv[1], "--write-splitters") == 0))
	{
		uint32_t Len = 0;
		if (std::strcmp(Argv[1], "--write-masks") == 0)
			Len = WriteMasks(SourceBytes);
		else if (std::strcmp(Argv[1], "--write-splitters") == 0)
			Len = WriteSplitters(SourceBytes);
		else
			Len = WriteDemo(SourceBytes);
		FILE *File = std::fopen(Argv[2], "wb");
		if (File == nullptr)
		{
			std::printf("render_harness: cannot write %s\n", Argv[2]);
			return 1;
		}
		const size_t Written = std::fwrite(SourceBytes, 1, Len, File);
		std::fclose(File);
		if (Written != Len)
		{
			std::printf("render_harness: short write to %s\n", Argv[2]);
			return 1;
		}
		std::printf("wrote %s (%u bytes)\n", Argv[2], (unsigned)Len);
		return 0;
	}

	if (Argc < 2 || Argc > 4)
	{
		std::printf("usage: render_harness <buffer-file> [width] [height]\n"
					"       render_harness --write-demo <buffer-file>\n"
					"       render_harness --write-masks <buffer-file>\n"
					"       render_harness --write-splitters <buffer-file>\n");
		return 2;
	}

	uint16_t Width = 16;
	uint16_t Height = 16;
	if (Argc >= 3)
		Width = (uint16_t)std::atoi(Argv[2]);
	if (Argc >= 4)
		Height = (uint16_t)std::atoi(Argv[3]);
	if (Width == 0 || Height == 0 || Width > MaxPanel || Height > MaxPanel)
	{
		std::printf("render_harness: the panel must be 1..%u cells and at most %u wide\n",
					(unsigned)MaxPanel, (unsigned)MaxPanel);
		return 2;
	}

	uint32_t Length = 0;
	if (!ReadFile(Argv[1], Length))
		return 1;

	RenderTable Table;
	RenderRefusalInfo Refusal;
	if (!RenderRun(SourceBytes, Length, Length, Width, Height, RenderAffineIdentity(), Entries,
				   (uint16_t)(sizeof(Entries) / sizeof(Entries[0])), Rgba, Coverage, Table, Refusal))
	{
		char Text[192];
		RenderRefusalText(Refusal, Text, sizeof(Text));
		std::printf("%s\n", Text);
		return 1;
	}

	char Hash[65];
	RenderSha256Hex(Rgba, (uint32_t)Width * Height * 4, Hash);
	char OutPath[512];
	PpmPath(Argv[1], OutPath, sizeof(OutPath));
	const uint32_t PpmBytes = RenderWritePpm(Rgba, Width, Height, Ppm, sizeof(Ppm));
	FILE *File = std::fopen(OutPath, "wb");
	if (File == nullptr)
	{
		std::printf("render_harness: cannot write %s\n", OutPath);
		return 1;
	}
	const size_t Written = std::fwrite(Ppm, 1, PpmBytes, File);
	std::fclose(File);
	if (Written != PpmBytes)
	{
		std::printf("render_harness: short write to %s\n", OutPath);
		return 1;
	}

	std::printf("buffer %s (%u bytes, %u instructions)\n", Argv[1], (unsigned)Length,
				(unsigned)Table.Count);
	std::printf("panel %ux%u\n", (unsigned)Width, (unsigned)Height);
	std::printf("sha256 %s\n", Hash);
	std::printf("ppm %s (%u bytes)\n", OutPath, (unsigned)PpmBytes);
	return 0;
}
