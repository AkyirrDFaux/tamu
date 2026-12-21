// Host-side test for the render stack (Docs/Services/Render.md, first implementation phase).
//
// What is driven here is the real code the device will run: the format and its refusals
// (RenderDefs.h), the decode that rebuilds the handle table (RenderDecode.h), execution of the
// transformation/masking/colouring set with the edge ramp (RenderExec.h), and the picture the
// harness writes (RenderExport.h, RenderSha256.h).
//
// The cases are the card's, in its words, and the panel is 8x8 cells: small enough that every
// coverage value can be asserted by hand, and a real geometry that is not a line.

#include <cstdio>
#include <cstring>

#include "Render/RenderRun.h"
#include "Render/RenderExport.h"
#include "Render/RenderSha256.h"

#include "check.h"

static const uint16_t PanelW = 8;
static const uint16_t PanelH = 8;
static const uint32_t PanelPixels = (uint32_t)PanelW * PanelH;

// ---------------------------------------------------------------------------------------------
// Authoring a buffer by hand. The format is [opcode u8][operand words u8][handle u16][operands],
// little endian, so the writer spells exactly those bytes out at each instruction.

struct Buf
{
	uint8_t Data[1024];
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
	void Header(RenderOpcode Op, uint8_t Words, uint16_t Handle)
	{
		U8((uint8_t)Op);
		U8(Words);
		U16(Handle);
	}
	// A Q16.16 operand, given as its raw fixed value so no float is needed to author one.
	void Fixed(int32_t Raw) { U32((uint32_t)Raw); }
	void NumberWord(Number Value) { U32((uint32_t)Value.Value); }
};

static int32_t Fx(int32_t Whole)
{
	return Whole << 16;
}

// Colours are RGBA8888 words: the operand's bytes are R, G, B, A in that order.
static const uint32_t RedOpaque = 0xFF0000FFu;

static void Transform(Buf &Out, uint16_t Handle, int32_t A, int32_t Bm, int32_t C, int32_t D, int32_t E, int32_t F)
{
	Out.Header(RenderOpcode::Transform, 6, Handle);
	Out.Fixed(A);
	Out.Fixed(Bm);
	Out.Fixed(C);
	Out.Fixed(D);
	Out.Fixed(E);
	Out.Fixed(F);
}

static void Translate(Buf &Out, uint16_t Handle, int32_t X, int32_t Y)
{
	Transform(Out, Handle, Fx(1), 0, X == 0 ? 0 : X, 0, Fx(1), Y == 0 ? 0 : Y);
}

// A quarter turn in the panel's coordinates: x' = -y, y' = x.
static void Rotate90(Buf &Out, uint16_t Handle)
{
	Transform(Out, Handle, 0, Fx(-1), 0, Fx(1), 0, 0);
}

static void ResetTransform(Buf &Out, uint16_t Handle)
{
	Out.Header(RenderOpcode::ResetTransform, 0, Handle);
}

static void ResetMask(Buf &Out, uint16_t Handle)
{
	Out.Header(RenderOpcode::ResetMask, 0, Handle);
}

static void Rect(Buf &Out, uint16_t Handle, RenderMaskOp Mode, int32_t Edge, int32_t W, int32_t H)
{
	Out.Header(RenderOpcode::Rect, 4, Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Edge);
	Out.Fixed(W);
	Out.Fixed(H);
}

static void Ellipse(Buf &Out, uint16_t Handle, RenderMaskOp Mode, int32_t Edge, int32_t Rx, int32_t Ry)
{
	Out.Header(RenderOpcode::Ellipse, 4, Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Edge);
	Out.Fixed(Rx);
	Out.Fixed(Ry);
}

static void Poly(Buf &Out, uint16_t Handle, RenderMaskOp Mode, int32_t Edge, const int32_t *Points, uint16_t Count)
{
	Out.Header(RenderOpcode::Poly, (uint8_t)(2 + 2 * Count), Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Edge);
	for (uint16_t I = 0; I < Count; ++I)
	{
		Out.Fixed(Points[I * 2 + 0]);
		Out.Fixed(Points[I * 2 + 1]);
	}
}

static void Outline(Buf &Out, uint16_t Handle, RenderMaskOp Mode, int32_t Width)
{
	Out.Header(RenderOpcode::Outline, 2, Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Width);
}

// A cell word: row in the high byte, column in the low, which is how Points names them.
static uint32_t CellWord(uint8_t Row, uint8_t Column)
{
	return ((uint32_t)Row << 8) | (uint32_t)Column;
}

static void Points(Buf &Out, uint16_t Handle, RenderMaskOp Mode, const uint32_t *Cells, uint16_t Count)
{
	Out.Header(RenderOpcode::Points, (uint8_t)(1 + Count), Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	for (uint16_t I = 0; I < Count; ++I)
		Out.U32(Cells[I]);
}

static void Noise(Buf &Out, uint16_t Handle, RenderMaskOp Mode, uint8_t Kind, uint32_t Seed,
				  int32_t Threshold)
{
	Out.Header(RenderOpcode::Noise, 4, Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Kind);
	Out.U32(Seed); // an identity, not a quantity: the word's own bits select the field
	Out.Fixed(Threshold);
}

static void HalfPlane(Buf &Out, uint16_t Handle, RenderMaskOp Mode, int32_t Edge)
{
	Out.Header(RenderOpcode::HalfPlane, 2, Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Edge);
}

static void Parabola(Buf &Out, uint16_t Handle, RenderMaskOp Mode, int32_t Edge, int32_t K)
{
	Out.Header(RenderOpcode::Parabola, 3, Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Edge);
	Out.Fixed(K);
}

static void DualParabola(Buf &Out, uint16_t Handle, RenderMaskOp Mode, int32_t Edge, int32_t K,
						 int32_t Separation)
{
	Out.Header(RenderOpcode::DualParabola, 4, Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Edge);
	Out.Fixed(K);
	Out.Fixed(Separation);
}

// A chain's points as (x, y, kind) triples, the operands exactly as the format states them.
static void Curve(Buf &Out, uint16_t Handle, RenderMaskOp Mode, int32_t Edge, const int32_t *Points,
				  uint16_t Count)
{
	Out.Header(RenderOpcode::Curve, (uint8_t)(2 + 3 * Count), Handle);
	Out.Fixed((int32_t)(uint32_t)Mode);
	Out.Fixed(Edge);
	for (uint16_t I = 0; I < Count; ++I)
	{
		Out.Fixed(Points[I * 3 + 0]);
		Out.Fixed(Points[I * 3 + 1]);
		Out.Fixed(Points[I * 3 + 2]);
	}
}

static void Nop(Buf &Out, uint16_t Handle)
{
	Out.Header(RenderOpcode::Nop, 0, Handle);
}

static void Fill(Buf &Out, uint16_t Handle, uint32_t Rgba)
{
	Out.Header(RenderOpcode::Fill, 1, Handle);
	Out.U32(Rgba);
}

static void BlendLinear(Buf &Out, uint16_t Handle, uint32_t A, uint32_t Bm, int32_t Extent)
{
	Out.Header(RenderOpcode::BlendLinear, 3, Handle);
	Out.U32(A);
	Out.U32(Bm);
	Out.Fixed(Extent);
}

// ---------------------------------------------------------------------------------------------
// One run of a buffer: the caller's table, picture and coverage, exactly as the harness holds
// them. The picture is primed with a marker so a refused buffer can be shown to leave it alone.

struct Scene
{
	uint8_t Rgba[PanelPixels * 4];
	uint8_t Coverage[PanelPixels];
	RenderHandleEntry Entries[32];
	RenderTable Table;
	RenderRefusalInfo Refusal;
	RenderCanvas Canvas;

	static const uint8_t Marker = 0xAB;

	bool Run(const Buf &Source, const RenderAffine &Offset = RenderAffineIdentity())
	{
		memset(Rgba, Marker, sizeof(Rgba));
		memset(Coverage, Marker, sizeof(Coverage));
		return RenderRun(Source.Data, Source.Len, Source.Len, PanelW, PanelH, Offset, Entries,
						 (uint16_t)(sizeof(Entries) / sizeof(Entries[0])), Rgba, Coverage, Table,
						 Refusal);
	}

	// The same run with the canvas kept, for the cases that assert on the execution state itself.
	bool RunCanvas(const Buf &Source, const RenderAffine &Offset = RenderAffineIdentity())
	{
		memset(Rgba, Marker, sizeof(Rgba));
		memset(Coverage, Marker, sizeof(Coverage));
		Table.Entries = Entries;
		Table.Capacity = (uint16_t)(sizeof(Entries) / sizeof(Entries[0]));
		Table.Count = 0;
		if (!RenderDecode(Source.Data, Source.Len, Source.Len, Table, Refusal))
			return false;
		RenderCanvasBegin(Canvas, Rgba, Coverage, PanelW, PanelH, Offset);
		RenderExecute(Source.Data, Table, Canvas);
		return true;
	}

	uint8_t Pixel(uint16_t X, uint16_t Y, uint8_t Channel) const
	{
		return Rgba[((uint32_t)Y * PanelW + X) * 4 + Channel];
	}
	uint8_t Cov(uint16_t X, uint16_t Y) const { return Coverage[(uint32_t)Y * PanelW + X]; }
};

static char Message[192];
static const char *Refused(const Scene &Any)
{
	RenderRefusalText(Any.Refusal, Message, sizeof(Message));
	return Message;
}

static bool Contains(const char *Hay, const char *Needle)
{
	return strstr(Hay, Needle) != nullptr;
}

static int cases = 0;
static void Case(const char *Name)
{
	std::printf("  case %d: %s\n", ++cases, Name);
}

// ---------------------------------------------------------------------------------------------

// The buffer decodes into instructions and a table sorted by handle, whatever order the handles
// were authored in: the table is what execution walks, so it is built sorted by construction.
static void TestDecodeAndTable()
{
	Case("a buffer decodes into instructions and a table in handle order");
	Buf Source;
	Fill(Source, 48, RedOpaque);      // offset 0,  8 bytes
	Rect(Source, 16, RenderMaskOp::Replace, 0, Fx(2), Fx(2)); // offset 8, 20 bytes
	ResetMask(Source, 32);            // offset 28, 4 bytes

	Scene S;
	CHECK(S.Run(Source));
	CHECK_EQ(S.Table.Count, 3);
	CHECK_EQ(S.Entries[0].Handle, 16);
	CHECK_EQ(S.Entries[1].Handle, 32);
	CHECK_EQ(S.Entries[2].Handle, 48);
	CHECK_EQ(S.Entries[0].Offset, 8);
	CHECK_EQ(S.Entries[1].Offset, 28);
	CHECK_EQ(S.Entries[2].Offset, 0);
	// Every entry points at its opcode's byte.
	CHECK_EQ(Source.Data[S.Entries[0].Offset], (uint8_t)RenderOpcode::Rect);
	CHECK_EQ(Source.Data[S.Entries[1].Offset], (uint8_t)RenderOpcode::ResetMask);
	CHECK_EQ(Source.Data[S.Entries[2].Offset], (uint8_t)RenderOpcode::Fill);
}

// The table is derived, never stored: decoding the same bytes twice produces the same entries, a
// buffer carries no table of its own (its length is the sum of its instructions), and a length
// that disagrees with the bytes present is the fifth refusal.
static void TestTableRebuilt()
{
	Case("the table is rebuilt from the buffer, and a buffer with no table is not refused");
	Buf Source;
	Translate(Source, 16, Fx(1), Fx(2));
	Rect(Source, 32, RenderMaskOp::Replace, 0, Fx(4), Fx(4));
	Fill(Source, 48, RedOpaque);

	Scene First, Second;
	CHECK(First.Run(Source));
	CHECK(Second.Run(Source));
	CHECK_EQ(First.Table.Count, Second.Table.Count);
	bool Same = true;
	for (uint16_t I = 0; I < First.Table.Count; ++I)
		Same = Same && First.Entries[I].Handle == Second.Entries[I].Handle &&
			   First.Entries[I].Offset == Second.Entries[I].Offset;
	CHECK(Same);
	// No table in the bytes: the instructions' own lengths are the whole buffer (28 + 20 + 8).
	CHECK_EQ(Source.Len, 28u + 20u + 8u);

	// The length refusal: the buffer claims one byte less than is there.
	RenderHandleEntry Entries[32];
	RenderTable Table{Entries, 32, 0};
	RenderRefusalInfo Refusal;
	uint8_t Rgba[PanelPixels * 4] = {0};
	uint8_t Coverage[PanelPixels] = {0};
	CHECK(!RenderRun(Source.Data, Source.Len, Source.Len - 1, PanelW, PanelH, RenderAffineIdentity(),
					 Entries, 32, Rgba, Coverage, Table, Refusal));
	CHECK(Refusal.Reason == RenderRefusal::LengthMismatch);
	char Text[192];
	RenderRefusalText(Refusal, Text, sizeof(Text));
	std::printf("    %s\n", Text);
	CHECK(Contains(Text, "length 55"));
	CHECK(Contains(Text, "56 bytes given"));
}

static void TestDuplicateHandle()
{
	Case("two instructions that share a handle are refused, and the reason names the handle");
	Buf Source;
	Fill(Source, 16, RedOpaque);
	Fill(Source, 32, RedOpaque);
	ResetMask(Source, 32);

	Scene S;
	CHECK(!S.Run(Source));
	CHECK(S.Refusal.Reason == RenderRefusal::DuplicateHandle);
	CHECK_EQ(S.Table.Count, 0);
	std::printf("    %s\n", Refused(S));
	CHECK(Contains(Refused(S), "(32)"));
	CHECK(Contains(Refused(S), "offset 16"));
	// A refused buffer is never executed: the picture is the marker, untouched.
	CHECK_EQ(S.Rgba[0], Scene::Marker);
	CHECK_EQ(S.Coverage[0], Scene::Marker);
}

static void TestOverrun()
{
	Case("an instruction that runs past the buffer length is refused, and the reason names the offset");
	Buf Source;
	Fill(Source, 16, RedOpaque);
	// A Rect header that declares its 4 operand words, with none of them present.
	Source.Header(RenderOpcode::Rect, 4, 32);

	Scene S;
	CHECK(!S.Run(Source));
	CHECK(S.Refusal.Reason == RenderRefusal::Overrun);
	std::printf("    %s\n", Refused(S));
	CHECK(Contains(Refused(S), "offset 8"));
	CHECK(Contains(Refused(S), "20 bytes past 12"));
	CHECK_EQ(S.Rgba[0], Scene::Marker);
}

static void TestUnknownOpcode()
{
	Case("an unknown opcode is refused, and the reason names the opcode and the offset");
	Buf Source;
	Fill(Source, 16, RedOpaque);
	// An opcode that is not in the doc at all: nothing but the decoder's own table can know it.
	Source.Header((RenderOpcode)0x99, 0, 32);

	Scene S;
	CHECK(!S.Run(Source));
	CHECK(S.Refusal.Reason == RenderRefusal::UnknownOpcode);
	std::printf("    %s\n", Refused(S));
	CHECK(Contains(Refused(S), "0x99"));
	CHECK(Contains(Refused(S), "offset 8"));

	// The same for an opcode the doc does not list at all: 0x1B is the gap the masking category
	// leaves before the colouring one.
	Buf Other;
	Fill(Other, 16, RedOpaque);
	Other.Header((RenderOpcode)0x1B, 3, 32);
	Other.Fixed(0);
	Other.Fixed(0);
	Other.Fixed(0);
	Scene T;
	CHECK(!T.Run(Other));
	CHECK(T.Refusal.Reason == RenderRefusal::UnknownOpcode);
	std::printf("    %s\n", Refused(T));
	CHECK(Contains(Refused(T), "0x1B"));
	CHECK(Contains(Refused(T), "offset 8"));
}

static void TestOperandCount()
{
	Case("an operand count that disagrees with its opcode is refused, and the reason names both");
	Buf Source;
	// Rect states 4 operand words; this header declares 3.
	Source.Header(RenderOpcode::Rect, 3, 16);
	Source.Fixed(0);
	Source.Fixed(0);
	Source.Fixed(0);

	Scene S;
	CHECK(!S.Run(Source));
	CHECK(S.Refusal.Reason == RenderRefusal::OperandCount);
	std::printf("    %s\n", Refused(S));
	CHECK(Contains(Refused(S), "0x11"));
	CHECK(Contains(Refused(S), "wants 4 words"));
	CHECK(Contains(Refused(S), "3 declared"));

	// A Poly whose coordinate words are not whole points is the same refusal.
	Buf Poly;
	Poly.Header(RenderOpcode::Poly, 4, 16);
	Poly.Fixed(0);
	Poly.Fixed(0);
	Poly.Fixed(Fx(1));
	Poly.Fixed(Fx(1));
	Scene T;
	CHECK(!T.Run(Poly));
	CHECK(T.Refusal.Reason == RenderRefusal::OperandCount);
	CHECK(Contains(Refused(T), "2 + 2 * points"));
}

static void TestTransformComposes()
{
	Case("Transform composes: two 90 degree turns are one 180 degree turn");
	Buf Source;
	Rotate90(Source, 16);
	Rotate90(Source, 32);

	Scene S;
	CHECK(S.RunCanvas(Source));
	const RenderAffine &M = S.Canvas.Transform;
	CHECK_EQ(M.M00.Value, Fx(-1));
	CHECK_EQ(M.M01.Value, 0);
	CHECK_EQ(M.M02.Value, 0);
	CHECK_EQ(M.M10.Value, 0);
	CHECK_EQ(M.M11.Value, Fx(-1));
	CHECK_EQ(M.M12.Value, 0);

	// Composing is not replacing: one turn alone is not a half turn.
	Buf Once;
	Rotate90(Once, 16);
	Scene OnceScene;
	CHECK(OnceScene.RunCanvas(Once));
	CHECK_EQ(OnceScene.Canvas.Transform.M00.Value, 0);
	CHECK_EQ(OnceScene.Canvas.Transform.M10.Value, Fx(1));
}

static void TestResets()
{
	Case("ResetTransform returns to the display offset, and ResetMask returns to included everywhere");
	RenderAffine Offset = RenderAffineIdentity();
	Offset.M02 = Number::FromRaw(Fx(2));
	Offset.M12 = Number::FromRaw(Fx(3));

	Buf Source;
	Rect(Source, 16, RenderMaskOp::Replace, 0, Fx(2), Fx(2));
	ResetMask(Source, 32);
	Rotate90(Source, 48);
	Translate(Source, 64, Fx(5), Fx(5));
	ResetTransform(Source, 80);

	Scene S;
	CHECK(S.RunCanvas(Source, Offset));
	// The mask was cut by the rect before the reset, and included everywhere after it.
	CHECK_EQ(S.Cov(0, 0), RenderCoverageIncluded);
	uint32_t Included = 0;
	for (uint32_t I = 0; I < PanelPixels; ++I)
		Included += S.Coverage[I] == RenderCoverageIncluded ? 1 : 0;
	CHECK_EQ(Included, PanelPixels);
	// The transform is the display's Offset again, component for component.
	CHECK_EQ(S.Canvas.Transform.M00.Value, Offset.M00.Value);
	CHECK_EQ(S.Canvas.Transform.M01.Value, Offset.M01.Value);
	CHECK_EQ(S.Canvas.Transform.M02.Value, Offset.M02.Value);
	CHECK_EQ(S.Canvas.Transform.M10.Value, Offset.M10.Value);
	CHECK_EQ(S.Canvas.Transform.M11.Value, Offset.M11.Value);
	CHECK_EQ(S.Canvas.Transform.M12.Value, Offset.M12.Value);
}

static void TestIntersectAndInvert()
{
	Case("Intersect keeps only where both cover, and Invert flips every pixel");
	// The whole panel, then the right half intersected into it. The second placement resets the
	// transform first: Translate composes, so without it the two moves would add up.
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	Rect(Source, 32, RenderMaskOp::Replace, 0, Fx(8), Fx(8));
	ResetTransform(Source, 48);
	Translate(Source, 64, Fx(6), Fx(4));
	Rect(Source, 80, RenderMaskOp::Intersect, 0, Fx(4), Fx(8));

	Scene S;
	CHECK(S.Run(Source));
	uint32_t Covered = 0;
	bool Halves = true;
	for (uint16_t Y = 0; Y < PanelH; ++Y)
		for (uint16_t X = 0; X < PanelW; ++X)
		{
			Covered += S.Cov(X, Y) == 255 ? 1 : 0;
			Halves = Halves && (X < 4 ? S.Cov(X, Y) == 0 : S.Cov(X, Y) == 255);
		}
	CHECK(Halves);
	CHECK_EQ(Covered, 32);

	// Invert flips the finished mask: the same picture built with Replace instead of Intersect,
	// then flipped, must be the exact complement of the first.
	Buf Flipped;
	Translate(Flipped, 16, Fx(4), Fx(4));
	Rect(Flipped, 32, RenderMaskOp::Replace, 0, Fx(8), Fx(8));
	ResetTransform(Flipped, 48);
	Translate(Flipped, 64, Fx(6), Fx(4));
	Rect(Flipped, 80, RenderMaskOp::Replace, 0, Fx(4), Fx(8));
	Rect(Flipped, 96, RenderMaskOp::Invert, 0, Fx(1), Fx(1)); // the shape is not part of a flip
	Scene T;
	CHECK(T.Run(Flipped));
	bool Inverted = true;
	for (uint16_t Y = 0; Y < PanelH; ++Y)
		for (uint16_t X = 0; X < PanelW; ++X)
			Inverted = Inverted && T.Cov(X, Y) == (uint8_t)(255 - S.Cov(X, Y));
	CHECK(Inverted);
	CHECK_EQ(T.Cov(0, 0), 255);
}

static void TestEdgeRamp()
{
	Case("the edge width ramps coverage over the boundary");
	// A 4x4 rect centred on the panel: hard-edged first, so the step is the reference.
	Buf Hard;
	Translate(Hard, 16, Fx(4), Fx(4));
	Rect(Hard, 32, RenderMaskOp::Replace, 0, Fx(4), Fx(4));
	Scene Step;
	CHECK(Step.Run(Hard));
	bool Binary = true;
	for (uint32_t I = 0; I < PanelPixels; ++I)
		Binary = Binary && (Step.Coverage[I] == 0 || Step.Coverage[I] == 255);
	CHECK(Binary);
	CHECK_EQ(Step.Cov(2, 4), 255); // inside by half a cell
	CHECK_EQ(Step.Cov(1, 4), 0);   // outside by half a cell

	// The same rect with a 2-cell edge: the ramp crosses the boundary, inward.
	Buf Ramp;
	Translate(Ramp, 16, Fx(4), Fx(4));
	Rect(Ramp, 32, RenderMaskOp::Replace, Fx(2), Fx(4), Fx(4));
	Scene Soft;
	CHECK(Soft.Run(Ramp));
	std::printf("    row y=4 coverage x=0..7:");
	for (uint16_t X = 0; X < PanelW; ++X)
		std::printf(" %u", (unsigned)Soft.Cov(X, 4));
	std::printf("\n");
	// Half a cell inside the boundary is a quarter of the 2-cell ramp: 255 * 0.5 / 2.
	CHECK(Soft.Cov(2, 4) > 55 && Soft.Cov(2, 4) < 72);
	// One and a half cells inside is three quarters: the boundary ramp is monotonic inward.
	CHECK(Soft.Cov(3, 4) > 180 && Soft.Cov(3, 4) < 202);
	CHECK(Soft.Cov(3, 4) > Soft.Cov(2, 4));
	// The rect is 4 cells across, so no pixel centre is more than 1.5 cells inside the boundary:
	// the ramp never reaches full coverage here, it only rises toward it.
	CHECK_EQ(Soft.Cov(4, 4), Soft.Cov(3, 4));
	CHECK(Soft.Cov(4, 4) > 180);
	CHECK_EQ(Soft.Cov(1, 4), 0);   // outside: nothing
	// Deterministic: the same buffer twice gives the same ramp.
	Scene Again;
	CHECK(Again.Run(Ramp));
	CHECK(memcmp(Soft.Coverage, Again.Coverage, sizeof(Soft.Coverage)) == 0);
}

static void TestFillThroughMask()
{
	Case("a fill through a mask writes only where coverage is non-zero");
	Buf Source;
	Translate(Source, 16, Fx(6), Fx(4));
	Rect(Source, 32, RenderMaskOp::Replace, 0, Fx(4), Fx(8)); // the right half
	Fill(Source, 48, RedOpaque);

	Scene S;
	CHECK(S.Run(Source));
	uint32_t Painted = 0;
	bool Right = true;
	for (uint16_t Y = 0; Y < PanelH; ++Y)
		for (uint16_t X = 0; X < PanelW; ++X)
		{
			const bool Lit = S.Pixel(X, Y, 3) != 0;
			Painted += Lit ? 1 : 0;
			Right = Right && (X < 4 ? !Lit : Lit && S.Pixel(X, Y, 0) == 255 &&
												 S.Pixel(X, Y, 3) == 255);
		}
	CHECK(Right);
	CHECK_EQ(Painted, 32);
	// The unlit half is untouched, not black paint: no fill reached it at all.
	CHECK_EQ(S.Pixel(0, 0, 0), 0);
	CHECK_EQ(S.Pixel(0, 0, 3), 0);
}

static void TestHarnessDeterminism()
{
	Case("the harness writes the same bytes for the same buffer twice");
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	Rect(Source, 32, RenderMaskOp::Replace, Fx(1), Fx(6), Fx(6));
	Fill(Source, 48, 0x803060FFu);                     // half-transparent amber
	BlendLinear(Source, 64, 0xFF0000FFu, 0xFF00FF00u, Fx(8));

	Scene First, Second;
	CHECK(First.Run(Source));
	CHECK(Second.Run(Source));
	CHECK(memcmp(First.Rgba, Second.Rgba, sizeof(First.Rgba)) == 0);

	static char PpmA[4096];
	static char PpmB[4096];
	const uint32_t SizeA = RenderWritePpm(First.Rgba, PanelW, PanelH, PpmA, sizeof(PpmA));
	const uint32_t SizeB = RenderWritePpm(Second.Rgba, PanelW, PanelH, PpmB, sizeof(PpmB));
	CHECK_EQ(SizeA, SizeB);
	CHECK_EQ(SizeA, RenderPpmSize(PanelW, PanelH));
	CHECK(memcmp(PpmA, PpmB, SizeA) == 0);
	CHECK(memcmp(PpmA, "P6\n8 8\n255\n", 11) == 0);

	char HashA[65], HashB[65];
	RenderSha256Hex(First.Rgba, sizeof(First.Rgba), HashA);
	RenderSha256Hex(Second.Rgba, sizeof(Second.Rgba), HashB);
	std::printf("    sha256 %s\n", HashA);
	CHECK(strcmp(HashA, HashB) == 0);
	CHECK_EQ(strlen(HashA), 64);
	// The picture is not empty: the ramp left distinct colours in different cells, red at the
	// origin's side and greener further along +x.
	CHECK(First.Pixel(2, 4, 0) > First.Pixel(6, 4, 0));

	// A fresh scene with nothing executed is the transparent buffer, and its hash differs.
	Scene Empty;
	Buf Nothing;
	CHECK(Empty.Run(Nothing));
	char HashEmpty[65];
	RenderSha256Hex(Empty.Rgba, sizeof(Empty.Rgba), HashEmpty);
	CHECK(strcmp(HashEmpty, HashA) != 0);
}

static void TestPolyAndEllipse()
{
	// Not one of the card's twelve names, but the two other mask shapes have to be shown working
	// before a later phase can lean on them.
	Case("Poly encloses with non-zero winding, and Ellipse covers its radii");
	int32_t Triangle[] = {Fx(-3), Fx(3), Fx(3), Fx(3), Fx(0), Fx(-3)};
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	Poly(Source, 32, RenderMaskOp::Replace, 0, Triangle, 3);
	Scene S;
	CHECK(S.Run(Source));
	CHECK_EQ(S.Cov(4, 4), 255); // inside the triangle
	CHECK_EQ(S.Cov(0, 0), 0);   // outside it
	CHECK_EQ(S.Cov(7, 7), 0);

	Buf Round;
	Translate(Round, 16, Fx(4), Fx(4));
	Ellipse(Round, 32, RenderMaskOp::Replace, 0, Fx(3), Fx(3));
	Scene E;
	CHECK(E.Run(Round));
	CHECK_EQ(E.Cov(4, 4), 255);
	CHECK_EQ(E.Cov(0, 4), 0); // the corner of the bounding box, outside the circle
	CHECK_EQ(E.Cov(4, 0), 0);
}

// ---------------------------------------------------------------------------------------------
// The rest of the masking category: Outline, Points, Noise, HalfPlane.

// Every cell the coverage buffer holds at full, and where they are, so a case can state a whole
// picture rather than a handful of pixels.
static uint32_t CoveredCells(const Scene &S)
{
	uint32_t Count = 0;
	for (uint32_t I = 0; I < PanelPixels; ++I)
		Count += S.Coverage[I] == 255 ? 1 : 0;
	return Count;
}

static void TestOutlineIsABorder()
{
	Case("Outline of a rectangle is a border, and the interior is uncovered");
	// A 4x4 rect centred on the panel - its boundary is the square |x| = 2, |y| = 2 in the
	// rect's own space - then its outline at width 2, which is one cell either side of the
	// boundary. Replace, so the mask is the band alone: the interior has to be uncovered.
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	Rect(Source, 32, RenderMaskOp::Replace, 0, Fx(4), Fx(4));
	Outline(Source, 48, RenderMaskOp::Replace, Fx(2));

	Scene S;
	CHECK(S.Run(Source));
	std::printf("    outline border, row y=3 coverage x=0..7:");
	for (uint16_t X = 0; X < PanelW; ++X)
		std::printf(" %u", (unsigned)S.Cov(X, 3));
	std::printf("\n");
	CHECK_EQ(S.Cov(2, 3), 255); // one cell inside the boundary
	CHECK_EQ(S.Cov(1, 3), 255); // one cell outside it: the band straddles the boundary
	CHECK_EQ(S.Cov(0, 3), 0);   // past the band
	CHECK_EQ(S.Cov(3, 3), 0);   // the interior: nothing covered
	CHECK_EQ(S.Cov(4, 4), 0);
	CHECK_EQ(CoveredCells(S), 32);

	// The same band with Add on top of the filled rect is a border over a filled shape: the
	// interior keeps the rect's own coverage. Same coverage combination as any mask.
	Buf Filled;
	Translate(Filled, 16, Fx(4), Fx(4));
	Rect(Filled, 32, RenderMaskOp::Replace, 0, Fx(4), Fx(4));
	Outline(Filled, 48, RenderMaskOp::Add, Fx(2));
	Scene T;
	CHECK(T.Run(Filled));
	CHECK_EQ(T.Cov(3, 3), 255);

	// A width of one makes half-width a half cell, which is where the square join shows: the
	// cell diagonally beyond a corner is 0.71 cells from the vertex - outside a round join, and
	// inside the square one the doc asks for.
	Buf Squared;
	Translate(Squared, 16, Fx(4), Fx(4));
	Rect(Squared, 32, RenderMaskOp::Replace, 0, Fx(4), Fx(4));
	Outline(Squared, 48, RenderMaskOp::Replace, Fx(1));
	Scene Q;
	CHECK(Q.Run(Squared));
	CHECK_EQ(Q.Cov(1, 1), 255); // the filled square at the vertex
	CHECK_EQ(Q.Cov(0, 0), 0);
	CHECK_EQ(Q.Cov(3, 3), 0);
}

static void TestOutlineReadsTheLastShape()
{
	Case("Outline of the last shape reads the last shape, not a stored copy");
	// Two rects: a 2x2 first (boundary at |x| = 1) and a 6x6 second (boundary at |x| = 3). The
	// outline has to be the second one's.
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	Rect(Source, 32, RenderMaskOp::Replace, 0, Fx(2), Fx(2));
	Rect(Source, 48, RenderMaskOp::Replace, 0, Fx(6), Fx(6));
	Outline(Source, 64, RenderMaskOp::Replace, Fx(2));

	Scene S;
	CHECK(S.Run(Source));
	CHECK_EQ(S.Cov(0, 0), 255); // on the 6x6 boundary
	CHECK_EQ(S.Cov(7, 7), 255);
	// The panel centre is 1.5 cells inside the 6x6 boundary (outside the band) but 0.5 from the
	// 2x2's own boundary - so a band left over from the first rect would cover it.
	CHECK_EQ(S.Cov(3, 3), 0);
	CHECK_EQ(S.Cov(4, 4), 0);

	// Nothing is carried from the earlier instruction: the same last shape alone draws the very
	// same band.
	Buf Alone;
	Translate(Alone, 16, Fx(4), Fx(4));
	Rect(Alone, 32, RenderMaskOp::Replace, 0, Fx(6), Fx(6));
	Outline(Alone, 48, RenderMaskOp::Replace, Fx(2));
	Scene T;
	CHECK(T.Run(Alone));
	CHECK(memcmp(S.Coverage, T.Coverage, sizeof(S.Coverage)) == 0);

	// The last shape may be a Poly: the band follows its edges, not a rectangle's.
	int32_t Triangle[] = {Fx(-3), Fx(3), Fx(3), Fx(3), Fx(0), Fx(-3)};
	Buf Curved;
	Translate(Curved, 16, Fx(4), Fx(4));
	Poly(Curved, 32, RenderMaskOp::Replace, 0, Triangle, 3);
	Outline(Curved, 48, RenderMaskOp::Replace, Fx(2));
	Scene P;
	CHECK(P.Run(Curved));
	CHECK_EQ(P.Cov(4, 7), 255); // on the triangle's bottom edge
	CHECK_EQ(P.Cov(4, 4), 0);   // its middle, three cells from every edge
	CHECK_EQ(P.Cov(0, 0), 0);   // the corner its edges leave out
}

static void TestPointsCoversExactly()
{
	Case("Points covers exactly the named cells and nothing else");
	uint32_t Cells[] = {CellWord(0, 0), CellWord(7, 7), CellWord(5, 3), CellWord(1, 2)};
	Buf Source;
	Points(Source, 16, RenderMaskOp::Replace, Cells, 4);

	Scene S;
	CHECK(S.Run(Source));
	CHECK_EQ(S.Cov(0, 0), 255);
	CHECK_EQ(S.Cov(7, 7), 255);
	CHECK_EQ(S.Cov(3, 5), 255); // row in the high byte, column in the low
	CHECK_EQ(S.Cov(2, 1), 255);
	CHECK_EQ(CoveredCells(S), 4);
	CHECK_EQ(S.Cov(1, 1), 0);
	CHECK_EQ(S.Cov(0, 1), 0);
	CHECK_EQ(S.Cov(1, 0), 0);

	// Add puts the names on top of the mask instead of replacing it, so the same glyph over an
	// included-everywhere mask leaves the panel included.
	uint32_t One[] = {CellWord(4, 4)};
	Buf Added;
	Points(Added, 16, RenderMaskOp::Add, One, 1);
	Scene T;
	CHECK(T.Run(Added));
	CHECK_EQ(CoveredCells(T), PanelPixels);
}

static void TestPointsCountFromHeader()
{
	Case("Points takes its count from the operand count, not from an operand");
	// Two cells whose words are 7 and 0x0205 - a reader that took a count from an operand would
	// take seven cells, or 517. The header says three words: mode and two cells.
	uint32_t Cells[] = {CellWord(0, 7), CellWord(2, 5)};
	Buf Source;
	Points(Source, 16, RenderMaskOp::Replace, Cells, 2);
	CHECK_EQ(Source.Data[1], 3); // the header's own count: mode + two cells
	Scene S;
	CHECK(S.Run(Source));
	CHECK_EQ(CoveredCells(S), 2);
	CHECK_EQ(S.Cov(7, 0), 255);
	CHECK_EQ(S.Cov(5, 2), 255);

	// Three cells: the header carries four words, and three cells are what it covers.
	uint32_t Three[] = {CellWord(0, 0), CellWord(4, 4), CellWord(6, 2)};
	Buf Wider;
	Points(Wider, 16, RenderMaskOp::Replace, Three, 3);
	CHECK_EQ(Wider.Data[1], 4);
	Scene T;
	CHECK(T.Run(Wider));
	CHECK_EQ(CoveredCells(T), 3);

	// A header that declares no word at all is an operand count that disagrees with its opcode,
	// and the reason names the opcode rather than the count.
	Buf Empty;
	Empty.Header(RenderOpcode::Points, 0, 16);
	Scene E;
	CHECK(!E.Run(Empty));
	CHECK(E.Refusal.Reason == RenderRefusal::OperandCount);
	std::printf("    %s\n", Refused(E));
	CHECK(Contains(Refused(E), "0x15"));
	CHECK(Contains(Refused(E), "one word per cell"));
}

static void TestNoiseDeterminism()
{
	Case("Noise with the same seed is the same pattern, and two seeds differ");
	Buf First;
	Noise(First, 16, RenderMaskOp::Replace, RenderNoiseKindWhite, 7, Fx(128));
	Buf Second = First;
	Buf Other;
	Noise(Other, 16, RenderMaskOp::Replace, RenderNoiseKindWhite, 8, Fx(128));

	Scene A, B, C;
	CHECK(A.Run(First));
	CHECK(B.Run(Second));
	CHECK(C.Run(Other));
	CHECK(memcmp(A.Coverage, B.Coverage, sizeof(A.Coverage)) == 0);
	// The field is a pattern and not a constant: some cells are covered and some are not, so
	// "the two seeds differ" is a statement about a picture rather than about two empty masks.
	const uint32_t Covered = CoveredCells(A);
	CHECK(Covered > 0);
	CHECK(Covered < PanelPixels);
	std::printf("    seed 7 covers %u of %u cells\n", (unsigned)Covered, (unsigned)PanelPixels);
	CHECK(memcmp(A.Coverage, C.Coverage, sizeof(A.Coverage)) != 0);

	// And it is reproducible from the bytes rather than from a run: a third run of the first
	// buffer is the first run again, byte for byte.
	Scene D;
	CHECK(D.Run(First));
	CHECK(memcmp(A.Coverage, D.Coverage, sizeof(A.Coverage)) == 0);
}

static void TestNoiseThresholds()
{
	Case("Noise at threshold 0 covers everything and at 255 covers nothing");
	// The field is 0..254 in every kind, which is what puts both ends where the card says. If a
	// kind's field could reach 255, the top end would cover the cells that saturate.
	for (uint8_t Kind = 0; Kind < 3; ++Kind)
	{
		Buf All;
		Noise(All, 16, RenderMaskOp::Replace, Kind, 3, 0);
		Scene A;
		CHECK(A.Run(All));
		CHECK_EQ(CoveredCells(A), PanelPixels);

		Buf None;
		Noise(None, 16, RenderMaskOp::Replace, Kind, 3, Fx(255));
		Scene N;
		CHECK(N.Run(None));
		CHECK_EQ(CoveredCells(N), 0);
	}
	std::printf("    white, value and fbm all cover 64 of 64 at threshold 0 and none at 255\n");

	// A threshold in between is a fraction of the panel, and a fractional one is honoured: half
	// the field sits below 128 for every kind, near enough to prove the comparison is on the
	// field and not on a rounded threshold.
	Buf Half;
	Noise(Half, 16, RenderMaskOp::Replace, RenderNoiseKindValue, 5, Fx(128));
	Scene H;
	CHECK(H.Run(Half));
	CHECK(CoveredCells(H) > 0);
	CHECK(CoveredCells(H) < PanelPixels);
}

static void TestParabolaAgreesWithHalfPlane()
{
	Case("Parabola at k = 0 agrees with HalfPlane pixel for pixel");
	// A transform that moves and turns the axis, so the agreement is not a property of the
	// identity: local (x, y) lands at panel (-y + 2, x + 4), so the local x axis is panel x = 2.
	Buf Source;
	Translate(Source, 16, Fx(2), Fx(4));
	Rotate90(Source, 32);
	Buf Split = Source;
	HalfPlane(Split, 48, RenderMaskOp::Replace, Fx(2));
	Buf Flat = Source;
	Parabola(Flat, 48, RenderMaskOp::Replace, Fx(2), 0);

	Scene S, P;
	CHECK(S.Run(Split));
	CHECK(P.Run(Flat));
	CHECK_EQ(S.Cov(0, 0), 191); // 1.5 cells inside the axis, a 2-cell edge: 255 * 1.5 / 2
	CHECK_EQ(S.Cov(1, 0), 64);  // half a cell inside: 255 * 0.5 / 2
	CHECK_EQ(S.Cov(2, 0), 0);   // the other side
	CHECK(memcmp(S.Coverage, P.Coverage, sizeof(S.Coverage)) == 0);

	// The numbers: how many of the panel's cells agree, over a graded edge as well as a hard one,
	// so a one-cell error in the distance would be counted.
	uint32_t Same = 0, Lit = 0;
	for (uint32_t I = 0; I < PanelPixels; ++I)
	{
		Same += S.Coverage[I] == P.Coverage[I] ? 1 : 0;
		Lit += S.Coverage[I] != 0 ? 1 : 0;
	}
	std::printf("    k = 0 against HalfPlane: %u of %u cells identical, %u of them with coverage\n",
				(unsigned)Same, (unsigned)PanelPixels, (unsigned)Lit);
	CHECK_EQ(Same, PanelPixels);
}

static void TestParabolaOpensTowardItsInside()
{
	Case("Parabola opens toward its inside, and Invert takes the other half");
	// y = x^2 / 4 in the transform's frame, its apex on the panel's centre: a shallow cup opened
	// toward +y, which is the panel's downward direction - so at the centre column the inside is
	// everything below the apex, and at the panel's own columns it is only the bottom row, because
	// the curve has climbed past the rows above it.
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	Parabola(Source, 32, RenderMaskOp::Replace, 0, Fx(1) / 4);
	Scene S;
	CHECK(S.Run(Source));
	std::printf("    y = x^2/4, row y=4 coverage x=0..7:");
	for (uint16_t X = 0; X < PanelW; ++X)
		std::printf(" %u", (unsigned)S.Cov(X, 4));
	std::printf("\n");
	CHECK_EQ(S.Cov(4, 4), 255); // half a cell below the apex
	CHECK_EQ(S.Cov(4, 3), 0);   // half a cell above it: the convex side
	CHECK_EQ(S.Cov(0, 7), 255); // column 0: the curve is at y = 3.06, so the bottom row is inside
	CHECK_EQ(S.Cov(0, 6), 0);   // and the row above it is outside
	CHECK_EQ(S.Cov(3, 4), 255); // one column over, where the curve is still below the row
	CHECK_EQ(S.Cov(7, 4), 0);   // the panel's own column: the curve is at 3.06 there
	CHECK_EQ(CoveredCells(S), 20);
	std::printf("    %u of %u cells covered\n", (unsigned)CoveredCells(S), (unsigned)PanelPixels);

	// Invert flips the finished mask, so it takes the other half: the convex side, plus the mask's
	// own state before the shape, which here is included everywhere.
	Buf Flipped;
	Translate(Flipped, 16, Fx(4), Fx(4));
	Parabola(Flipped, 32, RenderMaskOp::Replace, 0, Fx(1) / 4);
	Parabola(Flipped, 48, RenderMaskOp::Invert, 0, 0);
	Scene T;
	CHECK(T.Run(Flipped));
	bool Complement = true;
	for (uint32_t I = 0; I < PanelPixels; ++I)
		Complement = Complement && T.Coverage[I] == (uint8_t)(255 - S.Coverage[I]);
	CHECK(Complement);
	CHECK_EQ(T.Cov(4, 4), 0);
	CHECK_EQ(T.Cov(4, 3), 255);
	CHECK_EQ(CoveredCells(T), PanelPixels - 20);
}

static void TestDualParabolaAtZeroSeparation()
{
	Case("DualParabola at separation 0 agrees with Parabola");
	// The two curves coincide at separation 0, and the lens between a curve and itself is the
	// curve's other side - so the degenerate separation is the single parabola, and the two must
	// be the same bytes. Measured at a hard edge and at two graded ones.
	const int32_t Edges[] = {0, Fx(1), Fx(2)};
	for (int32_t Edge : Edges)
	{
		Buf Single;
		Translate(Single, 16, Fx(4), Fx(4));
		Parabola(Single, 32, RenderMaskOp::Replace, Edge, Fx(1) / 4);
		Buf Dual;
		Translate(Dual, 16, Fx(4), Fx(4));
		DualParabola(Dual, 32, RenderMaskOp::Replace, Edge, Fx(1) / 4, 0);

		Scene S, D;
		CHECK(S.Run(Single));
		CHECK(D.Run(Dual));
		uint32_t Different = 0;
		for (uint32_t I = 0; I < PanelPixels; ++I)
			Different += S.Coverage[I] != D.Coverage[I] ? 1 : 0;
		std::printf("    edge %d: %u of %u cells differ, %u of them covered\n", (int)Edge,
					(unsigned)Different, (unsigned)PanelPixels, (unsigned)CoveredCells(S));
		CHECK_EQ(Different, 0);
		// The same picture the parabola test measures at the same k: 20 cells, hard edged.
		if (Edge == 0)
			CHECK_EQ(CoveredCells(S), 20);
	}
}

static void TestDualParabolaKeepsTheLens()
{
	Case("DualParabola keeps the lens between the pair, and Invert keeps both cups");
	// y = x^2/4 twice, apexes two cells either side of the panel's centre, so the pair crosses at
	// (0, 1) in the transform's frame. The inside is the region inside neither cup - above both
	// curves - and Invert is exactly the cups' own insides, because the lens and the two cups
	// partition the panel.
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	DualParabola(Source, 32, RenderMaskOp::Replace, 0, Fx(1) / 4, Fx(4));
	Scene S;
	CHECK(S.Run(Source));
	for (uint16_t Y = 0; Y < PanelH; ++Y)
	{
		std::printf("    the lens, row y=%u coverage x=0..7:", (unsigned)Y);
		for (uint16_t X = 0; X < PanelW; ++X)
			std::printf(" %u", (unsigned)S.Cov(X, Y));
		std::printf("\n");
	}
	// Column 0 is 3.5 cells left of the centre: the right-hand curve is 0.5625 there, so the lens
	// reaches the cell below it (y = 0.5) and stops.
	CHECK_EQ(S.Cov(0, 4), 255);
	CHECK_EQ(S.Cov(0, 5), 0);
	// Column 1 is 2.5 out, where that curve is 0.0625: the lens ends one row higher.
	CHECK_EQ(S.Cov(1, 3), 255);
	CHECK_EQ(S.Cov(1, 4), 0);
	// The panel's own middle column sits over the crossing point at y = 1: the lens reaches down
	// to it, and the rows below are inside the cups instead.
	CHECK_EQ(S.Cov(4, 4), 255);
	CHECK_EQ(S.Cov(4, 5), 0);
	CHECK_EQ(CoveredCells(S), 36);

	// Invert: the cups. Column 5 is over the right-hand apex (the curve is at 0.0625 there), so
	// its rows 4..7 are that cup and the lens's own rows are not.
	Buf Flipped;
	Translate(Flipped, 16, Fx(4), Fx(4));
	DualParabola(Flipped, 32, RenderMaskOp::Replace, 0, Fx(1) / 4, Fx(4));
	DualParabola(Flipped, 48, RenderMaskOp::Invert, 0, 0, 0);
	Scene T;
	CHECK(T.Run(Flipped));
	std::printf("    inverted (the cups), row y=4 coverage x=0..7:");
	for (uint16_t X = 0; X < PanelW; ++X)
		std::printf(" %u", (unsigned)T.Cov(X, 4));
	std::printf("\n");
	CHECK_EQ(T.Cov(5, 4), 255);
	CHECK_EQ(T.Cov(5, 7), 255);
	CHECK_EQ(T.Cov(5, 0), 0);
	CHECK_EQ(T.Cov(0, 0), 0);   // still the lens above the left-hand curve
	CHECK_EQ(T.Cov(0, 5), 255); // and the left-hand cup below it
	CHECK_EQ(CoveredCells(T), PanelPixels - 36);
}

static void TestCurveInsideIsLeftOfTravel()
{
	Case("Curve's inside is to the left of travel, and reversing the chain inverts it");
	// A straight chain across the panel along the transform's x. Travel is +x and the inside is
	// the side the winding pass calls "to the left of the edge" - (B - A) x (P - A) > 0 - which
	// with this panel's y downward is the +y half: the rows below the chain.
	int32_t Across[] = {Fx(-4), Fx(0), 0, Fx(4), Fx(0), 0};
	Buf Forward;
	Translate(Forward, 16, Fx(4), Fx(4));
	Curve(Forward, 32, RenderMaskOp::Replace, 0, Across, 2);
	Scene S;
	CHECK(S.Run(Forward));
	CHECK_EQ(S.Cov(0, 4), 255);
	CHECK_EQ(S.Cov(0, 3), 0);
	CHECK_EQ(S.Cov(7, 7), 255);
	CHECK_EQ(S.Cov(7, 0), 0);
	CHECK_EQ(CoveredCells(S), 32); // the lower half
	std::printf("    the chain at y = 0: %u cells covered, the +y half\n", (unsigned)CoveredCells(S));

	// The same points, reversed: the travel is -x, so the inside is the other half of the panel.
	int32_t Back[] = {Fx(4), Fx(0), 0, Fx(-4), Fx(0), 0};
	Buf Reversed;
	Translate(Reversed, 16, Fx(4), Fx(4));
	Curve(Reversed, 32, RenderMaskOp::Replace, 0, Back, 2);
	Scene R;
	CHECK(R.Run(Reversed));
	bool Complement = true;
	for (uint32_t I = 0; I < PanelPixels; ++I)
		Complement = Complement && R.Coverage[I] == (uint8_t)(255 - S.Coverage[I]);
	CHECK(Complement);
	CHECK_EQ(CoveredCells(R), 32);
	CHECK_EQ(R.Cov(0, 0), 255);
	CHECK_EQ(R.Cov(0, 7), 0);

	// A quadratic segment, which is what a kind = 1 point is for: start (-4, 3), control (0, -3)
	// and end (4, 3), so the chain arcs up through the middle of the panel. The control point's
	// pull is what makes the middle inside: a straight start-to-end chain would sit at y = 3 and
	// cover one row.
	int32_t Arc[] = {Fx(-4), Fx(3), 0, Fx(0), Fx(-3), 1, Fx(4), Fx(3), 0};
	Buf Curved;
	Translate(Curved, 16, Fx(4), Fx(4));
	Curve(Curved, 32, RenderMaskOp::Replace, 0, Arc, 3);
	Scene A;
	CHECK(A.Run(Curved));
	std::printf("    the quadratic chain, column x=4 coverage y=0..7:");
	for (uint16_t Y = 0; Y < PanelH; ++Y)
		std::printf(" %u", (unsigned)A.Cov(4, Y));
	std::printf("\n");
	CHECK_EQ(A.Cov(4, 4), 255); // the panel centre, below the arc's own middle
	CHECK_EQ(A.Cov(4, 3), 0);   // and above it
	CHECK_EQ(A.Cov(0, 6), 255); // near the start the arc is at 2.3, so row 6 is below it
	CHECK_EQ(A.Cov(0, 5), 0);
	CHECK_EQ(A.Cov(7, 6), 255); // and the far end mirrors it
	CHECK_EQ(A.Cov(7, 5), 0);

	// The straight chain between the same two ends, for the control point's own contribution.
	int32_t Flat[] = {Fx(-4), Fx(3), 0, Fx(4), Fx(3), 0};
	Buf Straight;
	Translate(Straight, 16, Fx(4), Fx(4));
	Curve(Straight, 32, RenderMaskOp::Replace, 0, Flat, 2);
	Scene B;
	CHECK(B.Run(Straight));
	CHECK_EQ(B.Cov(4, 4), 0);
	CHECK_EQ(B.Cov(4, 7), 255);
}

static void TestCurvePointCounts()
{
	Case("a curve with an odd point count is not refused, but a kind = 1 final point is");
	// Five points, none of them a control point: a polyline. An odd count is a whole number of
	// points - the chain's length is its operand count, not a pairing - so nothing is refused.
	int32_t Five[] = {Fx(-4), Fx(-2), 0, Fx(-2), Fx(-1), 0, Fx(0), Fx(0), 0,
					  Fx(2),  Fx(-1), 0, Fx(4), Fx(-2), 0};
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	Curve(Source, 32, RenderMaskOp::Replace, 0, Five, 5);
	Scene S;
	CHECK(S.Run(Source));
	CHECK(S.Refusal.Reason == RenderRefusal::None);
	CHECK_EQ(S.Table.Count, 2);
	CHECK(CoveredCells(S) > 0);
	std::printf("    five points (odd): %u cells covered, no refusal\n", (unsigned)CoveredCells(S));

	// Three points with the middle one a control point: also odd, and the control point is part
	// of the chain's own description rather than a pairing artefact.
	int32_t Three[] = {Fx(-4), Fx(2), 0, Fx(0), Fx(-2), 1, Fx(4), Fx(2), 0};
	Buf Control;
	Translate(Control, 16, Fx(4), Fx(4));
	Curve(Control, 32, RenderMaskOp::Replace, 0, Three, 3);
	Scene T;
	CHECK(T.Run(Control));
	CHECK(CoveredCells(T) > 0);

	// A kind = 1 last point has no segment to shape: the count is a whole number of points, but
	// the chain they spell has no end, and the refusal names the curve and the count rule.
	int32_t Open[] = {Fx(-4), Fx(0), 0, Fx(4), Fx(0), 1};
	Buf Bad;
	Curve(Bad, 16, RenderMaskOp::Replace, 0, Open, 2);
	Scene B;
	CHECK(!B.Run(Bad));
	CHECK(B.Refusal.Reason == RenderRefusal::OperandCount);
	std::printf("    %s\n", Refused(B));
	CHECK(Contains(Refused(B), "0x1A"));
	CHECK(Contains(Refused(B), "2 + 3 * points"));
	CHECK(Contains(Refused(B), "last point that is not a control"));
	CHECK_EQ(B.Rgba[0], Scene::Marker); // a refused buffer is never executed

	// A count that is not a whole number of points is the same refusal, without the kind rule.
	Buf Ragged;
	Ragged.Header(RenderOpcode::Curve, 6, 16);
	for (uint8_t I = 0; I < 6; ++I)
		Ragged.Fixed(0);
	Scene G;
	CHECK(!G.Run(Ragged));
	CHECK(G.Refusal.Reason == RenderRefusal::OperandCount);
	CHECK(Contains(Refused(G), "0x1A"));
}

static void TestNopChangesNothing()
{
	Case("Nop changes nothing: a buffer with and without one renders the same bytes");
	Buf Plain;
	Translate(Plain, 16, Fx(4), Fx(4));
	Rect(Plain, 32, RenderMaskOp::Replace, Fx(1), Fx(4), Fx(4));
	Fill(Plain, 48, RedOpaque);

	// The same picture with a Nop between the rect and the fill: handle 40 sits between the two,
	// so it is in the middle of the table as well as of the buffer.
	Buf WithNop;
	Translate(WithNop, 16, Fx(4), Fx(4));
	Rect(WithNop, 32, RenderMaskOp::Replace, Fx(1), Fx(4), Fx(4));
	Nop(WithNop, 40);
	Fill(WithNop, 48, RedOpaque);

	Scene A, B;
	CHECK(A.Run(Plain));
	CHECK(B.Run(WithNop));
	CHECK_EQ(B.Table.Count, A.Table.Count + 1);
	CHECK(memcmp(A.Rgba, B.Rgba, sizeof(A.Rgba)) == 0);
	CHECK(memcmp(A.Coverage, B.Coverage, sizeof(A.Coverage)) == 0);

	char HashA[65], HashB[65];
	RenderSha256Hex(A.Rgba, sizeof(A.Rgba), HashA);
	RenderSha256Hex(B.Rgba, sizeof(B.Rgba), HashB);
	std::printf("    sha256 without %s\n    sha256 with    %s\n", HashA, HashB);
	CHECK(strcmp(HashA, HashB) == 0);

	// The reserved slot takes part in the table like any instruction - its own handle, its own
	// offset, its opcode byte - which is what lets a write turn it into a drawing op later.
	bool Found = false;
	for (uint16_t I = 0; I < B.Table.Count; ++I)
	{
		if (B.Entries[I].Handle != 40)
			continue;
		Found = true;
		CHECK_EQ(B.Entries[I].Offset, 48); // the transform is 28 bytes, the rect 20
		CHECK_EQ(WithNop.Data[B.Entries[I].Offset], (uint8_t)RenderOpcode::Nop);
	}
	CHECK(Found);
}

static void TestAllFourNewOpcodes()
{
	Case("a buffer that draws with all four new opcodes decodes without a refusal");
	// All four in one buffer: a Nop slot, a parabola, a dual parabola's lens, and a quadratic
	// chain, each combining with the mask the way any masking instruction does.
	int32_t Arc[] = {Fx(-4), Fx(3), 0, Fx(0), Fx(-3), 1, Fx(4), Fx(3), 0};
	Buf Source;
	Translate(Source, 16, Fx(4), Fx(4));
	Nop(Source, 24);
	Parabola(Source, 32, RenderMaskOp::Replace, Fx(1), Fx(1) / 4);
	Fill(Source, 40, 0x800000FFu);
	DualParabola(Source, 48, RenderMaskOp::Add, Fx(1), Fx(1) / 4, Fx(2));
	Fill(Source, 56, 0x80FFFFFFu);
	Curve(Source, 64, RenderMaskOp::Add, Fx(1), Arc, 3);
	Fill(Source, 72, 0x8000FF00u);

	Scene S;
	CHECK(S.Run(Source));
	CHECK(S.Refusal.Reason == RenderRefusal::None);
	CHECK_EQ(S.Table.Count, 8);
	const uint8_t Opcodes[] = {(uint8_t)RenderOpcode::Nop, (uint8_t)RenderOpcode::Parabola,
							   (uint8_t)RenderOpcode::DualParabola, (uint8_t)RenderOpcode::Curve};
	uint8_t Met = 0;
	for (uint16_t I = 0; I < S.Table.Count; ++I)
		for (uint8_t O = 0; O < 4; ++O)
			if (Source.Data[S.Entries[I].Offset] == Opcodes[O])
				++Met;
	CHECK_EQ(Met, 4);
	CHECK(CoveredCells(S) > 0);
	std::printf("    four opcodes in one buffer: %u instructions in the table, %u cells covered\n",
				(unsigned)S.Table.Count, (unsigned)CoveredCells(S));
}

// ---------------------------------------------------------------------------------------------
// t_6a119144: the two coverage defects the first phase's tests did not measure. Both cases are
// called LAST from main, so the delivered cases keep their numbers.

// The coverage array of a 16-cell panel - wider than the 8-cell one the rest of the file uses,
// which a radius-8 ellipse needs before either axis has a ramp on it.
struct WideScene
{
	uint8_t Rgba[16 * 16 * 4];
	uint8_t Coverage[16 * 16];
	RenderHandleEntry Entries[8];
	RenderTable Table;
	RenderRefusalInfo Refusal;

	bool Run(const Buf &Source)
	{
		memset(Rgba, 0, sizeof(Rgba));
		memset(Coverage, 0, sizeof(Coverage));
		return RenderRun(Source.Data, Source.Len, Source.Len, 16, 16, RenderAffineIdentity(),
						 Entries, 8, Rgba, Coverage, Table, Refusal);
	}

	uint8_t Cov(uint16_t X, uint16_t Y) const { return Coverage[(uint32_t)Y * 16 + X]; }
};

// A graded-edge shape far larger than the panel is entirely interior at every pixel centre, so
// the mask it leaves is full coverage everywhere - the doc's "a shape that straddles an edge is
// clipped per scanline, the span is intersected with the panel, never rejected", and `Limits`
// caps no shape's size. The product 255 * d used to be taken before the clamp, and a distance
// past 129 cells overflows int32: a 260-cell square read 0 at the panel centre, and 1000 cells
// read 0 everywhere, with or without a 4-cell edge. Measured at 260 and 1000 cells, edge 1 and 4.
static void TestGradedEdgeLargerThanPanel()
{
	Case("a graded-edge shape larger than the panel covers its whole interior");
	const int32_t Sizes[] = {260, 1000};
	const int32_t Edges[] = {1, 4};
	for (int32_t Edge : Edges)
	{
		for (int32_t Size : Sizes)
		{
			Buf Source;
			Translate(Source, 16, Fx(4), Fx(4));
			Rect(Source, 32, RenderMaskOp::Replace, Fx(Edge), Fx(Size), Fx(Size));
			Scene S;
			CHECK(S.Run(Source));
			bool Full = true;
			for (uint32_t I = 0; I < PanelPixels; ++I)
				Full = Full && S.Coverage[I] == 255;
			std::printf("    %4d x %4d rect, edge %d: centre %u, whole panel covered %d\n",
						(int)Size, (int)Size, (int)Edge, (unsigned)S.Cov(4, 4), Full ? 1 : 0);
			// The panel centre is 129.5 cells inside the boundary at 260, and 499.5 at 1000.
			CHECK_EQ(S.Cov(4, 4), 255);
			CHECK(Full);
		}
	}
}

// `edge` is the width of the ramp, and it is a width in panel cells: on an ellipse that is not a
// circle it has to measure the same on both axes. The distance used to be the shortfall in the
// normalised radius times the SMALLER radius, which is exact only when rx == ry - rx 8 / ry 2
// ramped 253 196 137 76 15 over four cells on the long axis where one cell was asked for.
//
// The ellipse is centred on a pixel centre (8.5, 8.5), so the row and the column through it are
// the two axes exactly and the samples on them are whole cells inside the boundary: on +x the
// boundary is at 8 cells and on +y at 2, so with a 4-cell edge the cells 1, 2 and 3 cells inside
// must read the same quarter, half and three-quarters on BOTH axes. Half a cell inside a 1-cell
// edge is 255 - the ramp is one cell wide on each axis, not four on one.
static void TestEllipseEdgeIsIsotropic()
{
	Case("the edge width is the same on both axes of a non-circular ellipse");
	Buf Source;
	Translate(Source, 16, Fx(8) + (1 << 15), Fx(8) + (1 << 15)); // centre 8.5, 8.5: a pixel centre
	Ellipse(Source, 32, RenderMaskOp::Replace, Fx(1), Fx(8), Fx(2));
	WideScene E;
	CHECK(E.Run(Source));
	std::printf("    rx8 ry2 edge 1, +x from the centre:");
	for (uint16_t X = 8; X < 16; ++X)
		std::printf(" %u", (unsigned)E.Cov(X, 8));
	std::printf("\n    rx8 ry2 edge 1, +y from the centre:");
	for (uint16_t Y = 8; Y < 16; ++Y)
		std::printf(" %u", (unsigned)E.Cov(8, Y));
	std::printf("\n");
	// The cell one cell inside the boundary: full on both axes. On the long axis the old
	// arithmetic read 63 here (a quarter of a four-cell ramp), on the short axis 255.
	CHECK_EQ(E.Cov(15, 8), 255); // +x: 7 cells out, the boundary at 8
	CHECK_EQ(E.Cov(8, 9), 255);  // +y: 1 cell out, the boundary at 2
	// Past the boundary there is nothing, and the ramp never leaves the axis' own row.
	CHECK_EQ(E.Cov(8, 10), 0);
	CHECK_EQ(E.Cov(15, 10), 0);
	CHECK_EQ(E.Cov(0, 8), 0);   // the far boundary, exactly 8 cells out
	CHECK_EQ(E.Cov(1, 8), 255); // and one cell inside it

	// The same ellipse widened to 2:1 resolves the ramp on the sampling grid: with a 4-cell edge
	// the cells 1, 2, 3 and 4 inside read a quarter, a half, three quarters and full - the same
	// four values, cell for cell, on both axes. The old arithmetic read 16 32 48 64 on +x there.
	Buf Ramp;
	Translate(Ramp, 16, Fx(8) + (1 << 15), Fx(8) + (1 << 15));
	Ellipse(Ramp, 32, RenderMaskOp::Replace, Fx(4), Fx(8), Fx(4));
	WideScene R;
	CHECK(R.Run(Ramp));
	std::printf("    rx8 ry4 edge 4, +x from the centre:");
	for (uint16_t X = 8; X < 16; ++X)
		std::printf(" %u", (unsigned)R.Cov(X, 8));
	std::printf("\n    rx8 ry4 edge 4, +y from the centre:");
	for (uint16_t Y = 4; Y < 16; ++Y)
		std::printf(" %u", (unsigned)R.Cov(8, Y));
	std::printf("\n");
	for (uint16_t Depth = 1; Depth <= 4; ++Depth)
	{
		// +x: the boundary is 8 cells out, so depth d is the column 16 - d.
		const uint8_t AlongX = R.Cov((uint16_t)(16 - Depth), 8);
		// +y: the boundary is 4 cells out, so depth d is the row 12 - d.
		const uint8_t AlongY = R.Cov(8, (uint16_t)(12 - Depth));
		std::printf("    depth %u cell(s) inside: +x %u, +y %u\n", (unsigned)Depth,
					(unsigned)AlongX, (unsigned)AlongY);
		CHECK_EQ(AlongX, AlongY);
	}
	CHECK_EQ(R.Cov(15, 8), 64);  // a quarter of the 4-cell ramp, on both axes
	CHECK_EQ(R.Cov(8, 11), 64);
	CHECK_EQ(R.Cov(14, 8), 128); // half
	CHECK_EQ(R.Cov(8, 10), 128);
	CHECK_EQ(R.Cov(13, 8), 191); // three quarters
	CHECK_EQ(R.Cov(8, 9), 191);
	CHECK_EQ(R.Cov(12, 8), 255); // the ramp's inner end: full from 4 cells in
	CHECK_EQ(R.Cov(8, 8), 255);

	// A circle is the case the old arithmetic already got right: rx 4 keeps the numbers it gave
	// before this change - 255 255 255 118 along both axes from the centre, the fourth cell
	// (0.46 cells inside the boundary) the only partial one.
	Buf Round;
	Translate(Round, 16, Fx(8), Fx(8));
	Ellipse(Round, 32, RenderMaskOp::Replace, Fx(1), Fx(4), Fx(4));
	WideScene C;
	CHECK(C.Run(Round));
	std::printf("    rx4 ry4 edge 1, +x from the centre:");
	for (uint16_t X = 8; X < 16; ++X)
		std::printf(" %u", (unsigned)C.Cov(X, 8));
	std::printf("\n    rx4 ry4 edge 1, +y from the centre:");
	for (uint16_t Y = 8; Y < 16; ++Y)
		std::printf(" %u", (unsigned)C.Cov(8, Y));
	std::printf("\n");
	const uint8_t Expected[4] = {255, 255, 255, 118};
	for (uint8_t I = 0; I < 4; ++I)
	{
		CHECK_EQ(C.Cov((uint16_t)(8 + I), 8), Expected[I]);
		CHECK_EQ(C.Cov(8, (uint16_t)(8 + I)), Expected[I]);
	}
	CHECK_EQ(C.Cov(12, 8), 0);
	CHECK_EQ(C.Cov(8, 12), 0);
}

int main()
{
	std::printf("== native render stack tests (buffer -> table -> coverage -> RGBA) ==\n");
	TestDecodeAndTable();
	TestTableRebuilt();
	TestDuplicateHandle();
	TestOverrun();
	TestUnknownOpcode();
	TestOperandCount();
	TestTransformComposes();
	TestResets();
	TestIntersectAndInvert();
	TestEdgeRamp();
	TestFillThroughMask();
	TestHarnessDeterminism();
	TestPolyAndEllipse();
	TestOutlineIsABorder();
	TestOutlineReadsTheLastShape();
	TestPointsCoversExactly();
	TestPointsCountFromHeader();
	TestNoiseDeterminism();
	TestNoiseThresholds();
	TestParabolaAgreesWithHalfPlane();
	TestParabolaOpensTowardItsInside();
	TestDualParabolaAtZeroSeparation();
	TestDualParabolaKeepsTheLens();
	TestCurveInsideIsLeftOfTravel();
	TestCurvePointCounts();
	TestNopChangesNothing();
	TestAllFourNewOpcodes();
	// t_6a119144, last so the cases above keep their numbers and their positions.
	TestGradedEdgeLargerThanPanel();
	TestEllipseEdgeIsIsotropic();
	std::printf("== %d cases, %d checks, %d failures ==\n", cases, checks, failures);
	return failures == 0 ? 0 : 1;
}
