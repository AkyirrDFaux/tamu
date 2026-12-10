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
	// 0x14 is Outline, which this phase leaves out; the decoder must not know it.
	Source.Header((RenderOpcode)0x14, 2, 32);
	Source.Fixed(0);
	Source.Fixed(0);

	Scene S;
	CHECK(!S.Run(Source));
	CHECK(S.Refusal.Reason == RenderRefusal::UnknownOpcode);
	std::printf("    %s\n", Refused(S));
	CHECK(Contains(Refused(S), "0x14"));
	CHECK(Contains(Refused(S), "offset 8"));

	// The same for an opcode that is not in the doc at all.
	Buf Other;
	Other.Header((RenderOpcode)0x99, 0, 16);
	Scene T;
	CHECK(!T.Run(Other));
	CHECK(T.Refusal.Reason == RenderRefusal::UnknownOpcode);
	std::printf("    %s\n", Refused(T));
	CHECK(Contains(Refused(T), "0x99"));
	CHECK(Contains(Refused(T), "offset 0"));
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
	std::printf("== %d cases, %d checks, %d failures ==\n", cases, checks, failures);
	return failures == 0 ? 0 : 1;
}
